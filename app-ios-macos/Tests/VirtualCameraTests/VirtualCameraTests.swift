import CryptoKit
import Foundation
import XCTest
@testable import VirtualCameraCore

// The pairing arithmetic has to agree, bit for bit, with what an iPhone
// computes. The expected values here were produced by an independent
// implementation (fast-srp-hap and hap-nodejs, the libraries Homebridge is
// built on), so a mistake in ours cannot also be a mistake in the answer key.

private func data(_ hex: String) -> Data {
    var bytes = [UInt8]()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index ..< next], radix: 16)!)
        index = next
    }
    return Data(bytes)
}

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

final class HAPTLVTests: XCTestCase {
    func testLongValuesAreSplitAndRejoined() {
        let long = Data((0 ..< 700).map { UInt8($0 % 251) })
        var tlv = HAPTLV()
        tlv.append(HAPTLV.Kind.state, byte: 2)
        tlv.append(HAPTLV.Kind.publicKey, long)
        tlv.append(HAPTLV.Kind.salt, Data([1, 2, 3]))
        let encoded = tlv.encoded
        // 700 bytes travel as 255 + 255 + 190, each fragment with its own header.
        XCTAssertEqual(encoded.count, 3 + (700 + 3 * 2) + 5)

        let decoded = HAPTLV(encoded)
        XCTAssertEqual(decoded.byte(HAPTLV.Kind.state), 2)
        XCTAssertEqual(decoded[HAPTLV.Kind.publicKey], long)
        XCTAssertEqual(decoded[HAPTLV.Kind.salt], Data([1, 2, 3]))
    }

    func testRepeatedShortItemsStaySeparate() {
        var tlv = HAPTLV()
        tlv.append(HAPTLV.Kind.identifier, Data("first".utf8))
        tlv.append(HAPTLV.Kind.separator, Data())
        tlv.append(HAPTLV.Kind.identifier, Data("second".utf8))
        let decoded = HAPTLV(tlv.encoded)
        XCTAssertEqual(decoded.items.count, 3)
        XCTAssertEqual(decoded.items[2].value, Data("second".utf8))
    }

    func testTruncatedInputDoesNotCrash() {
        XCTAssertEqual(HAPTLV(Data([6, 5, 1])).items.count, 0)
        XCTAssertEqual(HAPTLV(Data([6])).items.count, 0)
    }
}

final class HAPMontgomeryTests: XCTestCase {
    func testSmallModulus() {
        let field = HAPMontgomery(modulus: data("0f4243"))   // 1000003
        let width = field.modulus.count
        func limbs(_ value: UInt64) -> [UInt64] { [value] + [UInt64](repeating: 0, count: width - 1) }
        XCTAssertEqual(field.power(limbs(2), Data([10])), limbs(1024))
        XCTAssertEqual(field.multiply(limbs(123_456), limbs(654_321)), limbs(611_039))
        XCTAssertEqual(field.add(limbs(999_999), limbs(999_999)), limbs(999_995))
    }

    func testAcrossSeveralLimbs() {
        // 2^255 - 19: four limbs, so carries between limbs are exercised.
        let modulus = data("7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffed")
        let field = HAPMontgomery(modulus: modulus)
        let width = field.modulus.count
        let power = field.power(HAPMontgomery.limbs(Data([5]), width: width), data("1234567890abcdef1234567890abcdef"))
        XCTAssertEqual(hex(HAPMontgomery.bytes(power, count: 32)),
                       "2c20660d5eeaa09dddc770aecdc8fb3eccc50254252946fb38ab6973cd49fdb4")
        let product = field.multiply(
            HAPMontgomery.limbs(data("1234567890abcdef1234567890abcdef1234567890abcdef"), width: width),
            HAPMontgomery.limbs(data("fedcba9876543210fedcba9876543210fedcba9876543210"), width: width)
        )
        XCTAssertEqual(hex(HAPMontgomery.bytes(product, count: 32)),
                       "7d39f21d132a9fa68e87db109b14555709ac73a1f804e4f8c71361f401706028")
    }
}

