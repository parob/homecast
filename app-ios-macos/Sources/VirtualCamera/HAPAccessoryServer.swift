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
// Announcing is not always this file's job. A bridge that is not in the house
// (one hosted on a relay Homecast runs) cannot announce itself there: it dials
// out to a front door at a public address, serves over the connections it
// opened, and something inside the house announces that address for it. See
// `HAPFrontDoor`.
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
    /// Which connection made the write `onWrite` is being called for. Only a
    /// number to tell connections apart: the server says the same number again
    /// when that connection ends (`onControllerLeft`).
    fileprivate(set) var writtenBy: Int?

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
    /// How many times a controller has tried the setup code and had it wrong,
    /// over the whole life of this identity. Absent in identities saved before
    /// this was counted, which reads as none.
    var failedSetupAttempts: Int?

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

// MARK: - Who may try the setup code

/// Whose turn it is to try the setup code.
///
/// HomeKit lets one controller at a time attempt to pair with the code, and
/// answers anyone else "busy". The turn belongs to a connection: it is given
/// up when that connection finishes, fails or closes, and it can be taken from
/// one that has stopped making progress, so a controller that began and walked
/// away does not hold everyone else out.
struct HAPSetupTurn<Holder: Hashable> {
    private(set) var holder: Holder?
    private var touched = Date.distantPast

    /// Whether `who` may begin. `alive` says whether the present holder is
    /// still there at all.
    mutating func begin(_ who: Holder, now: Date = Date(), patience: TimeInterval, alive: (Holder) -> Bool) -> Bool {
        if let holder, holder != who, alive(holder), now.timeIntervalSince(touched) < patience { return false }
        holder = who
        touched = now
        return true
    }

    func belongs(to who: Holder) -> Bool { holder == who }

    /// The holder made progress: its patience starts again.
    mutating func touch(_ who: Holder, now: Date = Date()) {
        if holder == who { touched = now }
    }

    mutating func release(_ who: Holder) {
        if holder == who { holder = nil }
    }
}

// MARK: - Where it is reached

/// The front door: a public address that passes a home hub's connection
/// through to this bridge, for a bridge that is not in the house. The bridge
/// dials in to `controlPort` and leaves spare connections waiting; a hub that
/// connects to `publicPort` is joined to one. `pass` is what the server signed
/// to say this bridge may serve that port.
struct HAPFrontDoor: Equatable {
    var host: String
    var controlPort: UInt16
    var publicPort: UInt16
    var pass: String
}

/// What to announce on a home's network for Apple Home to find a bridge.
/// Nothing in it is secret; the setup code is not part of it.
struct HAPAnnouncement: Equatable {
    var name: String
    var port: UInt16
    var txt: [String: String]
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
    /// Whether the bridge is serving. The listener used to stand for this, but
    /// a bridge behind the front door has no listener.
    private var running = false
    private(set) var frontDoor: HAPFrontDoor?
    private var dialing = 0
    private var topUp: DispatchWorkItem?
    private var spareTimer: DispatchSourceTimer?

    /// What the bridge remembers changed: a controller added or removed, or the
    /// configuration number moved. Called on the main queue with the whole of
    /// it, so it can be kept somewhere that outlives this Mac.
    var onIdentityChange: ((HAPIdentity) -> Void)?
    /// What should be announced changed (it carries whether the bridge is
    /// paired and its configuration number). Called on the main queue.
    var onAnnouncementChange: (() -> Void)?
    /// A controller's session began or ended. Called on the main queue.
    var onSessionsChange: (() -> Void)?
    /// A connection ended. Called on the server's queue with the number
    /// `HAPCharacteristic.writtenBy` carried for its writes, so that whatever
    /// a controller started (a live stream) can end with it.
    var onControllerLeft: ((Int) -> Void)?

    /// How many wrong tries at the setup code an identity is allowed, ever.
    /// After that every attempt is refused until the bridge is given a new
    /// identity, and with it a new code. An eight-digit code tried a hundred
    /// times is found one time in a million.
    static var setupAttemptLimit = 100
    /// How long the controller whose turn it is may go without a step before
    /// another may take the turn. Long, because a person may be typing the
    /// code between the first step and the second.
    static var setupPatience: TimeInterval = 300
    private var setupTurn = HAPSetupTurn<ObjectIdentifier>()

