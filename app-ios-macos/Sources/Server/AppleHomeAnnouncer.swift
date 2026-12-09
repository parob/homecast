import dnssd
import Foundation
import HomeKit
import Network

/// Says, on the network this device is on, where a home's Apple Home bridge
/// is to be found.
///
/// A bridge hosted on a relay that is not in the house cannot announce itself
/// there. Apple Home only looks for accessories on the home's own network, so
/// something on that network has to say "the bridge called Homecast is at this
/// address", and the home's hub and the phone adding it then connect out to
/// it. This is that something: the Homecast app on an iPhone at home, on a
/// Mac or iPad at home, and (with its own copy of this) the Apple TV app.
///
/// The announcement is an ordinary Bonjour one made on another machine's
/// behalf: an address record for a made-up host name pointing at the public
/// address, and a `_hap._tcp` service on that host. Measured 2026-12-06: an
/// iPhone announcing this way was enough for Apple Home on the same phone to
/// find and add a bridge reachable only at a public address, and a hub that
/// hears an announcement connects within seconds.
///
/// Rules that are load-bearing:
/// - **The address is always numbers.** An announcement that gave a name with
///   no number left a phone unable to add anything until it was restarted.
/// - **It stops by itself.** A hub needs to hear it once; twenty seconds is
///   plenty. Left running, it would also be the phone's own route to the
///   bridge, which is the hub's job once the phone leaves the house.
/// - **It ends when the app is suspended**, because the system withdraws it.
///   While Apple's own Add Accessory sheet is open the app is still in front,
///   so it keeps going through the one moment it has to.
final class AppleHomeAnnouncer {
    static let shared = AppleHomeAnnouncer()

    private var connection: DNSServiceRef?
    private var service: DNSServiceRef?
    private var record: DNSRecordRef?
    private var stopper: DispatchWorkItem?
    private var saying: [String: Any]?

    var isAnnouncing: Bool { service != nil }

    /// Announce `name` as a HomeKit accessory at `host:port` for `seconds`,
    /// replacing whatever was being announced. `txt` is what the bridge says
    /// about itself (whether it is paired, its configuration number, its id).
    @discardableResult
    func announce(name: String, host: String, port: Int, txt: [String: String], seconds: TimeInterval) -> [String: Any] {
        stop()
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return ["announcing": false, "error": "The address must be numbers."] }
        guard let port = UInt16(exactly: port), port > 0, let id = txt["id"], !id.isEmpty else {
            return ["announcing": false, "error": "Nothing to announce."]
        }
        var error = DNSServiceCreateConnection(&connection)
        guard error == kDNSServiceErr_NoError, let connection else {
            return ["announcing": false, "error": AppleHomeAnnouncer.reason(error)]
        }
        DNSServiceSetDispatchQueue(connection, DispatchQueue.main)