final class HAPSRPServerTests: XCTestCase {
    private let salt = data("000102030405060708090a0b0c0d0e0f")
    private let secret = Data((0 ..< 32).map { UInt8(0xA0 + $0) })
    private let clientPublicKey = data("6e08063dfd1a6bbfc6422fe2f5209c65cddc53c28a93df8dc9ffe34cf4d873fd86e9c24ac84f1c3d5d73a6bd640636923360a0cc2b5b4f82933238b9b3e691648b37077c944dc502b789642efccb565de76a54f73c2a2a9284af59b29c8eea47434d62c67699b4072b08d287df798ee6186f467cf6a8bcb90d64be509d979d1d8643945f16412f940a48dd68b42782d0ab7e486de6d72c84ab3fe49c9bb7e071ce0b60e9bf4c4925e5184f5a4b9ad09e2f3d0676dcf5b057821b44f7f172962c12d23d57ddea9ed9acbb945a9ccd6a36f49d15f591004ad8ece7e147ace5c7e0db8d13fdc7baa737d875ae518d08f6b3ae5a703472fdfe1d2459a79e33a46a615bbc24ad7069e5ac2c5ae10b8a6a296e052ac49174e7730ed1b7225eed43d8b82c28d7aa4d06826de2768b3a434719363d6a4e2fea50fa62dc5d02a64c0c1aefd0fe664476b1f7da1e329db6da7dfb395be32611a5423c74a8fff54d7a33642e87a5723df5985cada6d9af2cc1e71af17c1b00858526a3df0b866fcb67dc6307")
    private let clientProof = data("9bc591eb2625556295ce43ef3fce0d74b39b064e657b4e838bcdb18aa623cbf7c860b22bfcbb68b489e768c807afdf171652cc78d6ea1837db7bda800151d10a")

    func testAgreesWithAnIndependentImplementation() {
        let server = HAPSRPServer(username: "Pair-Setup", password: "294-61-837", salt: salt, secret: secret)
        XCTAssertEqual(hex(server.publicKey), "82f903abe23e0554bf3aeefdf3970f6a41578374daa0e3860052a63cfb88a7cc1668ea4cd4c2e53efcc76e5a30b7d30f0dbecd5e0810ffef774ba9227b7c0856359c2bf54f955fc5cc74ea5483b7a8c7a17bfea2a04eebb9d50d02f9329c5fe84ae79a5e0f25998a91174cc7814b59a556561799830a1bf7eb43abdf3bfc044fd4a8ef0c0d0d5d4193ed812202cbc00ab583f07b56447a13d008bdc612cd76f0441d057317ea50b9d5775ff36df357318327c2d1412221844766d8ff6c06351272a12aad92db26751e3d968647fb9d44120fca369426838b8ea9733c31f21fef91ca48f46d5777c638ec6bd3b782d68e99adcafdc2c81d6f2f2a816cfdb62a87aeb9b1e382aa8fb4e16e99a5c6b5e2aa0bee2a2b56fe55e9a862d983889fe098e4ea5f11e9d55202a0236bec811f24924cd696a8439e98003cb81d6d05c72a701d060d91120acafaf5c42e6b02bb087ecc67e6e8c2c695d61cbd7f3dcc087055d1983de29a29d310ed08ae8a758ecfc6f1a965879034f2e1fc4d72dc46135e81")
        let result = server.finish(clientPublicKey: clientPublicKey, clientProof: clientProof)
        XCTAssertEqual(result.map { hex($0.key) }, "b6cd836e83c0d756d0890712d02102d1304c5422b381e26e641a98df5e4a63a45ec59287887a3137d93d8e9377ea9950e4c6d8c68482ba2d8e26ef5793d10f14")
        XCTAssertEqual(result.map { hex($0.proof) }, "860fa30a58cd9d74260c62a1b141040b695c4dc9a9605b3ec98f1ed0644f9b81c851bdfd623e6819da1aa541cc886bd768605f930fb7264fa99dda00cb9a5528")
    }

    func testAWrongSetupCodeIsRefused() {
        let server = HAPSRPServer(username: "Pair-Setup", password: "294-61-838", salt: salt, secret: secret)
        XCTAssertNil(server.finish(clientPublicKey: clientPublicKey, clientProof: clientProof))
    }

