import Foundation
import HomeKit

/// The Apple Home bridges this Mac hosts: one for each home whose Homecast
/// tiles and virtual accessories are shown in the Apple Home app.
///
/// What a bridge *is* lives in `Sources/VirtualCamera`. This is what the web
/// app talks to: it is told which bridges to host and what each should hold,
/// and it reports back who is paired, whether the home's hub is connected, and
/// what a person changed in the Home app.
///
/// Where a bridge is reached depends on where this Mac is:
///
/// - **In the house** (the person's own Mac). The bridge listens here and
///   announces itself, and Apple Home finds it by itself.
/// - **Somewhere else** (a relay Homecast runs). It is handed a front door: it
///   dials out to a public address and serves over the connections it opened,
///   and something inside the house (the Homecast app on an iPhone or an Apple
///   TV) announces that address for it.
///
/// Who a bridge is, is handed in by the server when it has it, so that a
/// different Mac can be the same bridge. A Mac with no server behind it
/// (Community) makes and keeps its own.
///
/// A bridge that was being hosted is hosted again at launch, before the web
/// app has loaded, with the accessories it had: Apple Home shows "No Response"
/// for as long as nothing serves it, and drops an accessory it is told is no
/// longer there.
///
/// Everything here runs on the main queue. A setup code is a secret for
/// whoever is adding the home; it is handed to the web app on request and
/// never written to a log.
final class AppleHomeManager {
    static let shared = AppleHomeManager()

    /// Sends an event to the web app. Set by `HomeKitBridge`.
    var push: ((_ type: String, _ payload: [String: Any]) -> Void)?

    private struct Door: Codable, Equatable {
        var host: String
        var controlPort: Int
        var publicPort: Int
        var pass: String
    }

    private struct Thing: Codable, Equatable {
        var id: String
        var name: String
        var kind: String
        var choices: [String]?
        var minimum: Double?
        var maximum: Double?
        var live: Bool?
    }

    /// What is needed to host a home's bridge again without being told.
    private struct Serving: Codable {
        var homeId: String
        var name: String
        var door: Door?
        var things: [Thing]
    }

    private final class Hosted {
        var serving: Serving
        let bridge: VirtualBridge
        let items: AppleHomeItems
        var reportPending = false
        /// What it remembered when the server was last told, to tell it again only on a change.
        var reportedState: Data?

        init(serving: Serving, bridge: VirtualBridge, items: AppleHomeItems) {
            self.serving = serving
            self.bridge = bridge
            self.items = items
        }
    }

    private var hosted: [String: Hosted] = [:]
    private static let serialsKey = "com.homecast.appleHome.ownSerials"

    // MARK: Homecast's own accessories

    /// The serial numbers of Homecast's own bridges in the homes this Mac
    /// reads, so their accessories can be left out of everything it reads.
    /// Kept across launches: the first listing happens before anyone has had
    /// a chance to say.
    private var serials: Set<String> = Set(UserDefaults.standard.stringArray(forKey: AppleHomeManager.serialsKey) ?? [])
    /// Accessories are listed from more than one queue, so what decides
    /// whether one is Homecast's own is kept behind a lock.
    private let ownLock = NSLock()
    private var knownSerials: [UUID: String] = [:]

    var ownSerials: Set<String> {
        ownLock.lock()
        defer { ownLock.unlock() }
        return serials
    }

    func setOwnSerials(_ given: [String]) {
        var all = Set(given.map { $0.uppercased() })
        for entry in hosted.values { all.insert(entry.bridge.serial) }
        ownLock.lock()
        let changed = all != serials
        serials = all
        ownLock.unlock()
        if changed { UserDefaults.standard.set(Array(all).sorted(), forKey: AppleHomeManager.serialsKey) }
    }

    /// Whether an accessory in a home is one of Homecast's own, come back from
    /// Apple. See `AppleHomeOwnRule` for why, and for how it is decided.
    func isOwn(_ accessory: HMAccessory) -> Bool {
        ownLock.lock()
        var serial = knownSerials[accessory.uniqueIdentifier]
        let serials = self.serials
        ownLock.unlock()
        if serial == nil {
            // The home reads an accessory's serial some time after listing it.
            // Once it has, it is remembered: it never changes.
            serial = accessory.services.first { $0.serviceType == HMServiceTypeAccessoryInformation }?
                .characteristics.first { $0.characteristicType == HMCharacteristicTypeSerialNumber }?.value as? String
            if let serial, !serial.isEmpty {
                ownLock.lock()
                knownSerials[accessory.uniqueIdentifier] = serial
                ownLock.unlock()
            }
        }
        return AppleHomeOwnRule.isOwn(manufacturer: accessory.manufacturer, model: accessory.model,
                                      serial: serial, serials: serials)
    }