    /// `identity`, when given, is who this bridge is: it comes from wherever
    /// the bridge's memory is kept (Homecast's server, for a home whose bridge
    /// must survive this Mac being replaced). Without one, what was saved at
    /// `storageURL` is used, or a new identity is made.
    init(name: String, model: String, category: Int, accessories: [HAPAccessory], storageURL: URL,
         port: UInt16 = 0, identity given: HAPIdentity? = nil, frontDoor: HAPFrontDoor? = nil,
         log: @escaping (String) -> Void = { _ in }) {
        self.name = name
        self.model = model
        self.category = category
        self.accessories = accessories
        self.storageURL = storageURL
        requestedPort = port
        self.frontDoor = frontDoor
        self.log = log

        if let given {
            identity = given
            identity.save(to: storageURL)
        } else if let saved = HAPIdentity.load(from: storageURL) {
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
        remember()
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
            if running, declarationChanged() {
                trace?("declaration changed: \(replacement.count) accessories, configuration number \(identity.configurationNumber)")
                advertise()
                queue.asyncAfter(deadline: .now() + HAPAccessoryServer.rereadPatience) { [weak self] in self?.dropThoseHoldingAnOldList() }
            }
        }
    }

    /// How long a controller is given to read a changed list of its own accord.
    static var rereadPatience: TimeInterval = 8