    func testAZeroPublicKeyIsRefused() {
        // A = 0 (or any multiple of the modulus) would fix the shared secret at zero.
        let server = HAPSRPServer(username: "Pair-Setup", password: "294-61-837", salt: salt, secret: secret)
        XCTAssertNil(server.finish(clientPublicKey: Data(repeating: 0, count: 384), clientProof: clientProof))
        XCTAssertNil(server.finish(clientPublicKey: Data(repeating: 0xFF, count: 384), clientProof: clientProof))
    }
}

final class HAPCryptoTests: XCTestCase {
    func testNoncesCarryEightBytesInTheLastEight() {
        XCTAssertEqual(hex(HAPCrypto.nonce("PS-Msg05")), "0000000050532d4d73673035")
        XCTAssertEqual(hex(HAPCrypto.nonce(counter: 1)), "000000000100000000000000")
        XCTAssertEqual(hex(HAPCrypto.nonce(counter: 0x0102)), "000000000201000000000000")
    }

    func testSealedDataOpensOnlyWithTheSameKeyNonceAndHeader() throws {
        let key = HAPCrypto.deriveKey(Data("shared".utf8), salt: "Control-Salt", info: "Control-Read-Encryption-Key")
        let other = HAPCrypto.deriveKey(Data("shared".utf8), salt: "Control-Salt", info: "Control-Write-Encryption-Key")
        let message = Data("HTTP/1.1 200 OK".utf8)
        let header = Data([UInt8(message.count), 0])
        let sealed = try XCTUnwrap(HAPCrypto.seal(message, key: key, nonce: HAPCrypto.nonce(counter: 7), authenticating: header))
        XCTAssertEqual(sealed.count, message.count + 16)
        XCTAssertEqual(HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce(counter: 7), authenticating: header), message)
        XCTAssertNil(HAPCrypto.open(sealed, key: other, nonce: HAPCrypto.nonce(counter: 7), authenticating: header))
        XCTAssertNil(HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce(counter: 8), authenticating: header))
        XCTAssertNil(HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce(counter: 7), authenticating: Data([0, 0])))
    }
}

