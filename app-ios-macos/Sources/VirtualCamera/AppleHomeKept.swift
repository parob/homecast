import Foundation

// What this Mac keeps on disk for the bridges it hosts.
//
// One folder to a bridge, named for the home as the server named it:
//
//   <root>/<HOMEKEY>/serving.json       where it is reached and what it holds
//   <root>/<HOMEKEY>/bridge.json        who it is (`HAPIdentity`)
//   <root>/<HOMEKEY>/bridge.items.json  which accessory number each thing has
//
// A folder is kept until the Mac is told, in so many words, to forget the
// bridge. Being told to stop hosting it is not that. A list of what to host
// that leaves a bridge out is how a Mac standing by is kept from being the
// same accessory as the Mac that is serving, and it is also what a server
// sends when it has, for a moment, lost track of which home is which. On
// 2026-12-10 that second case deleted a working bridge's folder: it was hosted
// again 47 minutes later from what the server held, holding nothing, and a
// home that reads an empty bridge drops every accessory it had on it and
// forgets their rooms. So a bridge that is left out is stopped and marked,
// and comes back exactly as it was.
//
// Nothing here knows HomeKit or the app, so it runs in the tests.

struct AppleHomeKept {
    struct Door: Codable, Equatable {
        var host: String
        var controlPort: Int
        var publicPort: Int
        var pass: String
    }

    struct Thing: Codable, Equatable {
        var id: String
        var name: String
        var kind: String
        var choices: [String]?
        var minimum: Double?
        var maximum: Double?
        var live: Bool?
    }

    /// What is needed to host a home's bridge again without being told.
    struct Serving: Codable, Equatable {
        var homeId: String
        var name: String
        var door: Door?
        var things: [Thing]
        /// The Mac was told to stop hosting it. Kept, and not hosted again
        /// until it is told to. Absent means it is being hosted.
        var stopped: Bool?
    }

    let root: URL

    /// Home ids are UUIDs and are spelled in more than one case.
    static func key(_ homeId: String) -> String { homeId.uppercased() }

    func folder(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    /// Where the bridge's identity is kept: what `VirtualBridge` is given as its store.
    func store(_ key: String) -> URL { folder(key).appendingPathComponent("bridge.json") }
    private func servingURL(_ key: String) -> URL { folder(key).appendingPathComponent("serving.json") }

    /// Every home there is a folder for.
    var keys: [String] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent).sorted()
    }

    func serving(_ key: String) -> Serving? {
        guard let data = try? Data(contentsOf: servingURL(key)) else { return nil }
        return try? JSONDecoder().decode(Serving.self, from: data)
    }

    func save(_ serving: Serving) {
        let url = servingURL(AppleHomeKept.key(serving.homeId))
        guard let data = try? JSONEncoder().encode(serving) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// What to host again at launch: whatever was being hosted when the app
    /// last ran. A bridge the Mac was told to stop hosting is not among them.
    func toResume() -> [Serving] {
        keys.compactMap(serving).filter { $0.stopped != true }
    }

    /// The Mac stopped hosting this bridge. Everything it held is kept.
    func markStopped(_ key: String) {
        guard var kept = serving(key), kept.stopped != true else { return }
        kept.stopped = true
        save(kept)
    }

    /// Forget a bridge: who it is, what it held, all of it. Only for a bridge
    /// that has been removed, or replaced by another.
    func forget(_ key: String) {
        try? FileManager.default.removeItem(at: folder(key))
    }

    /// Which bridge a folder holds, by its device id.
    func deviceID(_ key: String) -> String? {
        HAPIdentity.load(from: store(key))?.deviceID
    }

    /// Make the folder for `homeId` the one that holds the bridge `deviceID`.
    ///
    /// A home is named by more than one id (the one Apple gives it on this
    /// Mac, which has been seen to change when the app restarts, and
    /// Homecast's own), and the server may name it by any of them. The bridge
    /// is the same bridge whichever it is called by, and what this Mac holds
    /// for it — the things it had, the number each was given — has to follow
    /// it, or it starts again holding nothing under the new name.
    ///
    /// A folder already there for another bridge has been replaced and is
    /// forgotten. Returns whether the folder for `homeId` now holds `deviceID`.
    @discardableResult
    func bring(deviceID: String, to homeId: String) -> Bool {
        let key = AppleHomeKept.key(homeId)
        if self.deviceID(key) == deviceID { return true }
        let other = keys.first { $0 != key && self.deviceID($0) == deviceID }
        // Whatever is under this name belonged to a bridge that has been replaced.
        forget(key)
        guard let other else { return false }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: folder(other), to: folder(key))
        } catch {
            return false
        }
        if var kept = serving(key) {
            kept.homeId = homeId
            save(kept)
        }
        return true
    }
}

extension AppleHomeOwnRule {
    /// The accessory number in a serial number of one of a bridge's things.
    /// Every thing on a bridge carries `<the bridge's serial>-<its number>`;
    /// the bridge's own serial, or anyone else's, has none.
    static func number(inSerial serial: String, ofBridge bridge: String) -> Int? {
        let prefix = bridge.uppercased() + "-"
        let serial = serial.uppercased()
        guard !bridge.isEmpty, serial.hasPrefix(prefix) else { return nil }
        let rest = serial.dropFirst(prefix.count)
        guard !rest.isEmpty, rest.allSatisfy(\.isNumber), let number = Int(rest), number >= 2 else { return nil }
        return number
    }
}
