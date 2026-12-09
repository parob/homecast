import Foundation
import HomeKit

/// One home's Homecast bridge, as this Apple TV sees it.
struct BridgeInHome: Identifiable, Equatable {
    var id: UUID                 // the home's
    var home: String
    /// Nil where the home has no Homecast bridge.
    var serial: String?
    /// Whether the home can reach the bridge right now.
    var reachable: Bool
}

/// Finds Homecast's bridge among the accessories of each home this Apple TV
/// can see, and says whether the home can reach it.
///
/// The bridge is recognised the way the main app recognises Homecast's own
/// accessories: it says it is made by Homecast and is a Homecast Bridge. Its
/// serial number is who it is, and is all this app ever tells Homecast.
@MainActor
final class Bridges: NSObject, ObservableObject, HMHomeManagerDelegate, HMHomeDelegate, HMAccessoryDelegate {
    @Published private(set) var found: [BridgeInHome] = []
    @Published private(set) var allowed = true
    var onChange: (() -> Void)?

    private let manager = HMHomeManager()
    private static let information = "0000003E-0000-1000-8000-0026BB765291"
    private static let serialNumber = "00000030-0000-1000-8000-0026BB765291"
    private static let serialsKey = "bridgeSerials"

    override init() {
        super.init()
        manager.delegate = self
    }

    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) { Task { @MainActor in self.look() } }
    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in
            self.allowed = status.contains(.authorized)
            self.look()
        }
    }
    nonisolated func homeManager(_ manager: HMHomeManager, didAdd home: HMHome) { Task { @MainActor in self.look() } }
    nonisolated func homeManager(_ manager: HMHomeManager, didRemove home: HMHome) { Task { @MainActor in self.look() } }
    nonisolated func home(_ home: HMHome, didAdd accessory: HMAccessory) { Task { @MainActor in self.look() } }
    nonisolated func home(_ home: HMHome, didRemove accessory: HMAccessory) { Task { @MainActor in self.look() } }
    nonisolated func accessoryDidUpdateReachability(_ accessory: HMAccessory) { Task { @MainActor in self.look() } }

    func look() {
        var known = UserDefaults.standard.dictionary(forKey: Bridges.serialsKey) as? [String: String] ?? [:]
        var next: [BridgeInHome] = []
        for home in manager.homes {
            home.delegate = self
            let bridge = home.accessories.first { $0.manufacturer == "Homecast" && $0.model == "Homecast Bridge" }
            bridge?.delegate = self
            var serial = bridge.flatMap { known[$0.uniqueIdentifier.uuidString] }
            if let bridge {
                // A home reads an accessory's serial some time after listing it,
                // and cannot read it at all while the bridge is away, which is
                // exactly when it is wanted. So the last one read is kept.
                let read = bridge.services.first { $0.serviceType == Bridges.information }?
                    .characteristics.first { $0.characteristicType == Bridges.serialNumber }?.value as? String
                if let read, !read.isEmpty {
                    serial = read
                    known[bridge.uniqueIdentifier.uuidString] = read
                }
            }
            next.append(BridgeInHome(id: home.uniqueIdentifier, home: home.name, serial: serial, reachable: bridge?.isReachable ?? false))
        }
        UserDefaults.standard.set(known, forKey: Bridges.serialsKey)
        if next != found {
            found = next
            onChange?()
        }
    }
}