final class VirtualCameraTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("virtual-camera-tests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTheSetupCodeAndQRPayloadSurviveARestart() throws {
        let store = directory.appendingPathComponent("bridge.json")
        let first = VirtualBridge(name: "Test", storageURL: store)
        let second = VirtualBridge(name: "Test", storageURL: store)
        XCTAssertEqual(first.setupCode, second.setupCode)
        XCTAssertEqual(first.setupURI, second.setupURI)
        XCTAssertFalse(first.isPaired)
        XCTAssertNotNil(first.setupCode.range(of: #"^\d{3}-\d{2}-\d{3}$"#, options: .regularExpression))
    }

    func testTheCameraIsDeclaredAsFullyAsHomeNeeds() {
        // Home pairs with a thinner camera and then never asks it for a
        // picture. Two streams and a microphone are part of what it wants. The
        // order is what a home already holding the camera remembers, so a new
        // service may only ever be added at the end.
        XCTAssertEqual(BridgedItem.cameraServices().map(\.type), ["110", "112", "110"])
        let camera = BridgedItem.camera(id: "c", name: "Test", source: ClockCameraSource(),
                                        extraServices: [HAPService(type: "85", characteristics: [])])
        XCTAssertEqual(camera.services.map(\.type), ["110", "112", "110", "85"])
    }

    func testACameraDeclinesLiveVideoUnlessSomethingAnswersForIt() throws {
        // The app passes no streamer, so opening a tile must be turned down at
        // once: the same session back, marked as an error. With one, the
        // camera's declaration is identical and only the answer differs.
        final class Yes: VirtualCameraStreamer {
            var chosen: Data?
            func setUp(_ request: Data) -> Data? { Data([9, 9]) }
            func select(_ request: Data) { chosen = request }
        }
        var request = HAPTLV()
        request.append(1, Data(repeating: 7, count: 16))
        let written = request.encoded.base64EncodedString()
        func stream(_ services: [HAPService]) -> (setUp: HAPCharacteristic, selected: HAPCharacteristic) {
            let service = services[0]
            return (service.characteristics.first { $0.type == "118" }!, service.characteristics.first { $0.type == "117" }!)
        }

        let plain = stream(BridgedItem.cameraServices())
        plain.setUp.onWrite?(written)
        let refusal = HAPTLV(try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(plain.setUp.value as? String))))
        XCTAssertEqual(refusal[1], Data(repeating: 7, count: 16))
        XCTAssertEqual(refusal.byte(2), 2, "status 2 is an error: Home stops waiting")

        let yes = Yes()
        let answered = stream(BridgedItem.cameraServices(streamer: yes))
        answered.setUp.onWrite?(written)
        XCTAssertEqual(answered.setUp.value as? String, Data([9, 9]).base64EncodedString())
        answered.selected.onWrite?(Data([1, 2, 3]).base64EncodedString())
        XCTAssertEqual(yes.chosen, Data([1, 2, 3]))

        func shape(_ services: [HAPService]) -> [String] { services.flatMap { $0.characteristics.map { "\($0.type):\($0.permissions)" } } }
        XCTAssertEqual(shape(BridgedItem.cameraServices()), shape(BridgedItem.cameraServices(streamer: yes)),
                       "a streamer must not change what a home that holds the camera was told")
    }

    func testAnAccessoryNumberIsNeverGivenToSomethingElse() {
        // To the home a number IS the accessory: its room, its name, the
        // automations that use it. One that came back attached to a different
        // thing would inherit all of that.
        let store = directory.appendingPathComponent("bridge.json")
        func camera(_ id: String) -> BridgedItem { .camera(id: id, name: id, source: ClockCameraSource()) }
        let bridge = VirtualBridge(name: "Test", storageURL: store)
        bridge.setItems([camera("a"), camera("b")])
        XCTAssertEqual(bridge.accessoryNumber(for: "a"), 2, "1 is the bridge itself")
        XCTAssertEqual(bridge.accessoryNumber(for: "b"), 3)
        bridge.setItems([camera("b")])
        bridge.setItems([camera("b"), camera("c")])
        XCTAssertEqual(bridge.accessoryNumber(for: "c"), 4, "a's number must not be reused")
        XCTAssertEqual(bridge.itemIDs, ["b", "c"])

        // The same thing coming back, even after a restart, is the same accessory.
        let restarted = VirtualBridge(name: "Test", storageURL: store)
        restarted.setItems([camera("a"), camera("d")])
        XCTAssertEqual(restarted.accessoryNumber(for: "a"), 2)
        XCTAssertEqual(restarted.accessoryNumber(for: "d"), 5)
    }

    func testAStoredPictureIsWhatItsCameraShows() {
        let source = StoredImageSource()
        var shown: Data?? = nil
        source.render(width: 640, height: 360) { shown = $0 }
        XCTAssertEqual(shown, .some(nil), "nothing handed over yet")
        source.set(Data([0xFF, 0xD8, 1]))
        source.render(width: 640, height: 360) { shown = $0 }
        XCTAssertEqual(shown, .some(Data([0xFF, 0xD8, 1])))
    }

    func testAChangedDeclarationIsAnnouncedToAHomeThatHoldsTheAccessory() throws {
        func accessories(extra: Bool) -> [HAPAccessory] {
            var characteristics = [HAPCharacteristic(type: "20", format: "string", permissions: ["pr"], value: "x")]
            if extra { characteristics.append(HAPCharacteristic(type: "21", format: "string", permissions: ["pr"], value: "y")) }
            return [HAPAccessory(accessoryID: 1, services: [HAPService(type: "3E", characteristics: characteristics)])]
        }
        func number(_ store: URL) -> Int? { HAPIdentity.load(from: store)?.configurationNumber }
        func serve(_ store: URL, extra: Bool) {
            // What `start()` does first, without opening a port.
            HAPAccessoryServer(name: "Test", model: "Test", category: HAPAccessoryServer.Category.ipCamera,
                               accessories: accessories(extra: extra), storageURL: store).declarationChanged()
        }

        // Nobody holds a new accessory, so there is nobody to tell.
        let fresh = directory.appendingPathComponent("fresh.json")
        serve(fresh, extra: false)
        XCTAssertEqual(number(fresh), 1)
        serve(fresh, extra: false)
        XCTAssertEqual(number(fresh), 1, "the same declaration must not move the number")

        // An accessory in a home, saved before the fingerprint existed.
        let paired = directory.appendingPathComponent("paired.json")
        var identity = HAPIdentity.make()
        identity.pairings = [.init(identifier: "controller", publicKey: Data(repeating: 1, count: 32), isAdmin: true)]
        identity.save(to: paired)
        serve(paired, extra: false)
        XCTAssertEqual(number(paired), 2)
        serve(paired, extra: false)
        XCTAssertEqual(number(paired), 2)
        serve(paired, extra: true)
        XCTAssertEqual(number(paired), 3, "a changed declaration must be announced")
    }

    func testARenameIsAnnouncedAndANewValueIsNot() throws {
        func serve(_ store: URL, name: String, version: String) {
            let information = HAPService(type: "3E", characteristics: [
                HAPCharacteristic(type: "23", format: "string", permissions: ["pr"], value: name),
                HAPCharacteristic(type: "52", format: "string", permissions: ["pr"], value: version),
            ])
            HAPAccessoryServer(name: "Test", model: "Test", category: HAPAccessoryServer.Category.bridge,
                               accessories: [HAPAccessory(accessoryID: 1, services: [information])], storageURL: store).declarationChanged()
        }
        let store = directory.appendingPathComponent("renamed.json")
        var identity = HAPIdentity.make()
        identity.pairings = [.init(identifier: "controller", publicKey: Data(repeating: 1, count: 32), isAdmin: true)]
        identity.save(to: store)
        serve(store, name: "Kettle", version: "1.0")
        let before = HAPIdentity.load(from: store)?.configurationNumber
        serve(store, name: "Kettle", version: "1.1")
        XCTAssertEqual(HAPIdentity.load(from: store)?.configurationNumber, before, "a value that is not a name must not move the number")
        serve(store, name: "Tea Kettle", version: "1.1")
        XCTAssertEqual(HAPIdentity.load(from: store)?.configurationNumber, before.map { $0 + 1 },
                       "Apple Home reads a new name only when the number moves")
    }

    func testTheQRPayloadMatchesTheReferenceEncoding() throws {
        // What hap-nodejs produces for an IP camera with this code and setup id.
        var identity = HAPIdentity.make()
        identity.setupCode = "294-61-837"
        identity.setupID = "AB12"
        let store = directory.appendingPathComponent("camera.json")
        identity.save(to: store)
        let camera = HAPAccessoryServer(name: "Test", model: "Test", category: HAPAccessoryServer.Category.ipCamera,
                                        accessories: [], storageURL: store)
        XCTAssertEqual(camera.setupURI, "X-HM://00GWOTFT9AB12")
    }

    func testGeneratedSetupCodesAreNeverTrivial() {
        for _ in 0 ..< 200 {
            let digits = HAPIdentity.make().setupCode.replacingOccurrences(of: "-", with: "")
            XCTAssertEqual(digits.count, 8)
            XCTAssertGreaterThanOrEqual(Set(digits).count, 3)
            XCTAssertNotEqual(digits, "12345678")
            XCTAssertNotEqual(digits, "87654321")
        }
    }

    func testTheClockDrawsAJPEGAtTheSizeAskedFor() throws {
        let jpeg = try XCTUnwrap(ClockCameraSource.draw(width: 640, height: 360, at: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual([UInt8](jpeg.prefix(2)), [0xFF, 0xD8])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 640)
        XCTAssertEqual(image.height, 360)
    }

    func testAbsurdSizesAreClamped() throws {
        let jpeg = try XCTUnwrap(ClockCameraSource.draw(width: 20_000, height: 1, at: Date()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1920)
        XCTAssertEqual(image.height, 180)
    }
}

// MARK: - Homecast's own things, as Apple Home sees them

final class AppleHomeItemsTests: XCTestCase {
    private func bridge() -> VirtualBridge {
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-home-items-\(UUID().uuidString)").appendingPathComponent("bridge.json")
        return VirtualBridge(name: "Test", storageURL: store)
    }

    func testEachThingSwitchedOnBecomesAnAccessoryAndKeepsItsNumber() {
        let bridge = bridge()
        let items = AppleHomeItems(bridge: bridge)
        items.set([AppleHomeThing(id: "energy", name: "Energy", kind: .tile),
                   AppleHomeThing(id: "guest", name: "Guest Mode", kind: .toggle)])
        XCTAssertEqual(bridge.itemIDs, ["energy", "guest"])
        let energy = bridge.accessoryNumber(for: "energy"), guest = bridge.accessoryNumber(for: "guest")
        XCTAssertEqual([energy, guest], [2, 3])

        // Switched off, then on again: the same thing gets the same number,
        // and a new thing never gets an old one.
        items.set([AppleHomeThing(id: "guest", name: "Guest Mode", kind: .toggle)])
        XCTAssertEqual(bridge.itemIDs, ["guest"])
        items.set([AppleHomeThing(id: "guest", name: "Guest Mode", kind: .toggle),
                   AppleHomeThing(id: "energy", name: "Energy", kind: .tile),
                   AppleHomeThing(id: "wash", name: "Washing Finished", kind: .sensor)])
        XCTAssertEqual(bridge.accessoryNumber(for: "energy"), energy)
        XCTAssertEqual(bridge.accessoryNumber(for: "guest"), guest)
        XCTAssertEqual(bridge.accessoryNumber(for: "wash"), 4)
    }

    func testATileShowsItsNameUntilItsFirstPictureAndThenThePicture() {
        let pictures = TilePictures(name: "Energy")
        let drawn = expectation(description: "placeholder")
        pictures.still.render(width: 640, height: 360) { data in
            XCTAssertEqual(data?.prefix(2), Data([0xFF, 0xD8]), "a JPEG, so the tile never reads No Response")
            drawn.fulfill()
        }
        wait(for: [drawn], timeout: 5)

        let whole = Data([0xFF, 0xD8, 1]), glance = Data([0xFF, 0xD8, 2])
        pictures.set(whole, glance: glance)
        let shown = expectation(description: "pictures")
        shown.expectedFulfillmentCount = 2
        pictures.still.render(width: 640, height: 360) { XCTAssertEqual($0, glance); shown.fulfill() }
        pictures.whole.render(width: 1280, height: 720) { XCTAssertEqual($0, whole); shown.fulfill() }
        wait(for: [shown], timeout: 5)

        // With no glance, the strip shows the whole picture.
        pictures.set(whole, glance: nil)
        let same = expectation(description: "one picture")
        pictures.still.render(width: 640, height: 360) { XCTAssertEqual($0, whole); same.fulfill() }
        wait(for: [same], timeout: 5)
    }

    func testANumberIsASliderOverItsOwnRange() {
        let thing = AppleHomeThing(id: "comfort", name: "Comfort", kind: .number, minimum: 16, maximum: 26)
        XCTAssertEqual(AppleHomeItems.percent(21, in: thing), 50)
        XCTAssertEqual(AppleHomeItems.percent(40, in: thing), 100)
        XCTAssertEqual(AppleHomeItems.number(50, in: thing), 21)
        XCTAssertEqual(AppleHomeItems.number(0, in: thing), 16)
        let flat = AppleHomeThing(id: "flat", name: "Flat", kind: .number, minimum: 5, maximum: 5)
        XCTAssertEqual(AppleHomeItems.percent(5, in: flat), 0)
    }

    func testANewValueKeepsTheAccessoryAndARenameDeclaresItAgain() throws {
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-home-items-\(UUID().uuidString)").appendingPathComponent("bridge.json")
        let bridge = VirtualBridge(name: "Test", storageURL: store)
        let items = AppleHomeItems(bridge: bridge)
        let guest = AppleHomeThing(id: "guest", name: "Guest Mode", kind: .toggle)
        items.set([guest])
        let before = bridge.remembered.identity.databaseDigest
        items.setValue(true, of: "guest")
        items.set([guest])
        XCTAssertEqual(bridge.remembered.identity.databaseDigest, before, "a value is not a new shape")
        XCTAssertEqual(bridge.accessoryNumber(for: "guest"), 2)
    }

    func testWhatTheBridgeRemembersCanComeFromSomewhereElse() {
        let first = bridge()
        AppleHomeItems(bridge: first).set([AppleHomeThing(id: "energy", name: "Energy", kind: .tile)])
        let kept = first.remembered

        // A different Mac, handed what the first one remembered, is the same bridge.
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-home-items-\(UUID().uuidString)").appendingPathComponent("bridge.json")
        let second = VirtualBridge(name: "Test", storageURL: elsewhere, remembered: kept)
        XCTAssertEqual(second.serial, first.serial)
        XCTAssertEqual(second.setupCode, first.setupCode)
        AppleHomeItems(bridge: second).set([AppleHomeThing(id: "wash", name: "Laundry", kind: .tile),
                                           AppleHomeThing(id: "energy", name: "Energy", kind: .tile)])
        XCTAssertEqual(second.accessoryNumber(for: "energy"), 2, "the number it had on the first Mac")
        XCTAssertEqual(second.accessoryNumber(for: "wash"), 3)
    }

    func testAChangeToWhatItRemembersIsReportedSoItCanBeKept() {
        let bridge = bridge()
        let reported = expectation(description: "remembered")
        bridge.onRememberedChange = { remembered in
            if remembered.numbers.ids["energy"] == 2 { reported.fulfill() }
        }
        AppleHomeItems(bridge: bridge).set([AppleHomeThing(id: "energy", name: "Energy", kind: .tile)])
        wait(for: [reported], timeout: 5)
    }
}

// MARK: - Serving through the front door

import Network

/// Stands in for the front door: takes the bridge's spare connections, checks
/// what each says, and can play a hub being joined to one.
private final class PretendFrontDoor {
    let listener: NWListener
    let queue = DispatchQueue(label: "pretend-front-door")
    var spares: [NWConnection] = []
    var hellos: [[String: Any]] = []
    var onSpare: (() -> Void)?

    init(port: UInt16? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        listener.newConnectionHandler = { [weak self] connection in self?.take(connection) }
    }

    /// The front door goes away, taking every waiting connection with it.
    func stop() {
        listener.cancel()
        queue.sync { spares.forEach { $0.cancel() }; spares.removeAll() }
    }

    func start() -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        return listener.port?.rawValue ?? 0
    }

    private func take(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let line = data.split(separator: 0x0A).first,
                  let hello = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return }
            self.hellos.append(hello)
            connection.send(content: Data("{\"ok\": true}\n".utf8), completion: .contentProcessed { _ in
                self.spares.append(connection)
                self.onSpare?()
            })
        }
    }

    /// A hub connects, is joined to the oldest spare, and asks for the accessory list.
    func hubAsks(_ answer: @escaping (String) -> Void) {
        queue.async {
            guard !self.spares.isEmpty else { return answer("") }
            let spare = self.spares.removeFirst()
            spare.send(content: Data("GET /accessories HTTP/1.1\r\nHost: bridge\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            spare.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                answer(String(data: data ?? Data(), encoding: .utf8) ?? "")
            }
        }
    }
}

