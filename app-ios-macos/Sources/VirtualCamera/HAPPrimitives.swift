import CryptoKit
import Foundation

// The building blocks of the HomeKit Accessory Protocol, as far as an
// accessory needs them: TLV8 framing, the SRP-6a exchange that proves a
// controller knows the setup code, and the key derivation and sealing used on
// every message after that.
//
// Everything here is plain Foundation and CryptoKit, with no Homecast types,
// so the same files build into the Mac app and into a command-line harness.
//
// CryptoKit has no big-integer arithmetic, and SRP needs modular
// exponentiation over a 3072-bit prime. `HAPMontgomery` is that and nothing
// more: fixed-width Montgomery multiplication, which avoids division entirely.

// MARK: - TLV8

/// HomeKit's type-length-value framing. A value longer than 255 bytes is split
/// across consecutive items of the same type, and read back as one.
struct HAPTLV {
    enum Kind {
        static let method: UInt8 = 0
        static let identifier: UInt8 = 1
        static let salt: UInt8 = 2
        static let publicKey: UInt8 = 3
        static let proof: UInt8 = 4
        static let encryptedData: UInt8 = 5
        static let state: UInt8 = 6
        static let error: UInt8 = 7
        static let signature: UInt8 = 10
        static let permissions: UInt8 = 11
        static let separator: UInt8 = 0xFF
    }

    enum ErrorCode {
        static let unknown: UInt8 = 1
        static let authentication: UInt8 = 2
        static let maxPeers: UInt8 = 4
        /// The setup code has been tried wrong too many times to be tried again.
        static let maxTries: UInt8 = 5
        static let unavailable: UInt8 = 6
        static let busy: UInt8 = 7
    }

    private(set) var items: [(type: UInt8, value: Data)] = []

    init() {}

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var index = 0
        var previousWasFull = false
        while index + 2 <= bytes.count {
            let type = bytes[index]
            let length = Int(bytes[index + 1])
            index += 2
            guard index + length <= bytes.count else { break }
            let value = Data(bytes[index ..< index + length])
            index += length
            if previousWasFull, let last = items.last, last.type == type {
                items[items.count - 1].value.append(value)
            } else {
                items.append((type, value))
            }
            previousWasFull = length == 255
        }
    }

    subscript(type: UInt8) -> Data? {
        items.first { $0.type == type }?.value
    }

    func byte(_ type: UInt8) -> UInt8? {
        self[type]?.first
    }

    mutating func append(_ type: UInt8, _ value: Data) {
        items.append((type, value))
    }

    mutating func append(_ type: UInt8, byte: UInt8) {
        items.append((type, Data([byte])))
    }

    var encoded: Data {
        var out = Data()
        for (type, value) in items {
            let bytes = [UInt8](value)
            if bytes.isEmpty {
                out.append(contentsOf: [type, 0])
                continue
            }
            var offset = 0
            while offset < bytes.count {
                let count = min(255, bytes.count - offset)
                out.append(contentsOf: [type, UInt8(count)])
                out.append(contentsOf: bytes[offset ..< offset + count])
                offset += count
            }
        }
        return out
    }
}

// MARK: - Modular arithmetic

/// Arithmetic modulo one fixed odd number, on little-endian 64-bit limbs.
struct HAPMontgomery {
    let modulus: [UInt64]
    private let width: Int
    private let negativeInverse: UInt64   // -modulus⁻¹ mod 2⁶⁴
    private let rSquared: [UInt64]        // R² mod modulus, where R = 2^(64·width)
    private let rModulus: [UInt64]        // R mod modulus: the number one, in Montgomery form

    init(modulus bytes: Data) {
        let width = (bytes.count + 7) / 8
        let modulus = HAPMontgomery.limbs(bytes, width: width)
        self.modulus = modulus
        self.width = width

        // Newton's iteration doubles the number of correct low bits each round.
        var inverse = modulus[0]
        for _ in 0 ..< 6 { inverse = inverse &* (2 &- modulus[0] &* inverse) }
        negativeInverse = 0 &- inverse

        // R and R² by repeated doubling: needs only shift, compare and subtract.
        var value = [UInt64](repeating: 0, count: width)
        value[0] = 1
        var rModulus = value
        for step in 1 ... 2 * 64 * width {
            let carry = HAPMontgomery.shiftLeftOne(&value)
            if carry || HAPMontgomery.compare(value, modulus) >= 0 {
                _ = HAPMontgomery.subtract(&value, modulus)
            }
            if step == 64 * width { rModulus = value }
        }
        self.rModulus = rModulus
        rSquared = value
    }

    /// Big-endian bytes to limbs. Bytes beyond the width are dropped, which
    /// never happens for the callers here: every input is checked or hashed.
    static func limbs(_ data: Data, width: Int) -> [UInt64] {
        var limbs = [UInt64](repeating: 0, count: width)
        for (offset, byte) in data.reversed().enumerated() {
            let limb = offset / 8
            guard limb < width else { break }
            limbs[limb] |= UInt64(byte) << UInt64(8 * (offset % 8))
        }
        return limbs
    }