    /// A controller learns that the list changed from the announcement, and a
    /// bridge that is not in the house may have nobody there announcing for
    /// it. Left alone, a home hub then goes on using the old list for as long
    /// as its connection lasts: a new tile does not appear and a removed one
    /// reads No Response. Dropped, it is back within a second or two and
    /// reads the list first thing (measured 2026-12-09: no re-read in 100
    /// seconds with nothing announcing; reconnected and re-read in 1 second).
    ///
    /// Only the connections still holding an old list are dropped, so where
    /// the announcement was heard nothing is interrupted.
    private func dropThoseHoldingAnOldList() {
        guard running else { return }
        let current = identity.configurationNumber
        for connection in connections.values where connection.writeKey != nil && connection.listRead != current {
            trace?("a controller had not read the new list; dropped so that it reads it on its way back")
            connection.network.cancel()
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
    /// How many controllers the home has registered. One is the phone that
    /// added the bridge; a home hub registers the rest as it picks it up.
    var controllerCount: Int { queue.sync { identity.pairings.count } }
    /// How many controllers have a session open right now.
    var sessionCount: Int { queue.sync { connections.values.filter { $0.writeKey != nil }.count } }

    /// How long a session has to last to be counted as one that stays.
    ///
    /// A home hub cannot be told from the owner's phone by who it is: every
    /// device on the owner's Apple Account connects with the same identity,
    /// and the controllers a home adds afterwards are its other members, not
    /// its hub (measured 2026-12-09: four controllers, three of them people).
    /// What a hub does that a phone looking at a tile does not is stay.
    static var steadyAfter: TimeInterval = 60

    /// Sessions that have been open for `steadyAfter` or longer.
    var steadySessionCount: Int {
        let before = Date().addingTimeInterval(-Self.steadyAfter)
        return queue.sync { connections.values.filter { $0.writeKey != nil && ($0.sessionSince ?? .distantFuture) <= before }.count }
    }
    /// How many times the setup code has been tried and been wrong.
    var failedSetupAttempts: Int { queue.sync { identity.failedSetupAttempts ?? 0 } }
    /// Whether the code has been tried wrong so often that it is no longer accepted.
    var setupIsLocked: Bool { queue.sync { setupLocked } }
    /// Call on the queue.
    private var setupLocked: Bool { (identity.failedSetupAttempts ?? 0) >= HAPAccessoryServer.setupAttemptLimit }
    /// Everything the bridge remembers, to be kept safe.
    var remembered: HAPIdentity { queue.sync { identity } }
    /// What to announce for Apple Home to find this bridge: at the front door
    /// if it has one, otherwise on the port it listens on.
    var announcement: HAPAnnouncement {
        queue.sync {
            HAPAnnouncement(name: name, port: frontDoor?.publicPort ?? listener?.port?.rawValue ?? 0, txt: txtRecord())
        }
    }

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
            guard !running else { return }
            if frontDoor != nil {
                // Not in the house: nothing to listen on and nobody here to
                // announce to. Dial out, and wait to be reached.
                running = true
                declarationChanged()
                advertise()
                topUpSpares()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 60, repeating: 60)
                timer.setEventHandler { [weak self] in self?.retireOldSpares() }
                timer.resume()
                spareTimer = timer
                log("serving through the front door on port \(frontDoor?.publicPort ?? 0)")
                return
            }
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
            running = true
            declarationChanged()
            advertise()
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            running = false
            topUp?.cancel()
            topUp = nil
            spareTimer?.cancel()
            spareTimer = nil
            listener?.cancel()
            listener = nil
            for connection in connections.values {
                connection.network.cancel()
                // Forgotten below, so its own ending will find nobody to tell.
                onControllerLeft?(connection.number)
            }
            connections.removeAll()
            setupTurn = HAPSetupTurn()
        }
    }

    /// A new pass for the same front door. A pass runs out; the server hands
    /// over a fresh one every time the relay connects, and it is used for the
    /// connections dialled from then on. Those already waiting are untouched.
    func renew(pass: String) {
        queue.sync {
            guard frontDoor != nil else { return }
            frontDoor?.pass = pass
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

    /// What an accessory says about itself when it is announced. Call on the queue.
    private func txtRecord() -> [String: String] {
        let digest = SHA512.hash(data: Data((identity.setupID + identity.deviceID).utf8))
        return [
            "c#": String(identity.configurationNumber),
            "ff": "0",
            "id": identity.deviceID,
            "md": model,
            "pv": "1.1",
            "s#": "1",
            "sf": identity.pairings.isEmpty ? "1" : "0",   // 1 = waiting to be paired
            "ci": String(category),
            "sh": Data(digest.prefix(4)).base64EncodedString(),
        ]
    }

    /// Announce what is now true. In the house that is Bonjour, from here.
    /// Behind the front door there is nobody here to tell, so whoever holds
    /// the bridge is told instead and passes it to something in the house.
    private func advertise() {
        if let listener {
            var record = NWTXTRecord()
            for (key, value) in txtRecord() { record[key] = value }
            listener.service = NWListener.Service(name: name, type: "_hap._tcp", domain: nil, txtRecord: record)
        }
        let changed = onAnnouncementChange
        DispatchQueue.main.async { changed?() }
    }

    /// Keep what the bridge remembers, here and wherever else it is kept.
    private func remember() {
        identity.save(to: storageURL)
        let kept = identity
        let changed = onIdentityChange
        DispatchQueue.main.async { changed?(kept) }
    }

    private func pairingsChanged() {
        remember()
        advertise()
        let delegate = self.delegate
        DispatchQueue.main.async { delegate?.accessoryServerDidChangePairing(self) }
        sessionsChanged()
    }

    private func sessionsChanged() {
        let changed = onSessionsChange
        DispatchQueue.main.async { changed?() }
    }

    // MARK: The front door

    /// How many connections are kept waiting at the front door. A hub that
    /// connects takes one, and another is dialled at once.
    private static let spareTarget = 2
    /// A waiting connection is replaced before something between here and the
    /// front door forgets it exists.
    private static let spareLifetime: TimeInterval = 240

    /// How long a dial to the front door may take before it is given up on.
    static var dialPatience: TimeInterval = 10

    private func topUpSpares() {
        guard running, let door = frontDoor else { return }
        let waiting = connections.values.filter(\.spare).count + dialing
        guard waiting < HAPAccessoryServer.spareTarget else { return }
        for _ in waiting ..< HAPAccessoryServer.spareTarget { dialSpare(door) }
    }

    private func topUpSoon(after seconds: TimeInterval) {
        guard running, frontDoor != nil, topUp == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.topUp = nil
            self?.topUpSpares()
        }
        topUp = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func retireOldSpares() {
        let now = Date()
        for connection in connections.values where connection.spare
            && now.timeIntervalSince(connection.opened) > HAPAccessoryServer.spareLifetime {
            connection.network.cancel()
        }
        topUpSpares()
    }

    private func dialSpare(_ door: HAPFrontDoor) {
        guard let port = NWEndpoint.Port(rawValue: door.controlPort) else { return }
        dialing += 1
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        tcp.noDelay = true
        let network = NWConnection(host: NWEndpoint.Host(door.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        var settled = false
        func settle(_ joined: Bool, rest: Data = Data()) {
            guard !settled else { return }
            settled = true
            dialing -= 1
            guard joined, running else {
                network.cancel()
                // The front door being away is the one time not to hurry: it
                // comes back holding every hub that tried in the meantime.
                topUpSoon(after: 3)
                return
            }
            adopt(network, spare: true, first: rest)
        }
        network.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let hello = (try? JSONSerialization.data(withJSONObject: ["pass": door.pass, "kind": "spare"])) ?? Data()
                network.send(content: hello + Data("\n".utf8), completion: .contentProcessed { _ in })
                self.readLine(network, Data()) { line, rest in
                    let answer = line.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                    if answer?["ok"] as? Bool != true {
                        self.trace?("the front door turned a spare away: \(answer?["error"] as? String ?? "no answer")")
                    }
                    settle(answer?["ok"] as? Bool == true, rest: rest)
                }
            case .failed, .cancelled:
                settle(false)
            case .waiting:
                // Refused, or no route. Network.framework would sit here until
                // the network changes, which a front door coming back is not:
                // a bridge whose front door restarted never dialled again
                // (measured 2026-12-09). Give up on this one and try afresh.
                settle(false)
            default:
                break
            }
        }
        network.start(queue: queue)
        // And one that neither connects nor fails is not left counted as on its way.
        queue.asyncAfter(deadline: .now() + HAPAccessoryServer.dialPatience) { settle(false) }
    }

    /// Read up to the end of one line; whatever came after it is handed back too.
    private func readLine(_ network: NWConnection, _ soFar: Data, _ done: @escaping (Data?, Data) -> Void) {
        network.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, complete, error in
            var all = soFar
            if let data { all.append(data) }
            if let end = all.firstIndex(of: 0x0A) {
                done(Data(all[all.startIndex ..< end]), Data(all[(end + 1)...]))
            } else if complete || error != nil || all.count > 4096 {
                done(nil, Data())
            } else {
                self?.readLine(network, all, done)
            }
        }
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
        /// Waiting at the front door, with no hub joined to it yet.
        var spare = false
        /// When its session began, once it has one.
        var sessionSince: Date?
        /// The configuration number of the list it last read, if it has read one.
        var listRead: Int?
        let opened = Date()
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
        adopt(network, spare: false)
        network.start(queue: queue)
    }

    /// Take a connection on, whoever opened it: a controller that connected to
    /// the listener, or one this bridge dialled to the front door and left
    /// waiting there. From here on the two are the same.
    private func adopt(_ network: NWConnection, spare: Bool, first: Data = Data()) {
        let connection = Connection(network)
        connection.spare = spare
        connections[ObjectIdentifier(connection)] = connection
        trace?(spare ? "connection \(connection.number) waiting at the front door" : "connection \(connection.number) opened")
        network.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.trace?("connection \(connection.number) closed")
                let hadSession = connection.writeKey != nil
                guard self.connections[ObjectIdentifier(connection)] != nil else { return }
                self.connections[ObjectIdentifier(connection)] = nil
                self.setupTurn.release(ObjectIdentifier(connection))
                self.onControllerLeft?(connection.number)
                if hadSession { self.sessionsChanged() }
                // Whatever this was, the front door should have its spares.
                self.topUpSoon(after: 0.2)
            default: break
            }
        }
        if !first.isEmpty { take(first, from: connection) }
        receive(connection)
    }

    private func take(_ data: Data, from connection: Connection) {
        if connection.spare {
            // The first bytes on a spare are a hub that has just been joined
            // to it. It is a connection like any other now, and the front door
            // is one spare short.
            connection.spare = false
            trace?("connection \(connection.number) joined to a controller")
            topUpSpares()
        }
        guard absorb(data, from: connection) else {
            connection.network.cancel()
            return
        }
        while let request = nextRequest(connection) { handle(request, on: connection) }
        if !connection.plain.isEmpty || !connection.encrypted.isEmpty {
            trace?("connection \(connection.number) holding an unfinished request (\(connection.plain.count) plain, \(connection.encrypted.count) sealed bytes)")
        }
    }

    private func receive(_ connection: Connection) {
        connection.network.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.take(data, from: connection) }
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
            case ("GET", "/accessories"):
                connection.listRead = identity.configurationNumber
                reply(connection, status: 200, contentType: "application/hap+json", body: json(database()))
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
        let turn = ObjectIdentifier(connection)
        switch tlv.byte(HAPTLV.Kind.state) {
        case 1:
            guard identity.pairings.isEmpty else {
                // Already owned: further controllers are added by the owner, not by the setup code.
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.unavailable)
                return
            }
            guard !setupLocked else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.maxTries)
                return
            }
            // One controller at a time. Whoever else asks is told to come back.
            guard setupTurn.begin(turn, patience: HAPAccessoryServer.setupPatience, alive: { connections[$0] != nil }) else {
                replyPairingError(connection, state: 2, code: HAPTLV.ErrorCode.busy)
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
            // Only the controller whose turn it is, and only on what it began:
            // a turn that was taken from it (it went quiet) is not got back by
            // carrying on.
            guard let setup = connection.setup, setupTurn.belongs(to: turn), !setupLocked,
                  let publicKey = tlv[HAPTLV.Kind.publicKey], let proof = tlv[HAPTLV.Kind.proof]
            else {
                connection.setup = nil
                setupTurn.release(turn)
                replyPairingError(connection, state: 4, code: setupLocked ? HAPTLV.ErrorCode.maxTries : HAPTLV.ErrorCode.unknown)
                return
            }
            guard let result = setup.finish(clientPublicKey: publicKey, clientProof: proof) else {
                // A wrong code. It is counted, and kept: the count has to
                // outlast this app, or restarting it would be a way round it.
                // One try to a setup: a second guess starts again from step 1.
                connection.setup = nil
                setupTurn.release(turn)
                let failed = (identity.failedSetupAttempts ?? 0) + 1
                identity.failedSetupAttempts = failed
                remember()
                log("pair-setup: the controller's proof did not match the setup code (\(failed) wrong so far)")
                if setupLocked {
                    log("pair-setup: the setup code has been tried wrong \(failed) times and is no longer accepted")
                }
                replyPairingError(connection, state: 4, code: HAPTLV.ErrorCode.authentication)
                return
            }
            setupTurn.touch(turn)
            connection.setupKey = result.key
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 4)
                reply.append(HAPTLV.Kind.proof, result.proof)
            }

        case 5:
            // However this step ends, the attempt is over and the turn is free.
            defer {
                connection.setup = nil
                connection.setupKey = nil
                setupTurn.release(turn)
            }
            guard setupTurn.belongs(to: turn), let sessionKey = connection.setupKey, let sealed = tlv[HAPTLV.Kind.encryptedData] else {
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
            log("paired with a controller")
            pairingsChanged()
            replyPairing(connection) { reply in
                reply.append(HAPTLV.Kind.state, byte: 6)
                reply.append(HAPTLV.Kind.encryptedData, sealedAnswer)
            }

        default:
            connection.setup = nil
            setupTurn.release(turn)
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
            connection.sessionSince = Date()
            sessionsChanged()
            // Said again once it has lasted, since nothing else changes when it does.
            queue.asyncAfter(deadline: .now() + Self.steadyAfter + 0.5) { [weak self] in self?.sessionsChanged() }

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
                    characteristic.writtenBy = connection.number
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