final class FrontDoorTests: XCTestCase {
    func testABridgeNotInTheHouseDialsOutIsReachedAndKeepsSparesWaiting() throws {
        let door = try PretendFrontDoor()
        let port = door.start()
        let twoWaiting = expectation(description: "two spares waiting")
        let replaced = expectation(description: "the used spare is replaced")
        var seen = 0
        door.onSpare = {
            seen += 1
            if seen == 2 { twoWaiting.fulfill() }
            if seen == 3 { replaced.fulfill() }
        }

        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("front-door-\(UUID().uuidString)").appendingPathComponent("bridge.json")
        let bridge = VirtualBridge(name: "Homecast", storageURL: store,
                                   frontDoor: HAPFrontDoor(host: "127.0.0.1", controlPort: port, publicPort: 20001, pass: "20001.99.signature"))
        try bridge.start()
        defer { bridge.stop() }
        wait(for: [twoWaiting], timeout: 10)

        // It said who it is, and it listens on nothing here.
        XCTAssertEqual(door.hellos.first?["pass"] as? String, "20001.99.signature")
        XCTAssertEqual(door.hellos.first?["kind"] as? String, "spare")
        XCTAssertNil(bridge.port)
        // What to announce is the front door's port, not one of this Mac's.
        XCTAssertEqual(bridge.announcement.port, 20001)
        XCTAssertEqual(bridge.announcement.txt["sf"], "1")
        XCTAssertEqual(bridge.announcement.txt["id"]?.replacingOccurrences(of: ":", with: ""), bridge.serial)

        // A hub joined to a spare is answered by the bridge: 470 is what an
        // accessory says to a request made before a session exists.
        let answered = expectation(description: "the bridge answers the hub")
        door.hubAsks { reply in
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 470"), reply)
            answered.fulfill()
        }
        wait(for: [answered, replaced], timeout: 10)
    }
}

