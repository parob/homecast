import CryptoKit
import Foundation
import Network

// A HomeKit accessory, served from this Mac.
//
// Apple Home treats whatever answers here as a device on the home's network:
// it finds it by its Bonjour announcement, pairs with it using the setup code,
// and from then on talks to it over an encrypted HTTP-like session. This file
// is that conversation: announcing, pairing, sessions, and the handful of
// requests a controller makes. What the accessory *is* (its services and
// characteristics) is handed in by the caller; see `VirtualCamera.swift`.
//
// It has no dependency on the rest of the app, so it also builds into the
// command-line harness used to test it against an independent controller.

// MARK: - What the accessory exposes

final class HAPCharacteristic {
    let type: String
    let format: String
    let permissions: [String]
    /// A JSON value: String, Int, Bool, Double, or nil.
    var value: Any?
    let extras: [String: Any]
    fileprivate(set) var instanceID = 0
    /// Called on the server's queue after a controller writes a new value.
    var onWrite: ((Any) -> Void)?

    init(type: String, format: String, permissions: [String], value: Any? = nil, extras: [String: Any] = [:]) {
        self.type = type
        self.format = format
        self.permissions = permissions
        self.value = value
        self.extras = extras
    }

    var isReadable: Bool { permissions.contains("pr") }
    var isWritable: Bool { permissions.contains("pw") }
    var supportsEvents: Bool { permissions.contains("ev") }
}

final class HAPService {
    let type: String
    let characteristics: [HAPCharacteristic]
    fileprivate(set) var instanceID = 0

    init(type: String, characteristics: [HAPCharacteristic]) {
        self.type = type
        self.characteristics = characteristics
    }
}

final class HAPAccessory {
    let accessoryID: Int
    let services: [HAPService]

    init(accessoryID: Int, services: [HAPService]) {
        self.accessoryID = accessoryID
        self.services = services
    }
}

protocol HAPAccessoryServerDelegate: AnyObject {
    /// A controller asked for a still image. Answer on any queue; nil means none could be made.
    func accessoryServer(_ server: HAPAccessoryServer, imageFor accessoryID: Int, width: Int, height: Int,
                         completion: @escaping (Data?) -> Void)
    /// The first controller paired, or the last one was removed.
    func accessoryServerDidChangePairing(_ server: HAPAccessoryServer)
}

// MARK: - What the accessory remembers

/// Everything that must survive a restart for the home to keep recognising
/// this accessory: who it is, its long-term key, and who it is paired with.
struct HAPIdentity: Codable {
    struct Pairing: Codable {
        var identifier: String
        var publicKey: Data
        var isAdmin: Bool
    }

    var deviceID: String
    var setupCode: String
    var setupID: String
    var signingKey: Data
    var configurationNumber: Int
    /// A fingerprint of the services and characteristics last published, so a
    /// change to them can be announced. Absent in identities saved before this existed.
    var databaseDigest: String?
    var pairings: [Pairing]

    static func make() -> HAPIdentity {
        let deviceID = HAPCrypto.random(6).map { String(format: "%02X", $0) }.joined(separator: ":")
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let setupID = String((0 ..< 4).map { _ in alphabet.randomElement() ?? "0" })
        return HAPIdentity(
            deviceID: deviceID,
            setupCode: makeSetupCode(),
            setupID: setupID,
            signingKey: Curve25519.Signing.PrivateKey().rawRepresentation,
            configurationNumber: 1,
            pairings: []
        )
    }

    /// Eight digits, never one of the patterns HomeKit refuses as too guessable.
    private static func makeSetupCode() -> String {
        let refused: Set<String> = ["12345678", "87654321"]
        while true {
            let digits = (0 ..< 8).map { _ in String(Int.random(in: 0 ... 9)) }.joined()
            if Set(digits).count < 3 || refused.contains(digits) { continue }
            let a = digits.prefix(3), b = digits.dropFirst(3).prefix(2), c = digits.suffix(3)
            return "\(a)-\(b)-\(c)"
        }
    }