        // A host name that belongs to this bridge alone, so two bridges (two
        // homes) announced from one phone never claim the same name.
        let hostName = "homecast-" + id.replacingOccurrences(of: ":", with: "").lowercased() + ".local"
        error = withUnsafeBytes(of: &address) { raw in
            DNSServiceRegisterRecord(connection, &record, DNSServiceFlags(kDNSServiceFlagsUnique), 0, hostName,
                                     UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN), 4, raw.baseAddress, 0,
                                     { _, _, _, _, _ in }, nil)
        }
        guard error == kDNSServiceErr_NoError else {
            stop()
            return ["announcing": false, "error": AppleHomeAnnouncer.reason(error)]
        }

        var shared: DNSServiceRef? = connection
        let data = AppleHomeAnnouncer.encode(txt)
        error = data.withUnsafeBytes { raw in
            DNSServiceRegister(&shared, DNSServiceFlags(kDNSServiceFlagsShareConnection), 0, name, "_hap._tcp", "local", hostName,
                               port.bigEndian, UInt16(data.count), raw.baseAddress, { _, _, _, _, _, _, _ in }, nil)
        }
        guard error == kDNSServiceErr_NoError else {
            stop()
            return ["announcing": false, "error": AppleHomeAnnouncer.reason(error)]
        }
        service = shared
        saying = ["name": name, "host": host, "port": Int(port)]

        let work = DispatchWorkItem { [weak self] in self?.stop() }
        stopper = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(5, min(seconds, 600)), execute: work)
        Log.info("announcing a bridge on this network", category: "apple-home")
        return ["announcing": true]
    }

    func stop() {
        stopper?.cancel()
        stopper = nil
        // Deallocating the shared connection withdraws everything made on it.
        if let connection { DNSServiceRefDeallocate(connection) }
        connection = nil
        service = nil
        record = nil
        saying = nil
    }

    func status() -> [String: Any] {
        var status: [String: Any] = ["supported": true, "announcing": isAnnouncing]
        if let saying { status["saying"] = saying }
        return status
    }

    /// A TXT record as it travels: each "key=value" preceded by its length.
    static func encode(_ txt: [String: String]) -> Data {
        var data = Data()
        for key in txt.keys.sorted() {
            let bytes = Array("\(key)=\(txt[key] ?? "")".utf8).prefix(255)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }

    private static func reason(_ error: DNSServiceErrorType) -> String {
        // -65570: the person has not allowed Homecast to use the local network.
        error == -65570 ? "Allow Homecast to find devices on your network, in Settings." : "Could not announce (\(error))."
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
/// Opens Apple's own Add Accessory sheet over Homecast, on an iPhone or iPad.
///
/// Apple does not let an app hand a setup code to its screens (that is
/// reserved; asked for, it is refused), so the sheet opens as it would from
/// the Home app and the person picks Homecast and types the code. What this
/// buys is that Homecast stays the app in front while they do, so its
/// announcement keeps running with no tricks.
enum AppleHomeAccessorySetup {
    static func open(homeIdentifier: UUID?, completion: @escaping ([String: Any]) -> Void) {
        let request = HMAccessorySetupRequest()
        request.homeUniqueIdentifier = homeIdentifier
        HMAccessorySetupManager().performAccessorySetup(using: request) { result, error in
            DispatchQueue.main.async {
                if let error {
                    // Closing the sheet is not a failure; it is the person changing their mind.
                    let cancelled = (error as NSError).code == HMError.Code.operationCancelled.rawValue
                    completion(["added": false, "cancelled": cancelled, "error": cancelled ? "" : error.localizedDescription])
                } else {
                    completion(["added": true, "accessories": result?.accessoryUniqueIdentifiers.map(\.uuidString) ?? []])
                }
            }
        }
    }
}

/// Whether this iPhone is somewhere a home can be added to Apple Home from,
/// worked out before anything is created.
///
/// Three things have to be true, and only the first two can be known:
///
/// - **The home has a home hub, and it is connected.** Apple says this
///   outright (`HMHome.homeHubState`), from anywhere.
/// - **The phone is on Wi-Fi**, not mobile data, or nothing in the house can
///   hear it.
/// - **That Wi-Fi is the home's**, the one its hub is on. Apple does not say
///   which network a hub is on, so this is evidence: Apple TVs and HomePods
///   announce themselves for AirPlay, and one seen here whose name is a
///   thing in this home is this home's own. One seen here that cannot be
///   matched may still be the hub; none seen may only mean the network keeps
///   devices from seeing each other. So this never refuses by itself.
enum AppleHomeReadiness {
    /// What the home can be matched by: the names of everything in it.
    static func check(home: HMHome?, seconds: TimeInterval = 2.5, completion: @escaping ([String: Any]) -> Void) {
        let hub: String
        switch home?.homeHubState {
        case .connected?: hub = "connected"
        case .disconnected?: hub = "disconnected"
        case .notAvailable?: hub = "none"
        default: hub = "unknown"
        }
        let names = Set((home?.accessories ?? []).map { $0.name.lowercased() })
        let queue = DispatchQueue(label: "cloud.homecast.apple-home-readiness")

        var onWifi: Bool?
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            onWifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
        }
        monitor.start(queue: queue)

        var seen: [String: String] = [:]          // name -> model
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_airplay._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint,
                      case let .bonjour(txt) = result.metadata,
                      let model = txt["model"], isHubKind(model) else { continue }
                seen[name] = model
            }
        }
        browser.start(queue: queue)

        queue.asyncAfter(deadline: .now() + seconds) {
            browser.cancel()
            monitor.cancel()
            let here = seen.keys.sorted()
            let matched = here.filter { names.contains($0.lowercased()) }
            let report: [String: Any] = [
                "supported": true,
                "hub": hub,
                "wifi": onWifi as Any? ?? NSNull(),
                "here": here.map { ["name": $0, "model": seen[$0] ?? ""] },
                "matched": matched,
            ]
            DispatchQueue.main.async { completion(report) }
        }
    }

    /// An Apple TV or a HomePod, by the model it says it is. These are the
    /// only things that can be a home hub.
    static func isHubKind(_ model: String) -> Bool {
        model.hasPrefix("AppleTV") || model.hasPrefix("AudioAccessory")
    }
}
#endif