    // MARK: Hosting

    /// At launch: host again whatever was being hosted when the app last ran.
    func resume() {
        let root = AppleHomeManager.root
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("serving.json")),
                  let serving = try? JSONDecoder().decode(Serving.self, from: data) else { continue }
            start(serving, remembered: nil)
        }
    }

    /// Host exactly these bridges, and none that is not listed. This is what
    /// stops a Mac that is standing by from being the same accessory as the
    /// Mac that is serving.
    func serveAll(_ bridges: [[String: Any]], ownSerials serials: [String]) -> [String: Any] {
        let wanted = Set(bridges.compactMap { ($0["homeId"] as? String)?.uppercased() })
        for key in hosted.keys where !wanted.contains(key) { stop(key, forget: true) }
        // Also folders left by a bridge that is not running: not ours to keep.
        let folders = (try? FileManager.default.contentsOfDirectory(at: AppleHomeManager.root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !wanted.contains(folder.lastPathComponent) {
            try? FileManager.default.removeItem(at: folder)
        }
        for bridge in bridges { _ = serve(bridge) }
        setOwnSerials(serials)
        return ["hosting": hosted.keys.sorted()]
    }

    /// Host one home's bridge, or carry on hosting it with what is now given.
    func serve(_ payload: [String: Any]) -> [String: Any] {
        guard let homeId = payload["homeId"] as? String, !homeId.isEmpty else { return ["error": "no home"] }
        let key = homeId.uppercased()
        let name = payload["name"] as? String ?? "Homecast"
        var door: Door?
        if let given = payload["frontDoor"] as? [String: Any],
           let host = given["host"] as? String, let control = given["controlPort"] as? Int,
           let port = given["publicPort"] as? Int, let pass = given["pass"] as? String {
            door = Door(host: host, controlPort: control, publicPort: port, pass: pass)
        }
        let given = (payload["state"] as? [String: Any]).flatMap(AppleHomeManager.remembered)
        // One bridge is hosted once. A home can be named by more than one id
        // (the one Apple gives it here, and Homecast's own), and the same
        // bridge started under a second name would be two accessories
        // claiming to be one. Whatever else is being that bridge stops first.
        if let wanted = given?.identity.deviceID {
            for (other, entry) in hosted where other != key && entry.bridge.remembered.identity.deviceID == wanted {
                Log.info("the same bridge was hosted under another name for its home; that one is stopped", category: "apple-home")
                stop(other, forget: true)
            }
        }

        if let existing = hosted[key] {
            let sameBridge = given == nil || given?.identity.deviceID == existing.bridge.remembered.identity.deviceID
            let sameDoor = existing.serving.door?.host == door?.host && existing.serving.door?.publicPort == door?.publicPort
                && existing.serving.door?.controlPort == door?.controlPort
            if sameBridge, sameDoor {
                // The same bridge at the same place. What this Mac remembers is
                // newer than what the server was last told, so it is kept.
                if let door, door.pass != existing.serving.door?.pass {
                    existing.bridge.renew(pass: door.pass)
                    existing.serving.door = door
                    save(existing.serving)
                }
                report(key)
                return status(of: key)
            }
            stop(key, forget: !sameBridge)
        }
        start(Serving(homeId: homeId, name: name, door: door, things: savedThings(key)), remembered: given)
        guard hosted[key] != nil else {
            // Said as a failure, so that nobody is shown a code for a bridge that is not there.
            return ["supported": true, "homeId": homeId, "running": false, "error": "The bridge could not be started on this Mac."]
        }
        return status(of: key)
    }

    func stop(homeId: String) -> [String: Any] {
        stop(homeId.uppercased(), forget: true)
        return ["stopped": true]
    }

    /// Forget the home this bridge was added to, so it can be added again.
    /// The home is not told: remove the bridge in Apple Home as well.
    func forgetHome(homeId: String) -> [String: Any] {
        hosted[homeId.uppercased()]?.bridge.removeFromHome()
        return status(of: homeId.uppercased())
    }

    // MARK: What a bridge holds

    func setThings(homeId: String, things raw: [[String: Any]]) -> [String: Any] {
        let key = homeId.uppercased()
        guard let entry = hosted[key] else { return ["error": "not hosted"] }
        let things = raw.compactMap { thing -> Thing? in
            guard let id = thing["id"] as? String, let kind = thing["kind"] as? String,
                  AppleHomeThing.Kind(rawValue: kind) != nil else { return nil }
            return Thing(id: id, name: thing["name"] as? String ?? id, kind: kind,
                         choices: thing["choices"] as? [String],
                         minimum: (thing["minimum"] as? NSNumber)?.doubleValue,
                         maximum: (thing["maximum"] as? NSNumber)?.doubleValue,
                         live: thing["live"] as? Bool)
        }
        if things != entry.serving.things {
            entry.serving.things = things
            save(entry.serving)
        }
        entry.items.set(things.compactMap(AppleHomeManager.thing))
        for thing in raw {
            if let id = thing["id"] as? String, let value = thing["value"], !(value is NSNull) {
                entry.items.setValue(value, of: id)
            }
        }
        return ["shown": entry.items.shown]
    }

    func setValue(homeId: String, id: String, value: Any) -> [String: Any] {
        hosted[homeId.uppercased()]?.items.setValue(value, of: id)
        return ["ok": true]
    }

    func setPicture(homeId: String, id: String, picture: String?, glance: String?) -> [String: Any] {
        guard let entry = hosted[homeId.uppercased()] else { return ["error": "not hosted"] }
        entry.items.setPicture(picture.flatMap { Data(base64Encoded: $0) }, glance: glance.flatMap { Data(base64Encoded: $0) }, of: id)
        return ["ok": true]
    }

    // MARK: What is said about a bridge

    func status(homeId: String?) -> [String: Any] {
        if let homeId { return status(of: homeId.uppercased()) }
        return ["supported": true, "bridges": hosted.keys.sorted().map { status(of: $0) }]
    }

    private func status(of key: String) -> [String: Any] {
        guard let entry = hosted[key] else { return ["supported": true, "homeId": key, "running": false] }
        let bridge = entry.bridge
        let said = bridge.announcement
        return [
            "supported": true,
            "homeId": entry.serving.homeId,
            "running": true,
            "hosted": entry.serving.door == nil ? "in_home" : "front_door",
            "paired": bridge.isPaired,
            "controllers": bridge.controllerCount,
            "sessions": bridge.sessionCount,
            "steady": bridge.steadySessionCount,
            "serial": bridge.serial,
            "announcement": ["name": said.name, "port": Int(said.port), "txt": said.txt],
            "shown": entry.items.shown,
        ]
    }

    /// Tell the web app how a bridge stands, with everything it remembers, so
    /// that can be kept on the server. Several changes close together (a hub
    /// arriving registers the home's other devices one after another) are told
    /// once.
    private func report(_ key: String) {
        guard let entry = hosted[key], !entry.reportPending else { return }
        entry.reportPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak entry] in
            guard let self, let entry, self.hosted[key] === entry else { return }
            entry.reportPending = false
            var payload = self.status(of: key)
            // What it remembers goes only when it has changed: it holds the
            // setup code and the signing key, and every copy sent is one more
            // place they have been.
            if let state = AppleHomeManager.encoded(entry.bridge.remembered),
               let sorted = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
               sorted != entry.reportedState {
                entry.reportedState = sorted
                payload["state"] = state
            }
            self.push?("appleHome.changed", payload)
        }
    }

    // MARK: Private

    private func start(_ serving: Serving, remembered given: VirtualBridge.Remembered?) {
        let key = serving.homeId.uppercased()
        let store = AppleHomeManager.root.appendingPathComponent(key, isDirectory: true).appendingPathComponent("bridge.json")
        var door: HAPFrontDoor?
        if let from = serving.door, let control = UInt16(exactly: from.controlPort), let port = UInt16(exactly: from.publicPort) {
            door = HAPFrontDoor(host: from.host, controlPort: control, publicPort: port, pass: from.pass)
        }
        // What this Mac already holds for the same bridge is newer than what
        // the server was last told (a report can be lost); a different bridge,
        // or none here, and the server's is used.
        var remembered = given
        if let given, let local = HAPIdentity.load(from: store), local.deviceID == given.identity.deviceID {
            remembered = nil
        }
        let bridge = VirtualBridge(name: serving.name, storageURL: store, remembered: remembered, frontDoor: door,
                                   log: { message in Log.info(message, category: "apple-home") })
        let items = AppleHomeItems(bridge: bridge)
        items.makeStreamer = { source, id in
            LiveStillStreamer(source: source, door: { [weak bridge] in bridge?.frontDoor },
                              log: { message in Log.info("\(id): \(message)", category: "apple-home") })
        }
        let entry = Hosted(serving: serving, bridge: bridge, items: items)
        // The accessories it had, before it starts: a bridge that starts with
        // fewer tells the home the rest are gone, and the home drops them.
        items.set(serving.things.compactMap(AppleHomeManager.thing))
        items.onWrite = { [weak self] id, value in
            self?.push?("appleHome.write", ["homeId": serving.homeId, "id": id, "value": value])
        }
        bridge.onRememberedChange = { [weak self] _ in self?.report(key) }
        bridge.onActivityChange = { [weak self] in self?.report(key) }
        bridge.onAnnouncementChange = { [weak self] in self?.report(key) }
        do {
            try bridge.start()
            hosted[key] = entry
            save(serving)
            setOwnSerials(Array(ownSerials))
            Log.info("hosting a bridge (\(bridge.isPaired ? "in a home" : "waiting to be added"), \(door == nil ? "in the house" : "behind the front door"))",
                     category: "apple-home")
            report(key)
        } catch {
            Log.error("could not host a bridge: \(error.localizedDescription)", category: "apple-home")
        }
    }

    private func stop(_ key: String, forget: Bool) {
        if let entry = hosted.removeValue(forKey: key) {
            entry.bridge.stop()
            Log.info("stopped hosting a bridge", category: "apple-home")
        }
        if forget {
            // Who the bridge is, is a secret. A Mac that is not the bridge keeps no copy.
            try? FileManager.default.removeItem(at: AppleHomeManager.root.appendingPathComponent(key, isDirectory: true))
        }
    }

    private func save(_ serving: Serving) {
        let url = AppleHomeManager.root.appendingPathComponent(serving.homeId.uppercased(), isDirectory: true)
            .appendingPathComponent("serving.json")
        guard let data = try? JSONEncoder().encode(serving) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func savedThings(_ key: String) -> [Thing] {
        let url = AppleHomeManager.root.appendingPathComponent(key, isDirectory: true).appendingPathComponent("serving.json")
        guard let data = try? Data(contentsOf: url), let serving = try? JSONDecoder().decode(Serving.self, from: data) else { return [] }
        return serving.things
    }

    private static func thing(_ thing: Thing) -> AppleHomeThing? {
        guard let kind = AppleHomeThing.Kind(rawValue: thing.kind) else { return nil }
        return AppleHomeThing(id: thing.id, name: thing.name, kind: kind, choices: thing.choices ?? [],
                              minimum: thing.minimum ?? 0, maximum: thing.maximum ?? 100, live: thing.live ?? true)
    }

    /// What the server holds, in the shape `VirtualBridge` reads.
    private static func remembered(_ state: [String: Any]) -> VirtualBridge.Remembered? {
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return nil }
        return try? JSONDecoder().decode(VirtualBridge.Remembered.self, from: data)
    }

    private static func encoded(_ remembered: VirtualBridge.Remembered) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(remembered) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("AppleHome", isDirectory: true)
    }
}

// MARK: - A home's accessories, without Homecast's own

extension HMHome {
    /// Every accessory in the home but the ones Homecast put there itself.
    /// Anything that reads a home for Homecast reads this, never `accessories`:
    /// a tile is not a camera to be captured and a virtual switch is not a
    /// second switch.
    var listedAccessories: [HMAccessory] { accessories.filter { !AppleHomeManager.shared.isOwn($0) } }
}

extension HMRoom {
    var listedAccessories: [HMAccessory] { accessories.filter { !AppleHomeManager.shared.isOwn($0) } }
}