    static func load(from url: URL) -> HAPIdentity? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HAPIdentity.self, from: data)
    }

    func save(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - The server

final class HAPAccessoryServer {
    /// HomeKit accessory categories used here.
    enum Category {
        static let bridge = 2
        static let ipCamera = 17
    }

    let name: String
    let model: String
    let category: Int
    weak var delegate: HAPAccessoryServerDelegate?

    private var accessories: [HAPAccessory]
    private let storageURL: URL
    private let requestedPort: UInt16
    private let log: (String) -> Void
    /// Step-by-step diagnostics: every connection, request and reply, without
    /// their contents. Off unless set — a home polls its accessories, so this
    /// is far too chatty for the app's log. Set it before `start()`.
    var trace: ((String) -> Void)?
    private let queue = DispatchQueue(label: "cloud.homecast.hap-accessory-server")

    private var identity: HAPIdentity
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]

    init(name: String, model: String, category: Int, accessories: [HAPAccessory], storageURL: URL,
         port: UInt16 = 0, log: @escaping (String) -> Void = { _ in }) {
        self.name = name
        self.model = model
        self.category = category
        self.accessories = accessories
        self.storageURL = storageURL
        requestedPort = port
        self.log = log

        if let saved = HAPIdentity.load(from: storageURL) {
            identity = saved
        } else {
            identity = HAPIdentity.make()
            identity.save(to: storageURL)
        }

        accessories.forEach(HAPAccessoryServer.number)
    }

    /// Instance ids are unique within an accessory and must not change
    /// between runs, so they follow the order the services were declared in.
    private static func number(_ accessory: HAPAccessory) {
        var next = 1
        for service in accessory.services {
            service.instanceID = next
            next += 1
            for characteristic in service.characteristics {
                characteristic.instanceID = next
                next += 1
            }
        }
    }

    /// A controller keeps its own copy of what an accessory offers and only
    /// reads it again when the configuration number it sees announced has gone
    /// up. So whenever what is declared changes — a new version of Homecast,
    /// or an accessory added to or taken off a bridge — the number has to
    /// move, or a home that already holds it goes on using the old shape.
    /// Returns whether anything changed. Call on the queue, or before sharing.
    /// `start()` does this; it is not private only so that it can be tested
    /// without opening a port.
    @discardableResult
    func declarationChanged() -> Bool {
        let digest = HAPAccessoryServer.digest(of: accessories)
        guard identity.databaseDigest != digest else { return false }
        if identity.databaseDigest != nil || !identity.pairings.isEmpty {
            identity.configurationNumber = identity.configurationNumber >= 65535 ? 1 : identity.configurationNumber + 1
        }
        identity.databaseDigest = digest
        identity.save(to: storageURL)
        return true
    }

    /// Replace everything this server offers. This is how a bridge gains and
    /// loses accessories while it runs: a home that holds the bridge reads the
    /// new list within seconds and adds or removes them itself, with nobody
    /// scanning anything (measured 2026-12-05). An accessory id must mean the
    /// same accessory for ever — the caller keeps that promise.
    func setAccessories(_ replacement: [HAPAccessory]) {
        queue.sync {
            replacement.forEach(HAPAccessoryServer.number)
            accessories = replacement
            let present = Set(replacement.map(\.accessoryID))
            for connection in connections.values {
                connection.subscriptions = connection.subscriptions.filter { key in
                    Int(key.split(separator: ".").first ?? "").map(present.contains) ?? false
                }
            }
            // Before it starts, a server is still being put together: only
            // what it offers once it is running is worth announcing.
            if listener != nil, declarationChanged() {
                trace?("declaration changed: \(replacement.count) accessories, configuration number \(identity.configurationNumber)")
                advertise()
            }
        }
    }

    /// The shape of what is offered — which services, which characteristics,
    /// what may be done with each — and no values but the names. A name is a
    /// value, yet a home reads it only when it reads the shape: a rename that
    /// did not move the configuration number reached Apple Home only when
    /// something else changed later (seen 2026-12-05). It follows our name
    /// until the person renames the accessory in Apple Home; theirs then wins.
    private static func digest(of accessories: [HAPAccessory]) -> String {
        var shape = ""
        for accessory in accessories {
            shape += "a\(accessory.accessoryID);"
            for service in accessory.services {
                shape += "s\(service.instanceID):\(service.type);"
                for characteristic in service.characteristics {
                    shape += "c\(characteristic.instanceID):\(characteristic.type):\(characteristic.format):"
                        + characteristic.permissions.sorted().joined(separator: ",") + ";"
                    if characteristic.type == "23", let name = characteristic.value as? String { shape += "n\(name);" }
                }
            }
        }
        return SHA256.hash(data: Data(shape.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Public state

    var deviceID: String { queue.sync { identity.deviceID } }
    var setupCode: String { queue.sync { identity.setupCode } }
    var isPaired: Bool { queue.sync { !identity.pairings.isEmpty } }
    var port: UInt16? { queue.sync { listener?.port?.rawValue } }

    /// The payload of the QR code Apple's Home app scans to add this accessory.
    var setupURI: String {
        queue.sync {
            let code = UInt64(identity.setupCode.replacingOccurrences(of: "-", with: "")) ?? 0
            var low = code | (1 << 28)                    // reachable over IP
            if category & 1 == 1 { low |= 1 << 31 }
            let payload = (UInt64(category >> 1) << 32) | low
            let encoded = String(payload, radix: 36, uppercase: true)
            return "X-HM://" + String(repeating: "0", count: max(0, 9 - encoded.count)) + encoded + identity.setupID
        }
    }

    func start() throws {
        try queue.sync {
            guard listener == nil else { return }
            // A controller that leaves the network says nothing: its connection
            // looks open for ever (seen 2026-12-05, when the Mac changed Wi-Fi).
            // Keepalive probes notice within about a minute and let it close.
            let tcp = NWProtocolTCP.Options()
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
            tcp.keepaliveInterval = 10
            tcp.keepaliveCount = 3
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            let port = requestedPort == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.log("listening on port \(listener.port?.rawValue ?? 0)")
                case let .failed(error): self.log("listener failed: \(error)")
                default: break
                }
            }
            self.listener = listener
            declarationChanged()
            advertise()
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.network.cancel() }
            connections.removeAll()
        }
    }

    /// Forget every controller, so the accessory can be added afresh.
    func removeAllPairings() {
        queue.sync {
            identity.pairings.removeAll()
            pairingsChanged()
        }
    }

    /// Give a characteristic a new value and tell the controllers watching it.
    /// A `momentary` value is announced and not kept: a press, not a state.
    func update(_ characteristic: HAPCharacteristic, to value: Any, accessoryID: Int, momentary: Bool = false) {
        queue.async {
            characteristic.value = value
            let key = "\(accessoryID).\(characteristic.instanceID)"
            let body = self.json(["characteristics": [["aid": accessoryID, "iid": characteristic.instanceID, "value": value]]])
            var told = 0
            for connection in self.connections.values where connection.subscriptions.contains(key) && connection.writeKey != nil {
                self.send(connection, message: "EVENT/1.0 200 OK", contentType: "application/hap+json", body: body)
                told += 1
            }
            self.trace?("event \(key) sent to \(told) controller(s)")
            if momentary { characteristic.value = nil }
        }
    }

    /// Tell subscribed controllers that a characteristic changed.
    func notifyChange(of characteristic: HAPCharacteristic, accessoryID: Int) {
        queue.async {
            let key = "\(accessoryID).\(characteristic.instanceID)"
            let body = self.json(["characteristics": [[
                "aid": accessoryID, "iid": characteristic.instanceID, "value": characteristic.value ?? NSNull(),
            ]]])
            for connection in self.connections.values where connection.subscriptions.contains(key) && connection.writeKey != nil {
                self.send(connection, message: "EVENT/1.0 200 OK", contentType: "application/hap+json", body: body)
            }
        }
    }

    // MARK: Announcing

    private func advertise() {
        var record = NWTXTRecord()
        record["c#"] = String(identity.configurationNumber)
        record["ff"] = "0"
        record["id"] = identity.deviceID
        record["md"] = model
        record["pv"] = "1.1"
        record["s#"] = "1"
        record["sf"] = identity.pairings.isEmpty ? "1" : "0"   // 1 = waiting to be paired
        record["ci"] = String(category)
        let digest = SHA512.hash(data: Data((identity.setupID + identity.deviceID).utf8))
        record["sh"] = Data(digest.prefix(4)).base64EncodedString()
        listener?.service = NWListener.Service(name: name, type: "_hap._tcp", domain: nil, txtRecord: record)
    }

    private func pairingsChanged() {
        identity.save(to: storageURL)
        advertise()
        let delegate = self.delegate
        DispatchQueue.main.async { delegate?.accessoryServerDidChangePairing(self) }
    }

    // MARK: Connections

    private final class Connection {
        let network: NWConnection
        var encrypted = Data()          // bytes off the wire, once a session is up
        var plain = Data()              // HTTP bytes waiting to be parsed
        var readKey: SymmetricKey?
        var writeKey: SymmetricKey?
        var readCount: UInt64 = 0
        var writeCount: UInt64 = 0
        var setup: HAPSRPServer?
        var setupKey: Data?
        var verifyShared: Data?
        var verifyKey: SymmetricKey?
        var verifyOurPublic: Data?
        var verifyTheirPublic: Data?
        var controller: HAPIdentity.Pairing?
        var subscriptions = Set<String>()
        /// Only for telling connections apart in the trace.
        let number: Int
        private static var count = 0

        init(_ network: NWConnection) {
            self.network = network
            Connection.count += 1
            number = Connection.count
        }
    }

    private struct Request {
        var method: String
        var path: String
        var query: [String: String]
        var body: Data
    }

    private func accept(_ network: NWConnection) {
        let connection = Connection(network)
        connections[ObjectIdentifier(connection)] = connection
        trace?("connection \(connection.number) opened")
        network.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.trace?("connection \(connection.number) closed")
                self.connections[ObjectIdentifier(connection)] = nil
            default: break
            }
        }
        network.start(queue: queue)
        receive(connection)
    }

    private func receive(_ connection: Connection) {
        connection.network.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard self.absorb(data, from: connection) else {
                    connection.network.cancel()
                    return
                }
                while let request = self.nextRequest(connection) { self.handle(request, on: connection) }
                if !connection.plain.isEmpty || !connection.encrypted.isEmpty {
                    self.trace?("connection \(connection.number) holding an unfinished request (\(connection.plain.count) plain, \(connection.encrypted.count) sealed bytes)")
                }
            }
            if complete || error != nil {
                self.trace?("connection \(connection.number) ended by \(error.map { "an error: \($0)" } ?? "the controller")")
                connection.network.cancel()
            } else {
                self.receive(connection)
            }
        }
    }

    /// Adds wire bytes to the connection, unsealing them once a session exists.
    /// Returns false when a frame fails its check, which ends the connection.
    private func absorb(_ data: Data, from connection: Connection) -> Bool {
        guard let key = connection.readKey else {
            connection.plain.append(data)
            return true
        }
        connection.encrypted.append(data)
        while connection.encrypted.count >= 2 {
            let bytes = connection.encrypted
            let start = bytes.startIndex
            let length = Int(bytes[start]) | (Int(bytes[start + 1]) << 8)
            guard bytes.count >= 2 + length + 16 else { break }
            let header = Data(bytes[start ..< start + 2])
            let sealed = Data(bytes[start + 2 ..< start + 2 + length + 16])
            guard let opened = HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce(counter: connection.readCount),
                                              authenticating: header) else {
                log("a frame failed its integrity check; closing the connection")
                return false
            }
            connection.readCount += 1
            connection.plain.append(opened)
            connection.encrypted = Data(bytes[(start + 2 + length + 16)...])
        }
        return true
    }

    private func nextRequest(_ connection: Connection) -> Request? {
        let buffer = connection.plain
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex ..< headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else {
            connection.plain = Data()
            return nil
        }
        var contentLength = 0
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.endIndex - bodyStart >= contentLength else { return nil }
        let body = Data(buffer[bodyStart ..< bodyStart + contentLength])
        connection.plain = Data(buffer[(bodyStart + contentLength)...])

        let target = String(requestLine[1])
        let pieces = target.split(separator: "?", maxSplits: 1)
        var query: [String: String] = [:]
        if pieces.count == 2 {
            for pair in pieces[1].split(separator: "&") {
                let keyValue = pair.split(separator: "=", maxSplits: 1)
                query[String(keyValue[0])] = keyValue.count == 2 ? String(keyValue[1]) : ""
            }
        }
        return Request(method: String(requestLine[0]), path: pieces.first.map(String.init) ?? "/", query: query, body: body)
    }

    // MARK: Replies

    private static let reasons: [Int: String] = [
        200: "OK", 204: "No Content", 207: "Multi-Status", 400: "Bad Request", 404: "Not Found",
        422: "Unprocessable Entity", 470: "Connection Authorization Required", 500: "Internal Server Error",
    ]

    private func reply(_ connection: Connection, status: Int, contentType: String? = nil, body: Data = Data()) {
        let reason = HAPAccessoryServer.reasons[status] ?? "OK"
        trace?("connection \(connection.number) answered \(status) (\(body.count) bytes)")
        send(connection, message: "HTTP/1.1 \(status) \(reason)", contentType: contentType, body: body, omitLength: status == 204)
    }

    private func send(_ connection: Connection, message: String, contentType: String?, body: Data, omitLength: Bool = false) {
        var head = message + "\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        if !omitLength { head += "Content-Length: \(body.count)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8) + body

        if let key = connection.writeKey {
            var sealedFrames = Data()
            var offset = data.startIndex
            while offset < data.endIndex {
                let length = min(1024, data.endIndex - offset)
                let header = Data([UInt8(length & 0xFF), UInt8(length >> 8)])
                guard let sealed = HAPCrypto.seal(Data(data[offset ..< offset + length]), key: key,
                                                  nonce: HAPCrypto.nonce(counter: connection.writeCount),
                                                  authenticating: header) else { return }
                connection.writeCount += 1
                sealedFrames.append(header)
                sealedFrames.append(sealed)
                offset += length
            }
            data = sealedFrames
        }
        connection.network.send(content: data, completion: .contentProcessed { _ in })
    }

    private func replyPairing(_ connection: Connection, _ build: (inout HAPTLV) -> Void) {
        var tlv = HAPTLV()
        build(&tlv)
        reply(connection, status: 200, contentType: "application/pairing+tlv8", body: tlv.encoded)
    }

    private func replyPairingError(_ connection: Connection, state: UInt8, code: UInt8) {
        trace?("connection \(connection.number) pairing step \(state) refused, error \(code)")
        replyPairing(connection) { tlv in
            tlv.append(HAPTLV.Kind.state, byte: state)
            tlv.append(HAPTLV.Kind.error, byte: code)
        }
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    private func replyStatus(_ connection: Connection, http: Int, hapStatus: Int) {
        reply(connection, status: http, contentType: "application/hap+json", body: json(["status": hapStatus]))
    }

    // MARK: Routing

    private enum Status {
        static let insufficientPrivileges = -70401
        static let unableToCommunicate = -70402
        static let readOnly = -70404
        static let writeOnly = -70405
        static let notificationNotSupported = -70406
        static let resourceDoesNotExist = -70409
        static let invalidValue = -70410
    }

    private func handle(_ request: Request, on connection: Connection) {
        if let trace {
            var line = "connection \(connection.number) \(connection.readKey == nil ? "plain" : "session") \(request.method) \(request.path)"
            // Which characteristics, and whether each is read, written or subscribed to — never a value.
            if let ids = request.query["id"] { line += " ids \(ids.removingPercentEncoding ?? ids)" }
            if request.method == "PUT", request.path == "/characteristics",
               let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
               let writes = object["characteristics"] as? [[String: Any]] {
                line += " " + writes.map { write in
                    let kinds = write.keys.filter { $0 != "aid" && $0 != "iid" }.sorted().joined(separator: "+")
                    return "\(write["aid"] ?? "?").\(write["iid"] ?? "?"):\(kinds)"
                }.joined(separator: " ")
            }
            if request.path == "/pair-setup" || request.path == "/pair-verify" || request.path == "/pairings" {
                // The step and the options asked for — never the keys or proofs.
                let tlv = HAPTLV(request.body)
                line += " step \(tlv.byte(HAPTLV.Kind.state).map(String.init) ?? "?")"
                if let method = tlv.byte(HAPTLV.Kind.method) { line += " method \(method)" }
                if let flags = tlv[0x13] { line += " flags \(flags.map { String(format: "%02x", $0) }.joined())" }
            } else if request.path == "/resource",
                      let asked = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
                // Which camera, what size, and whether Home is asking on its usual round (0) or because something happened (1).
                line += " accessory \(asked["aid"] ?? "-") \(asked["image-width"] ?? "?")x\(asked["image-height"] ?? "?") reason \(asked["reason"] ?? "-")"
            } else {
                line += " (\(request.body.count) bytes)"
            }
            trace(line)
        }
        switch (request.method, request.path) {
        case ("POST", "/pair-setup"): pairSetup(request, connection)
        case ("POST", "/pair-verify"): pairVerify(request, connection)
        case ("POST", "/identify"):
            // Only an accessory nobody owns yet may be asked to identify itself this way.
            if identity.pairings.isEmpty {
                reply(connection, status: 204)
            } else {
                replyStatus(connection, http: 400, hapStatus: Status.insufficientPrivileges)
            }
        default:
            guard connection.controller != nil else {
                replyStatus(connection, http: 470, hapStatus: Status.insufficientPrivileges)
                return
            }
            switch (request.method, request.path) {
            case ("GET", "/accessories"): reply(connection, status: 200, contentType: "application/hap+json", body: json(database()))
            case ("GET", "/characteristics"): readCharacteristics(request, connection)
            case ("PUT", "/characteristics"): writeCharacteristics(request, connection)
            case ("PUT", "/prepare"): replyStatus(connection, http: 200, hapStatus: 0)
            case ("POST", "/pairings"): pairings(request, connection)
            case ("POST", "/resource"): resource(request, connection)
            default: reply(connection, status: 404)
            }
        }
    }

    // MARK: Pair setup — proving the controller knows the setup code

    private func pairSetup(_ request: Request, _ connection: Connection) {
        let tlv = HAPTLV(request.body)
        switch tlv.byte(HAPTLV.Kind.state) {
        case 1:
            guard identity.pairings.isEmpty else {
                // Already owned: further controllers are added by the owner, not by the setup code.
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unavailable)
                return
            }
            let setup = HAPSRPServer(username: "Pair-Setup", password: identity.setupCode)
            connection.setup = setup
            connection.setupKey = nil
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 2)
                reply.append(HAPTLV.Kind.salt, setup.salt)
                reply.append(HAPTLV.Kind.publicKey, setup.publicKey)
            }

        case 3:
            guard let setup = connection.setup,
                  let publicKey = tlv[HAPTLV.Kind.publicKey], let proof = tlv[HAPTLV.Kind.proof],
                  let result = setup.finish(clientPublicKey: publicKey, clientProof: proof)
            else {
                log("pair-setup: the controller's proof did not match the setup code")
                replyPairingError(connection, state: 4, code: HAPTLV.ErrorCode.authentication)
                return
            }
            connection.setupKey = result.key
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 4)
                reply.append(HAPTLV.Kind.proof, result.proof)
            }

        case 5:
            guard let sessionKey = connection.setupKey, let sealed = tlv[HAPTLV.Kind.encryptedData] else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.unknown)
                return
            }
            let key = HAPCrypto.deriveKey(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
            guard let opened = HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce("PS-Msg05")) else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.authentication)
                return
            }
            let inner = HAPTLV(opened)
            guard let controllerID = inner[HAPTLV.Kind.identifier], let controllerKey = inner[HAPTLV.Kind.publicKey],
                  let signature = inner[HAPTLV.Kind.signature],
                  let verifyingKey = try? Curve25519.Signing.PublicKey(rawRepresentation: controllerKey)
            else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.authentication)
                return
            }
            let controllerProof = HAPCrypto.bytes(of: HAPCrypto.deriveKey(
                sessionKey, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info"))
            guard verifyingKey.isValidSignature(signature, for: controllerProof + controllerID + controllerKey) else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.authentication)
                return
            }

            guard let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: identity.signingKey) else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.unknown)
                return
            }
            let accessoryID = Data(identity.deviceID.utf8)
            let accessoryKey = signingKey.publicKey.rawRepresentation
            let accessoryProof = HAPCrypto.bytes(of: HAPCrypto.deriveKey(
                sessionKey, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info"))
            guard let accessorySignature = try? signingKey.signature(for: accessoryProof + accessoryID + accessoryKey) else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.unknown)
                return
            }
            var answer = HAPTLV()
            answer.append(HAPTLV.Kind.identifier, accessoryID)
            answer.append(HAPTLV.Kind.publicKey, accessoryKey)
            answer.append(HAPTLV.Kind.signature, accessorySignature)
            guard let sealedAnswer = HAPCrypto.seal(answer.encoded, key: key, nonce: HAPCrypto.nonce("PS-Msg06")) else {
                replyPairingError(connection, state: 6, code: HAPTLV.ErrorCode.unknown)
                return
            }

            // The controller that pairs with the setup code owns the accessory.
            let identifier = String(decoding: controllerID, as: UTF8.self)
            identity.pairings.removeAll { $0.identifier == identifier }
            identity.pairings.append(.init(identifier: identifier, publicKey: controllerKey, isAdmin: true))
            connection.setup = nil
            connection.setupKey = nil
            log("paired with a controller")
            pairingsChanged()
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 6)
                reply.append(HAPTLV.Kind.encryptedData, sealedAnswer)
            }

        default:
            replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
        }
    }

    // MARK: Pair verify — opening a session with a controller already paired

    private func pairVerify(_ request: Request, _ connection: Connection) {
        let tlv = HAPTLV(request.body)
        switch tlv.byte(HAPTLV.Kind.state) {
        case 1:
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            guard let theirPublic = tlv[HAPTLV.Kind.publicKey],
                  let theirKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirPublic),
                  let secret = try? ephemeral.sharedSecretFromKeyAgreement(with: theirKey),
                  let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: identity.signingKey)
            else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                return
            }
            let shared = secret.withUnsafeBytes { Data($0) }
            let ourPublic = ephemeral.publicKey.rawRepresentation
            let accessoryID = Data(identity.deviceID.utf8)
            let key = HAPCrypto.deriveKey(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            var inner = HAPTLV()
            inner.append(HAPTLV.Kind.identifier, accessoryID)
            guard let signature = try? signingKey.signature(for: ourPublic + accessoryID + theirPublic) else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                return
            }
            inner.append(HAPTLV.Kind.signature, signature)
            guard let sealed = HAPCrypto.seal(inner.encoded, key: key, nonce: HAPCrypto.nonce("PV-Msg02")) else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                return
            }
            connection.verifyShared = shared
            connection.verifyKey = key
            connection.verifyOurPublic = ourPublic
            connection.verifyTheirPublic = theirPublic
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 2)
                reply.append(HAPTLV.Kind.publicKey, ourPublic)
                reply.append(HAPTLV.Kind.encryptedData, sealed)
            }

        case 3:
            guard let shared = connection.verifyShared, let key = connection.verifyKey,
                  let ourPublic = connection.verifyOurPublic, let theirPublic = connection.verifyTheirPublic,
                  let sealed = tlv[HAPTLV.Kind.encryptedData],
                  let opened = HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.nonce("PV-Msg03"))
            else {
                replyPairingError(connection, state: 4, code: HAPTLV.ErrorCode.authentication)
                return
            }
            let inner = HAPTLV(opened)
            guard let controllerID = inner[HAPTLV.Kind.identifier], let signature = inner[HAPTLV.Kind.signature],
                  let pairing = identity.pairings.first(where: { $0.identifier == String(decoding: controllerID, as: UTF8.self) }),
                  let verifyingKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pairing.publicKey),
                  verifyingKey.isValidSignature(signature, for: theirPublic + controllerID + ourPublic)
            else {
                replyPairingError(connection, state: 4, code: HAPTLV.ErrorCode.authentication)
                return
            }
            // This answer is the last thing sent in the clear; everything after is sealed.
            replyPairing(connection) { reply in reply.append(HAPTLV.Kind.state, byte: 4) }
            connection.writeKey = HAPCrypto.deriveKey(shared, salt: "Control-Salt", info: "Control-Read-Encryption-Key")
            connection.readKey = HAPCrypto.deriveKey(shared, salt: "Control-Salt", info: "Control-Write-Encryption-Key")
            connection.controller = pairing
            connection.verifyShared = nil
            connection.verifyKey = nil

        default:
            replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
        }
    }

    // MARK: Pairings — the owner adding and removing other controllers

    private func pairings(_ request: Request, _ connection: Connection) {
        guard connection.controller?.isAdmin == true else {
            replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.authentication)
            return
        }
        let tlv = HAPTLV(request.body)
        switch tlv.byte(HAPTLV.Kind.method) {
        case 3: // add, or change the rights of, a controller
            guard let identifierData = tlv[HAPTLV.Kind.identifier], let publicKey = tlv[HAPTLV.Kind.publicKey] else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                return
            }
            let identifier = String(decoding: identifierData, as: UTF8.self)
            let isAdmin = (tlv.byte(HAPTLV.Kind.permissions) ?? 0) & 1 == 1
            if let index = identity.pairings.firstIndex(where: { $0.identifier == identifier }) {
                guard identity.pairings[index].publicKey == publicKey else {
                    replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                    return
                }
                identity.pairings[index].isAdmin = isAdmin
            } else {
                guard identity.pairings.count < 16 else {
                    replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.maxPeers)
                    return
                }
                identity.pairings.append(.init(identifier: identifier, publicKey: publicKey, isAdmin: isAdmin))
            }
            pairingsChanged()
            replyPairing(connection) { reply in reply.append(HAPTLV.Kind.state, byte: 2) }

        case 4: // remove a controller
            guard let identifierData = tlv[HAPTLV.Kind.identifier] else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
                return
            }
            let identifier = String(decoding: identifierData, as: UTF8.self)
            identity.pairings.removeAll { $0.identifier == identifier }
            // An accessory with no owner left is unowned: nobody could manage it otherwise.
            if !identity.pairings.contains(where: { $0.isAdmin }) { identity.pairings.removeAll() }
            pairingsChanged()
            replyPairing(connection) { reply in reply.append(HAPTLV.Kind.state, byte: 2) }
            let remaining = Set(identity.pairings.map(\.identifier))
            for other in connections.values {
                if let controller = other.controller, !remaining.contains(controller.identifier) {
                    // Let the answer above leave before the removed controller's sessions close.
                    queue.asyncAfter(deadline: .now() + 0.5) { other.network.cancel() }
                }
            }

        case 5: // list
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 2)
                for (index, pairing) in identity.pairings.enumerated() {
                    if index > 0 { reply.append(HAPTLV.Kind.separator, Data()) }
                    reply.append(HAPTLV.Kind.identifier, Data(pairing.identifier.utf8))
                    reply.append(HAPTLV.Kind.publicKey, pairing.publicKey)
                    reply.append(HAPTLV.Kind.permissions, byte: pairing.isAdmin ? 1 : 0)
                }
            }

        default:
            replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unknown)
        }
    }

    // MARK: The accessory database

    private func database() -> [String: Any] {
        ["accessories": accessories.map { accessory in
            [
                "aid": accessory.accessoryID,
                "services": accessory.services.map { service in
                    [
                        "iid": service.instanceID,
                        "type": service.type,
                        "characteristics": service.characteristics.map { describe($0) },
                    ] as [String: Any]
                },
            ] as [String: Any]
        }]
    }

    private func describe(_ characteristic: HAPCharacteristic) -> [String: Any] {
        var entry: [String: Any] = [
            "iid": characteristic.instanceID,
            "type": characteristic.type,
            "format": characteristic.format,
            "perms": characteristic.permissions,
        ]
        // A write-only characteristic has no value to report.
        if characteristic.isReadable { entry["value"] = characteristic.value ?? NSNull() }
        for (key, value) in characteristic.extras { entry[key] = value }
        return entry
    }

    private func find(_ accessoryID: Int, _ instanceID: Int) -> HAPCharacteristic? {
        guard let accessory = accessories.first(where: { $0.accessoryID == accessoryID }) else { return nil }
        for service in accessory.services {
            if let match = service.characteristics.first(where: { $0.instanceID == instanceID }) { return match }
        }
        return nil
    }

    private func readCharacteristics(_ request: Request, _ connection: Connection) {
        let wanted = (request.query["id"] ?? "").split(separator: ",")
        var entries: [[String: Any]] = []
        var anyFailed = false
        for item in wanted {
            let parts = item.split(separator: ".")
            guard parts.count == 2, let accessoryID = Int(parts[0]), let instanceID = Int(parts[1]) else { continue }
            var entry: [String: Any] = ["aid": accessoryID, "iid": instanceID]
            if let characteristic = find(accessoryID, instanceID) {
                if characteristic.isReadable {
                    entry["value"] = characteristic.value ?? NSNull()
                    if request.query["type"] == "1" { entry["type"] = characteristic.type }
                    if request.query["perms"] == "1" { entry["perms"] = characteristic.permissions }
                    if request.query["meta"] == "1" { entry["format"] = characteristic.format }
                    if request.query["ev"] == "1" {
                        entry["ev"] = connection.subscriptions.contains("\(accessoryID).\(instanceID)")
                    }
                } else {
                    entry["status"] = Status.writeOnly
                    anyFailed = true
                }
            } else {
                entry["status"] = Status.resourceDoesNotExist
                anyFailed = true
            }
            entries.append(entry)
        }
        if anyFailed {
            entries = entries.map { entry in
                var entry = entry
                if entry["status"] == nil { entry["status"] = 0 }
                return entry
            }
        }
        reply(connection, status: anyFailed ? 207 : 200, contentType: "application/hap+json",
              body: json(["characteristics": entries]))
    }

    private func writeCharacteristics(_ request: Request, _ connection: Connection) {
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let items = object["characteristics"] as? [[String: Any]]
        else {
            replyStatus(connection, http: 400, hapStatus: Status.invalidValue)
            return
        }
        var results: [[String: Any]] = []
        var needsBody = false
        for item in items {
            guard let accessoryID = item["aid"] as? Int, let instanceID = item["iid"] as? Int else { continue }
            var result: [String: Any] = ["aid": accessoryID, "iid": instanceID, "status": 0]
            guard let characteristic = find(accessoryID, instanceID) else {
                result["status"] = Status.resourceDoesNotExist
                needsBody = true
                results.append(result)
                continue
            }
            if let subscribe = item["ev"] as? Bool {
                if characteristic.supportsEvents {
                    let key = "\(accessoryID).\(instanceID)"
                    if subscribe { connection.subscriptions.insert(key) } else { connection.subscriptions.remove(key) }
                } else {
                    result["status"] = Status.notificationNotSupported
                    needsBody = true
                }
            }
            if let value = item["value"], !(value is NSNull) {
                if characteristic.isWritable {
                    characteristic.value = value
                    characteristic.onWrite?(value)
                    // "r" asks for the value the write produced, in the same answer.
                    if item["r"] as? Bool == true {
                        result["value"] = characteristic.value ?? NSNull()
                        needsBody = true
                    }
                } else {
                    result["status"] = Status.readOnly
                    needsBody = true
                }
            }
            results.append(result)
        }
        if needsBody {
            reply(connection, status: 207, contentType: "application/hap+json", body: json(["characteristics": results]))
        } else {
            reply(connection, status: 204)
        }
    }

    // MARK: Still images

    private func resource(_ request: Request, _ connection: Connection) {
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              object["resource-type"] as? String == "image",
              let delegate
        else {
            replyStatus(connection, http: 400, hapStatus: Status.invalidValue)
            return
        }
        let width = object["image-width"] as? Int ?? 1280
        let height = object["image-height"] as? Int ?? 720
        let accessoryID = object["aid"] as? Int ?? accessories.first?.accessoryID ?? 1
        delegate.accessoryServer(self, imageFor: accessoryID, width: width, height: height) { [weak self, weak connection] image in
            guard let self else { return }
            self.queue.async {
                guard let connection else { return }
                if let image, !image.isEmpty {
                    self.reply(connection, status: 200, contentType: "image/jpeg", body: image)
                } else {
                    self.replyStatus(connection, http: 500, hapStatus: Status.unableToCommunicate)
                }
            }
        }
    }
}