final class FrontDoorAwayTests: XCTestCase {
    /// Measured 2026-12-09: the front door was restarted under a running
    /// bridge, the bridge's dials were refused, and it never dialled again. A
    /// home hub was then held at the door and dropped every 25 seconds.
    func testABridgeWhoseFrontDoorWasAwayDialsAgainWhenItIsBack() throws {
        let first = try PretendFrontDoor()
        let port = first.start()
        first.stop()                                        // nothing is listening there now

        let old = HAPAccessoryServer.dialPatience
        HAPAccessoryServer.dialPatience = 2
        defer { HAPAccessoryServer.dialPatience = old }
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("front-door-\(UUID().uuidString)").appendingPathComponent("bridge.json")
        let bridge = VirtualBridge(name: "Homecast", storageURL: store,
                                   frontDoor: HAPFrontDoor(host: "127.0.0.1", controlPort: port, publicPort: 20002, pass: "20002.99.signature"))
        try bridge.start()
        defer { bridge.stop() }
        Thread.sleep(forTimeInterval: 1.5)                  // its first dials are refused

        let back = try PretendFrontDoor(port: port)
        let waiting = expectation(description: "two spares waiting at the door that came back")
        var seen = 0
        back.onSpare = {
            seen += 1
            if seen == 2 { waiting.fulfill() }
        }
        XCTAssertEqual(back.start(), port)
        wait(for: [waiting], timeout: 15)
    }
}