    /// Limbs to big-endian bytes, left-padded to exactly `count`.
    static func bytes(_ limbs: [UInt64], count: Int) -> Data {
        var out = [UInt8](repeating: 0, count: count)
        for index in 0 ..< count {
            let limb = index / 8
            guard limb < limbs.count else { break }
            out[count - 1 - index] = UInt8(truncatingIfNeeded: limbs[limb] >> UInt64(8 * (index % 8)))
        }
        return Data(out)
    }

    static func compare(_ a: [UInt64], _ b: [UInt64]) -> Int {
        for index in stride(from: a.count - 1, through: 0, by: -1) where a[index] != b[index] {
            return a[index] < b[index] ? -1 : 1
        }
        return 0
    }

    static func isZero(_ a: [UInt64]) -> Bool {
        a.allSatisfy { $0 == 0 }
    }

    @discardableResult
    private static func subtract(_ a: inout [UInt64], _ b: [UInt64]) -> Bool {
        var borrow = false
        for index in 0 ..< a.count {
            let (first, overflowA) = a[index].subtractingReportingOverflow(b[index])
            let (second, overflowB) = first.subtractingReportingOverflow(borrow ? 1 : 0)
            a[index] = second
            borrow = overflowA || overflowB
        }
        return borrow
    }

    private static func shiftLeftOne(_ a: inout [UInt64]) -> Bool {
        var carry: UInt64 = 0
        for index in 0 ..< a.count {
            let next = a[index] >> 63
            a[index] = (a[index] << 1) | carry
            carry = next
        }
        return carry != 0
    }

    func isBelowModulus(_ a: [UInt64]) -> Bool {
        HAPMontgomery.compare(a, modulus) < 0
    }

    func add(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var sum = a
        var carry = false
        for index in 0 ..< width {
            let (first, overflowA) = sum[index].addingReportingOverflow(b[index])
            let (second, overflowB) = first.addingReportingOverflow(carry ? 1 : 0)
            sum[index] = second
            carry = overflowA || overflowB
        }
        if carry || HAPMontgomery.compare(sum, modulus) >= 0 {
            HAPMontgomery.subtract(&sum, modulus)
        }
        return sum
    }

    /// a · b · R⁻¹ mod modulus (coarsely integrated operand scanning).
    private func montgomeryMultiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: width + 2)
        for i in 0 ..< width {
            var carry: UInt64 = 0
            for j in 0 ..< width {
                let product = a[j].multipliedFullWidth(by: b[i])
                let (first, overflowA) = t[j].addingReportingOverflow(product.low)
                let (second, overflowB) = first.addingReportingOverflow(carry)
                t[j] = second
                carry = product.high &+ (overflowA ? 1 : 0) &+ (overflowB ? 1 : 0)
            }
            let (top, overflowTop) = t[width].addingReportingOverflow(carry)
            t[width] = top
            t[width + 1] = overflowTop ? 1 : 0

            let m = t[0] &* negativeInverse
            let lowest = m.multipliedFullWidth(by: modulus[0])
            let (_, overflowLowest) = t[0].addingReportingOverflow(lowest.low)
            carry = lowest.high &+ (overflowLowest ? 1 : 0)
            for j in 1 ..< width {
                let product = m.multipliedFullWidth(by: modulus[j])
                let (first, overflowA) = t[j].addingReportingOverflow(product.low)
                let (second, overflowB) = first.addingReportingOverflow(carry)
                t[j - 1] = second
                carry = product.high &+ (overflowA ? 1 : 0) &+ (overflowB ? 1 : 0)
            }
            let (shifted, overflowShifted) = t[width].addingReportingOverflow(carry)
            t[width - 1] = shifted
            t[width] = t[width + 1] &+ (overflowShifted ? 1 : 0)
            t[width + 1] = 0
        }
        var result = Array(t[0 ..< width])
        if t[width] != 0 || HAPMontgomery.compare(result, modulus) >= 0 {
            HAPMontgomery.subtract(&result, modulus)
        }
        return result
    }

    /// a · b mod modulus.
    func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        montgomeryMultiply(montgomeryMultiply(a, rSquared), b)
    }

    /// base ^ exponent mod modulus, the exponent given as big-endian bytes.
    func power(_ base: [UInt64], _ exponent: Data) -> [UInt64] {
        let baseForm = montgomeryMultiply(base, rSquared)
        var accumulator = rModulus
        for byte in exponent {
            for bit in stride(from: 7, through: 0, by: -1) {
                accumulator = montgomeryMultiply(accumulator, accumulator)
                if (byte >> UInt8(bit)) & 1 == 1 {
                    accumulator = montgomeryMultiply(accumulator, baseForm)
                }
            }
        }
        var one = [UInt64](repeating: 0, count: width)
        one[0] = 1
        return montgomeryMultiply(accumulator, one)
    }
}

// MARK: - SRP

