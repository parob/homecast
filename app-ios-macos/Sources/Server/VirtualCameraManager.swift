import Foundation

/// The virtual cameras this Mac hosts for Apple Home.
///
/// A virtual camera is a HomeKit camera accessory served by Homecast itself
/// (see `VirtualCamera.swift`), so that something Homecast draws shows up as a
/// camera tile in Apple's Home app. The cameras sit behind one bridge, which
/// is what the person adds to their home. The home's hub reaches accessories
/// only on its own network, which is why this lives on the Mac in the house
/// and is never switched on for a relay Homecast operates somewhere else.
///
/// There is one camera so far, showing a clock: the test card. The setting is
/// per Mac, kept in UserDefaults like the Mac's other local switches, and the
/// bridge's identity is kept in Application Support so the home goes on
/// recognising it across launches and across being switched off and on.
///
/// The setup code is a secret for whoever is at this Mac. It is handed to the
/// web app on request and never written to a log.
final class VirtualCameraManager {
    static let shared = VirtualCameraManager()

    private static let enabledKey = "com.homecast.virtualCamera.clock"
    private static let bridgeName = "Homecast Bridge"
    private static let cameraName = "Homecast Clock"

    private let lock = NSLock()
    private var bridge: VirtualBridge?

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: VirtualCameraManager.enabledKey)
    }

    /// At launch: bring back a camera that was on when the app last ran.
    func startIfEnabled() {
        guard isEnabled else { return }
        lock.lock()
        defer { lock.unlock() }
        start()
    }

    func setEnabled(_ enabled: Bool) -> [String: Any] {
        UserDefaults.standard.set(enabled, forKey: VirtualCameraManager.enabledKey)
        lock.lock()
        if enabled { start() } else { stop() }
        lock.unlock()
        return status()
    }

    /// Forget the home this bridge was added to, so it can be added again.
    /// The home is not told: remove the bridge in Apple Home as well.
    func forgetHome() -> [String: Any] {
        lock.lock()
        bridge?.removeFromHome()
        lock.unlock()
        return status()
    }

    func status() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var status: [String: Any] = [
            "supported": true,
            "enabled": isEnabled,
            "running": bridge != nil,
            "name": VirtualCameraManager.bridgeName,
        ]
        if let bridge {
            status["paired"] = bridge.isPaired
            status["setupCode"] = bridge.setupCode
            status["setupURI"] = bridge.setupURI
            status["cameras"] = [["id": "clock", "name": VirtualCameraManager.cameraName]]
        }
        return status
    }

    // MARK: Private — call with the lock held

    private func start() {
        guard bridge == nil else { return }
        let bridge = VirtualBridge(
            name: VirtualCameraManager.bridgeName,
            storageURL: VirtualCameraManager.storageURL,
            log: { message in Log.info(message, category: "virtual-camera") }
        )
        bridge.setItems([.camera(id: "clock", name: VirtualCameraManager.cameraName, source: ClockCameraSource())])
        bridge.onPairingChange = { [weak bridge] in
            guard let bridge else { return }
            Log.info(bridge.isPaired ? "added to a home" : "no longer in a home", category: "virtual-camera")
        }
        do {
            try bridge.start()
            self.bridge = bridge
            Log.info("started (\(bridge.isPaired ? "in a home" : "waiting to be added"))", category: "virtual-camera")
        } catch {
            Log.error("could not start: \(error.localizedDescription)", category: "virtual-camera")
        }
    }

    private func stop() {
        guard let bridge else { return }
        bridge.stop()
        self.bridge = nil
        Log.info("stopped", category: "virtual-camera")
    }

    private static var storageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("VirtualCameras", isDirectory: true).appendingPathComponent("bridge.json")
    }
}