final class AppleHomeOwnRuleTests: XCTestCase {
    func testHomecastsOwnAccessoriesAreKnownByTheirSerialNumber() {
        let serials: Set<String> = ["E0990D03E488"]
        XCTAssertTrue(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: "Homecast Bridge", serial: "E0990D03E488", serials: serials))
        XCTAssertTrue(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: "Virtual Switch", serial: "E0990D03E488-3", serials: serials))
        // Another maker's accessory, and one whose serial merely begins the same way.
        XCTAssertFalse(AppleHomeOwnRule.isOwn(manufacturer: "Eve", model: "Eve Energy", serial: "QV12K1A01234", serials: serials))
        XCTAssertFalse(AppleHomeOwnRule.isOwn(manufacturer: "Other", model: "Thing", serial: "E0990D03E4889", serials: serials))
    }

    func testBeforeTheSerialHasBeenReadWhatTheAccessorySaysAboutItselfIsEnough() {
        XCTAssertTrue(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: "Virtual Camera", serial: nil, serials: []))
        XCTAssertTrue(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: "Homecast Bridge", serial: "", serials: ["AA"]))
        XCTAssertFalse(AppleHomeOwnRule.isOwn(manufacturer: "Philips", model: "Virtual Camera", serial: nil, serials: []))
        XCTAssertFalse(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: nil, serial: nil, serials: []))
    }

    func testABridgeHomecastDoesNotKnowOfIsStillRecognisedWhileNoSerialsAreKnown() {
        // No list yet (the relay has just started): fall back on what it says it is.
        XCTAssertTrue(AppleHomeOwnRule.isOwn(manufacturer: "Homecast", model: "Virtual Switch", serial: "AABBCCDDEEFF-2", serials: []))
    }
}
