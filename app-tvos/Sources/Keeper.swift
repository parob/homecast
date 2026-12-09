import Foundation

/// Keeps each home's tiles connected: when a home cannot reach its Homecast
/// bridge, says where the bridge is, on this network, for the home's hub to
/// hear. A hub that hears it reconnects within seconds.
@MainActor
final class Keeper: ObservableObject {
    static let shared = Keeper()

    let bridges = Bridges()
    /// The home being helped right now, if any.
    @Published private(set) var announcingFor: UUID?
    private var pushToken: String?
    private var last: [String: Date] = [:]
    private var timer: Timer?

    /// How long one announcement runs, and how long to leave it before
    /// saying it again for a bridge that is still away.
    static let seconds: TimeInterval = 20
    static let rest: TimeInterval = 90

    private init() {
        bridges.onChange = { [weak self] in self?.tend() }
    }

    func start() {
        bridges.look()
        tend()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tend() }
        }
    }

    func registered(token: String) {
        pushToken = token
        tend()
    }

    /// Look at every home and help the ones that need it.
    func tend() {
        for bridge in bridges.found {
            guard let serial = bridge.serial else { continue }
            Task {
                // Asked each time: the record changes when tiles are added, and
                // a bridge is given a new place if its front door ever moves.
                if let fresh = await HomecastServer.announcement(serial: serial) { Remembered.keep(fresh, for: serial) }
                if let pushToken { await HomecastServer.register(serial: serial, token: pushToken) }
                guard !bridge.reachable, let say = Remembered.announcement(for: serial) else { return }
                if let before = last[serial], Date().timeIntervalSince(before) < Keeper.rest { return }
                announce(say, for: bridge.id, serial: serial)
            }
        }
    }

    /// Said because Homecast asked, in a push: its hub has lost the bridge.
    @discardableResult
    func announce(pushed value: Any?) -> Bool {
        guard let say = Announcement(value) else { return false }
        return announce(say, for: nil, serial: say.txt["id"] ?? "")
    }

    @discardableResult
    private func announce(_ say: Announcement, for home: UUID?, serial: String) -> Bool {
        let result = AppleHomeAnnouncer.shared.announce(name: say.name, host: say.host, port: say.port, txt: say.txt, seconds: Keeper.seconds)
        guard result["announcing"] as? Bool == true else { return false }
        last[serial] = Date()
        announcingFor = home
        DispatchQueue.main.asyncAfter(deadline: .now() + Keeper.seconds) { [weak self] in
            if self?.announcingFor == home { self?.announcingFor = nil }
        }
        return true
    }
}