/// The accessory's side of SRP-6a as HomeKit uses it: the 3072-bit group from
/// RFC 5054, generator 5, SHA-512, and the session key taken as H(S).
final class HAPSRPServer {
    private static let modulusHex = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF"
    private static let modulusBytes: Data = {
        var bytes = [UInt8]()
        var index = modulusHex.startIndex
        while index < modulusHex.endIndex {
            let next = modulusHex.index(index, offsetBy: 2)
            bytes.append(UInt8(modulusHex[index ..< next], radix: 16) ?? 0)
            index = next
        }
        return Data(bytes)
    }()
    private static let field = HAPMontgomery(modulus: modulusBytes)
    private static let length = modulusBytes.count

    let salt: Data
    /// B, the value sent to the controller, padded to the group's length.
    let publicKey: Data

    private let username: Data
    private let verifier: [UInt64]
    private let secret: Data

    private static func hash(_ parts: Data...) -> Data {
        var hasher = SHA512()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    private static func pad(_ data: Data) -> Data {
        data.count >= length ? data : Data(repeating: 0, count: length - data.count) + data
    }

    init(username: String, password: String, salt: Data = HAPCrypto.random(16), secret: Data = HAPCrypto.random(32)) {
        let field = HAPSRPServer.field
        let width = field.modulus.count
        self.salt = salt
        self.secret = secret
        self.username = Data(username.utf8)

        let generator = HAPMontgomery.limbs(Data([5]), width: width)
        let inner = HAPSRPServer.hash(Data("\(username):\(password)".utf8))
        let x = HAPSRPServer.hash(salt, inner)
        verifier = field.power(generator, x)

        let k = HAPSRPServer.hash(HAPSRPServer.modulusBytes, HAPSRPServer.pad(Data([5])))
        let kv = field.multiply(HAPMontgomery.limbs(k, width: width), verifier)
        let b = field.add(kv, field.power(generator, secret))
        publicKey = HAPMontgomery.bytes(b, count: HAPSRPServer.length)
    }

    /// Checks the controller's proof. Returns the shared session key and the
    /// accessory's own proof, or nil when the controller used a different code.
    func finish(clientPublicKey: Data, clientProof: Data) -> (key: Data, proof: Data)? {
        let field = HAPSRPServer.field
        let width = field.modulus.count
        guard clientPublicKey.count <= HAPSRPServer.length else { return nil }
        let a = HAPMontgomery.limbs(clientPublicKey, width: width)
        // A must be in 1 … N-1: zero would make the shared secret predictable.
        guard !HAPMontgomery.isZero(a), field.isBelowModulus(a) else { return nil }

        let u = HAPSRPServer.hash(HAPSRPServer.pad(clientPublicKey), publicKey)
        let base = field.multiply(a, field.power(verifier, u))
        let shared = HAPMontgomery.bytes(field.power(base, secret), count: HAPSRPServer.length)
        let key = HAPSRPServer.hash(shared)

        var mixed = [UInt8](HAPSRPServer.hash(HAPSRPServer.modulusBytes))
        let generatorHash = [UInt8](HAPSRPServer.hash(Data([5])))
        for index in 0 ..< mixed.count { mixed[index] ^= generatorHash[index] }
        let expected = HAPSRPServer.hash(Data(mixed), HAPSRPServer.hash(username), salt, clientPublicKey, publicKey, key)
        guard HAPCrypto.equal(expected, clientProof) else { return nil }
        return (key, HAPSRPServer.hash(clientPublicKey, clientProof, key))
    }
}

// MARK: - Keys and sealing

enum HAPCrypto {
    static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var generator = SystemRandomNumberGenerator()
        for index in 0 ..< count { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes)
    }

    /// Comparison that takes the same time whether or not the inputs match.
    static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    static func deriveKey(_ material: Data, salt: String, info: String) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: material),
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: 32
        )
    }

    static func bytes(of key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    /// HomeKit's ChaCha20 nonces are 8 bytes, carried in the last 8 of the 12.
    static func nonce(_ label: String) -> Data {
        Data(repeating: 0, count: 4) + Data(label.utf8)
    }

    static func nonce(counter: UInt64) -> Data {
        var little = counter.littleEndian
        return Data(repeating: 0, count: 4) + Data(bytes: &little, count: 8)
    }

    /// Ciphertext followed by its 16-byte tag.
    static func seal(_ plaintext: Data, key: SymmetricKey, nonce: Data, authenticating: Data = Data()) -> Data? {
        guard let nonce = try? ChaChaPoly.Nonce(data: nonce),
              let box = try? ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: authenticating)
        else { return nil }
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: SymmetricKey, nonce: Data, authenticating: Data = Data()) -> Data? {
        guard sealed.count >= 16, let nonce = try? ChaChaPoly.Nonce(data: nonce) else { return nil }
        let split = sealed.index(sealed.endIndex, offsetBy: -16)
        guard let box = try? ChaChaPoly.SealedBox(
            nonce: nonce,
            ciphertext: Data(sealed[sealed.startIndex ..< split]),
            tag: Data(sealed[split ..< sealed.endIndex])
        ) else { return nil }
        return try? ChaChaPoly.open(box, using: key, authenticating: authenticating)
    }
}
