import Foundation
import WebKit

/// Persisted broker configuration (stored in UserDefaults per home).
struct MQTTBrokerConfig: Codable {
    let id: String
    var name: String
    var host: String
    var port: UInt16
    var username: String?
    var password: String?
    var useTLS: Bool
    var topicPrefix: String
    var haDiscovery: Bool
    var haDiscoveryPrefix: String
    var enabled: Bool

    /// Runtime-only status (not persisted)
    var status: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, password, useTLS, topicPrefix, haDiscovery, haDiscoveryPrefix, enabled
    }
}

/// Bridges between MQTT clients and the WKWebView JavaScript context.
/// Supports multiple brokers per home. Publishes HomeKit state changes to MQTT
/// topics and routes incoming MQTT commands to HomeKit via the existing JS bridge.
/// HomeKit ↔ MQTT bridge.
///
/// **Threading: every stored property below is owned by the main thread.**
/// The bridge is driven from three places that are all main-resident — the
/// WKScriptMessageHandler callbacks, the `evaluateJavaScript` completions that
/// build the slug map, and the timers — so the maps can be plain dictionaries
/// with no lock. The one exception is `MQTTClient`, which invokes its
/// callbacks on its own socket queue; those hop to main at the boundary (see
/// where `onMessage`/`onStateChange` are assigned). Anything added here that
/// touches this state from another thread must do the same: `processSlugMap`
/// rebuilds the maps with `removeAll()`, and a concurrent read during that is
/// undefined behavior in a process users expect to run for months.
class MQTTBridge: NSObject, WKScriptMessageHandler {

    weak var webView: WKWebView?

    /// Active MQTT clients keyed by broker ID
    private var clients: [String: MQTTClient] = [:]

    /// Broker configs keyed by home ID → [BrokerConfig]
    private var brokerConfigs: [String: [MQTTBrokerConfig]] = [:]

    /// Map broker ID → home ID for routing
    private var brokerHomeMap: [String: String] = [:]

    // MARK: - Slug Maps

    private var homeSlugMap: [String: String] = [:]         // slug → homeId
    private var homeSlugs: [String: String] = [:]           // homeId → slug
    private var roomSlugs: [String: (slug: String, homeSlug: String)] = [:]
    private var accessoryMap: [String: String] = [:]        // "homeSlug/roomSlug/accSlug" → accessoryId
    private var reverseAccessoryMap: [String: String] = [:] // accessoryId → "homeSlug/roomSlug/accSlug"
    /// accessoryId → homeId
    private var accessoryHomeMap: [String: String] = [:]

    /// Deduplication
    private var recentPublishes: [String: Date] = [:]
    private let deduplicationWindow: TimeInterval = 0.5

    private var isReady = false
    let discovery = MQTTDiscovery()

    private static let userDefaultsKey = "mqtt_brokers"

    // MARK: - Lifecycle

    override init() {
        super.init()
    }

    func attach(webView: WKWebView) {
        self.webView = webView
        NSLog("[MQTTBridge] Attached to WebView")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.buildSlugMap()
        }
    }

    // MARK: - Broker Management

    /// Load saved brokers from UserDefaults and connect all enabled ones.
    func loadAndConnectSavedBrokers() {
        guard let data = UserDefaults.standard.data(forKey: MQTTBridge.userDefaultsKey),
              let configs = try? JSONDecoder().decode([String: [MQTTBrokerConfig]].self, from: data) else {
            NSLog("[MQTTBridge] No saved MQTT brokers found")
            return
        }
        brokerConfigs = configs

        var brokerCount = 0
        for (homeId, brokers) in configs {
            for broker in brokers where broker.enabled {
                connectBroker(broker, forHome: homeId)
                brokerCount += 1
            }
        }
        NSLog("[MQTTBridge] Loaded %d brokers from UserDefaults", brokerCount)
    }

    /// Save current broker configs to UserDefaults.
    private func saveBrokers() {
        if let data = try? JSONEncoder().encode(brokerConfigs) {
            UserDefaults.standard.set(data, forKey: MQTTBridge.userDefaultsKey)
        }
    }

    /// Add a new broker for a home, save, and connect.
    func addBroker(_ config: MQTTBrokerConfig, forHome homeId: String) -> MQTTBrokerConfig {
        var brokers = brokerConfigs[homeId] ?? []
        brokers.append(config)
        brokerConfigs[homeId] = brokers
        saveBrokers()

        if config.enabled {
            connectBroker(config, forHome: homeId)
        }

        NSLog("[MQTTBridge] Added broker '%@' for home %@", config.name, homeId)
        return config
    }

    /// Remove a broker by ID from a home.
    func removeBroker(id: String, forHome homeId: String) {
        // Disconnect
        clients[id]?.disconnect()
        clients.removeValue(forKey: id)
        brokerHomeMap.removeValue(forKey: id)

        // Remove from config
        brokerConfigs[homeId]?.removeAll { $0.id == id }
        if brokerConfigs[homeId]?.isEmpty == true {
            brokerConfigs.removeValue(forKey: homeId)
        }
        saveBrokers()
        NSLog("[MQTTBridge] Removed broker %@ from home %@", id, homeId)
    }

    /// Update an existing broker's config.
    func updateBroker(id: String, forHome homeId: String, updates: [String: Any]) {
        guard var brokers = brokerConfigs[homeId],
              let index = brokers.firstIndex(where: { $0.id == id }) else { return }

        var config = brokers[index]
        if let name = updates["name"] as? String { config.name = name }
        if let host = updates["host"] as? String { config.host = host }
        if let port = updates["port"] as? Int { config.port = UInt16(port) }
        if let username = updates["username"] as? String { config.username = username.isEmpty ? nil : username }
        if let password = updates["password"] as? String { config.password = password.isEmpty ? nil : password }
        if let useTLS = updates["useTLS"] as? Bool { config.useTLS = useTLS }
        if let topicPrefix = updates["topicPrefix"] as? String { config.topicPrefix = topicPrefix }
        if let haDiscovery = updates["haDiscovery"] as? Bool { config.haDiscovery = haDiscovery }
        if let haDiscoveryPrefix = updates["haDiscoveryPrefix"] as? String { config.haDiscoveryPrefix = haDiscoveryPrefix }
        if let enabled = updates["enabled"] as? Bool { config.enabled = enabled }

        brokers[index] = config
        brokerConfigs[homeId] = brokers
        saveBrokers()

        // Reconnect with new config
        clients[id]?.disconnect()
        clients.removeValue(forKey: id)
        if config.enabled {
            connectBroker(config, forHome: homeId)
        }
    }

    /// Get all broker configs with live status.
    func getBrokers() -> [String: [[String: Any]]] {
        var result: [String: [[String: Any]]] = [:]
        for (homeId, brokers) in brokerConfigs {
            result[homeId] = brokers.map { broker in
                var dict: [String: Any] = [
                    "id": broker.id,
                    "name": broker.name,
                    "host": broker.host,
                    "port": broker.port,
                    "useTLS": broker.useTLS,
                    "topicPrefix": broker.topicPrefix,
                    "haDiscovery": broker.haDiscovery,
                    "haDiscoveryPrefix": broker.haDiscoveryPrefix,
                    "enabled": broker.enabled,
                    "status": clients[broker.id]?.statusDescription ?? "disconnected",
                ]
                if let username = broker.username { dict["username"] = username }
                // Don't expose password
                dict["hasPassword"] = broker.password != nil
                return dict
            }
        }
        return result
    }

    /// Test a broker connection (connect, wait for CONNACK, disconnect).
    func testConnection(host: String, port: UInt16, username: String?, password: String?, useTLS: Bool, completion: @escaping (Bool, String?) -> Void) {
        let client = MQTTClient()
        let config = MQTTClient.BrokerConfig(
            host: host,
            port: port,
            username: username,
            password: password,
            useTLS: useTLS,
            clientId: "homecast-test-\(UUID().uuidString.prefix(4))",
            topicPrefix: "homecast"
        )

        var completed = false
        client.onStateChange = { state in
            guard !completed else { return }
            switch state {
            case .connected:
                completed = true
                client.disconnect()
                completion(true, nil)
            case .error(let msg):
                completed = true
                client.disconnect()
                completion(false, msg)
            default:
                break
            }
        }

        client.connect(config: config)

        // Timeout after 10s
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            guard !completed else { return }
            completed = true
            client.disconnect()
            completion(false, "Connection timed out")
        }
    }

    // MARK: - Client Connection

    private func connectBroker(_ config: MQTTBrokerConfig, forHome homeId: String) {
        let client = MQTTClient()
        let homeSlug = homeSlugs[homeId] ?? homeId

        let clientConfig = MQTTClient.BrokerConfig(
            host: config.host,
            port: config.port,
            username: config.username,
            password: config.password,
            useTLS: config.useTLS,
            clientId: "homecast-\(ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: ""))-\(String(config.id.prefix(4)))",
            topicPrefix: config.topicPrefix
        )

        // LWT
        client.willTopic = "\(config.topicPrefix)/\(homeSlug)/status"
        client.willMessage = Data("offline".utf8)
        client.willRetain = true

        // Both callbacks arrive on MQTTClient's socket queue, and both read the
        // slug/broker maps that `processSlugMap` rebuilds (removeAll, then
        // repopulate) on main. Reading a Swift Dictionary mid-`removeAll` from
        // another thread is undefined behavior — a crash, or a command routed
        // to whatever the half-built map happened to contain. Hop to main so
        // every access to this object's state happens on one thread.
        client.onMessage = { [weak self] topic, payload in
            DispatchQueue.main.async {
                self?.handleIncomingMessage(topic: topic, payload: payload, brokerId: config.id)
            }
        }

        client.onStateChange = { [weak self] state in
            if case .connected = state {
                DispatchQueue.main.async {
                    self?.onBrokerConnected(brokerId: config.id)
                }
            }
        }

        clients[config.id] = client
        brokerHomeMap[config.id] = homeId
        client.connect(config: clientConfig)
    }

    // MARK: - Broker Connected

    /// Subscribe a broker to this home's command topics.
    ///
    /// Called both when a broker connects and when the slug map is (re)built,
    /// because the first of those can happen before the second: brokers
    /// connect at launch while the slug map needs the WebView, which is
    /// seconds behind. The old code subscribed only `if let homeSlug` and had
    /// no retry, so on every normal launch the guard failed silently and the
    /// relay accepted no MQTT commands at all until something else happened to
    /// reconnect the broker. Re-subscribing is safe: an MQTT SUBSCRIBE to a
    /// filter already held simply replaces it.
    private func subscribeCommandTopics(client: MQTTClient, homeId: String, config: MQTTBrokerConfig) {
        guard let homeSlug = homeSlugs[homeId] else {
            NSLog("[MQTTBridge] Broker '%@' connected before the slug map; will subscribe when it builds", config.name)
            return
        }
        let prefix = config.topicPrefix
        client.subscribe(topic: "\(prefix)/\(homeSlug)/+/+/set")
        client.subscribe(topic: "\(prefix)/\(homeSlug)/+/set")
        client.subscribe(topic: "\(prefix)/\(homeSlug)/scene/+/execute")
        NSLog("[MQTTBridge] Broker '%@' subscribed to commands for %@", config.name, homeSlug)
    }

    private func onBrokerConnected(brokerId: String) {
        guard let client = clients[brokerId],
              let homeId = brokerHomeMap[brokerId],
              let config = brokerConfigs[homeId]?.first(where: { $0.id == brokerId }) else { return }

        subscribeCommandTopics(client: client, homeId: homeId, config: config)

        if isReady {
            publishFullStateForHome(homeId: homeId, client: client, config: config)
            if config.haDiscovery {
                publishHADiscoveryForHome(homeId: homeId, client: client, config: config)
            }
        }
    }

    // MARK: - Slug Map Building

    /// Prelude injected before every HomeKit query this bridge makes.
    ///
    /// `__homecast_relay_action` is the web app's own action executor — the one
    /// the WebSocket, REST and MCP paths all go through. It returns the same
    /// accessories those surfaces see, which includes the engine-owned helper
    /// accessories that `window.homekit` (the raw native bridge, a layer below)
    /// knows nothing about. It falls back to `window.homekit` so an older
    /// bundle still publishes HomeKit's own accessories.
    ///
    /// The two differ in shape — the executor wraps its list in a named key,
    /// the native bridge returns the bare array — so unwrapping happens here,
    /// once, rather than at each call site.
    private static let jsListHelper = """
    window.__hcMqttList = window.__hcMqttList || async function(action, payload, key) {
        var r = (typeof window.__homecast_relay_action === 'function')
            ? await window.__homecast_relay_action(action, payload)
            : await window.homekit.call(action, payload);
        if (Array.isArray(r)) return r;
        if (r && Array.isArray(r[key])) return r[key];
        return [];
    };
    """

    func buildSlugMap() {
        guard let webView = webView else { return }

        let js = """
        (async function() {
            try {
                \(Self.jsListHelper)
                const homes = await window.__hcMqttList('homes.list', {}, 'homes');
                const result = [];
                for (const home of homes) {
                    const rooms = await window.__hcMqttList('rooms.list', { homeId: home.id }, 'rooms');
                    const accessories = await window.__hcMqttList(
                        'accessories.list', { homeId: home.id, includeValues: true }, 'accessories');
                    result.push({
                        id: home.id, name: home.name,
                        rooms: rooms.map(r => ({ id: r.id, name: r.name })),
                        accessories: accessories
                    });
                }
                return JSON.stringify(result);
            } catch (e) {
                return JSON.stringify({ error: e.message || String(e) });
            }
        })();
        """

        DispatchQueue.main.async {
            webView.evaluateJavaScript(js) { [weak self] result, error in
                guard let self = self else { return }
                if let error = error {
                    NSLog("[MQTTBridge] Failed to query HomeKit: %@", error.localizedDescription)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { self.buildSlugMap() }
                    return
                }
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let homes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    NSLog("[MQTTBridge] Failed to parse HomeKit response")
                    return
                }
                self.processSlugMap(homes: homes)
            }
        }
    }

    private func processSlugMap(homes: [[String: Any]]) {
        homeSlugMap.removeAll()
        homeSlugs.removeAll()
        roomSlugs.removeAll()
        accessoryMap.removeAll()
        reverseAccessoryMap.removeAll()
        accessoryHomeMap.removeAll()

        for home in homes {
            guard let homeId = home["id"] as? String,
                  let homeName = home["name"] as? String else { continue }

            let homeSlug = makeSlug(name: homeName, id: homeId)
            homeSlugMap[homeSlug] = homeId
            homeSlugs[homeId] = homeSlug

            if let rooms = home["rooms"] as? [[String: Any]] {
                for room in rooms {
                    guard let roomId = room["id"] as? String,
                          let roomName = room["name"] as? String else { continue }
                    let roomSlug = makeSlug(name: roomName, id: roomId)
                    roomSlugs[roomId] = (slug: roomSlug, homeSlug: homeSlug)
                }
            }

            if let accessories = home["accessories"] as? [[String: Any]] {
                for accessory in accessories {
                    guard let accId = accessory["id"] as? String,
                          let accName = accessory["name"] as? String else { continue }

                    // An accessory with no room — a helper accessory, or one in
                    // HomeKit's default room, which `home.rooms` does not list —
                    // belongs to the home itself, so it publishes directly under
                    // the home topic. Previously it was dropped from the map
                    // entirely and never reached MQTT at all.
                    let roomSlug = (accessory["roomId"] as? String).flatMap { roomSlugs[$0]?.slug }

                    let accSlug = makeSlug(name: accName, id: accId)
                    let path = roomSlug.map { "\(homeSlug)/\($0)/\(accSlug)" } ?? "\(homeSlug)/\(accSlug)"
                    accessoryMap[path] = accId
                    reverseAccessoryMap[accId] = path
                    accessoryHomeMap[accId] = homeId
                }
            }
        }

        isReady = true
        NSLog("[MQTTBridge] Slug map built: %d homes, %d accessories", homeSlugMap.count, accessoryMap.count)

        // Publish state for all connected brokers
        for (brokerId, client) in clients {
            guard case .connected = client.state,
                  let homeId = brokerHomeMap[brokerId],
                  let config = brokerConfigs[homeId]?.first(where: { $0.id == brokerId }) else { continue }
            // Any broker that connected before this map existed could not
            // subscribe then — the slugs it needed did not exist yet.
            subscribeCommandTopics(client: client, homeId: homeId, config: config)
            publishFullStateForHome(homeId: homeId, client: client, config: config)
            if config.haDiscovery {
                publishHADiscoveryForHome(homeId: homeId, client: client, config: config)
            }
        }
    }

    // MARK: - Slug Generation

    func makeSlug(name: String, id: String) -> String {
        let base = name
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .joined()
        let hex = id.replacingOccurrences(of: "-", with: "")
        let suffix = String(hex.prefix(4)).lowercased()
        return "\(base)-\(suffix)"
    }

    // MARK: - Outbound: HomeKit → MQTT (fan out to all brokers for the home)

    func handleBroadcast(type: String, payload: [String: Any]) {
        guard isReady else { return }

        switch type {
        case "characteristic_update":
            guard let accessoryId = payload["accessoryId"] as? String,
                  let charType = payload["characteristicType"] as? String else { return }

            let dedupKey = "\(accessoryId):\(charType)"
            if let recent = recentPublishes[dedupKey], Date().timeIntervalSince(recent) < deduplicationWindow {
                return
            }

            guard let path = reverseAccessoryMap[accessoryId],
                  let homeId = accessoryHomeMap[accessoryId],
                  let simpleName = CharacteristicMapper.simpleNameForType(charType) else { return }

            let state: [String: Any] = [
                simpleName: CharacteristicMapper.publishValue(payload["value"] ?? NSNull(), forProperty: simpleName),
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: state),
                  let json = String(data: data, encoding: .utf8) else { return }

            forEachClient(forHome: homeId) { client, config in
                client.publish(topic: "\(config.topicPrefix)/\(path)", string: json, retain: true)
            }

        case "reachability_update":
            guard let accessoryId = payload["accessoryId"] as? String,
                  let isReachable = payload["isReachable"] as? Bool,
                  let path = reverseAccessoryMap[accessoryId],
                  let homeId = accessoryHomeMap[accessoryId] else { return }

            forEachClient(forHome: homeId) { client, config in
                client.publish(topic: "\(config.topicPrefix)/\(path)/availability",
                               string: isReachable ? "online" : "offline", retain: true)
            }

        case "homes_updated":
            buildSlugMap()

        default:
            break
        }
    }

    /// Execute a closure for each connected client serving a specific home.
    private func forEachClient(forHome homeId: String, _ action: (MQTTClient, MQTTBrokerConfig) -> Void) {
        guard let brokers = brokerConfigs[homeId] else { return }
        for broker in brokers where broker.enabled {
            guard let client = clients[broker.id], case .connected = client.state else { continue }
            action(client, broker)
        }
    }

    // MARK: - Publish Full State (per home, per client)

    private func publishFullStateForHome(homeId: String, client: MQTTClient, config: MQTTBrokerConfig) {
        guard let webView = webView, let homeSlug = homeSlugs[homeId] else { return }

        client.publish(topic: "\(config.topicPrefix)/\(homeSlug)/status", string: "online", retain: true)

        let js = """
        (async function() {
            try {
                \(Self.jsListHelper)
                const accessories = await window.__hcMqttList(
                    'accessories.list', { homeId: '\(homeId)', includeValues: true }, 'accessories');
                return JSON.stringify(accessories);
            } catch (e) {
                return JSON.stringify({ error: e.message || String(e) });
            }
        })();
        """

        DispatchQueue.main.async {
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self,
                      let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let accessories = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

                for accessory in accessories {
                    self.publishAccessoryState(accessory, client: client, config: config)
                }
                NSLog("[MQTTBridge] Published state for %d accessories to '%@'", accessories.count, config.name)
            }
        }
    }

    private func publishAccessoryState(_ accessory: [String: Any], client: MQTTClient, config: MQTTBrokerConfig) {
        guard let accId = accessory["id"] as? String,
              let path = reverseAccessoryMap[accId] else { return }

        var state: [String: Any] = [:]
        let isReachable = accessory["isReachable"] as? Bool ?? false

        if let services = accessory["services"] as? [[String: Any]] {
            for service in services {
                if let chars = service["characteristics"] as? [[String: Any]] {
                    for char in chars {
                        guard let charType = char["characteristicType"] as? String,
                              let simpleName = CharacteristicMapper.simpleNameForType(charType) else { continue }
                        state[simpleName] = CharacteristicMapper.publishValue(char["value"] ?? NSNull(), forProperty: simpleName)
                    }
                }
            }
        }

        if !state.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: state),
           let json = String(data: data, encoding: .utf8) {
            client.publish(topic: "\(config.topicPrefix)/\(path)", string: json, retain: true)
            if let info = Self.deviceInfo(accessory),
               let infoData = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]),
               let infoJson = String(data: infoData, encoding: .utf8) {
                client.publish(topic: "\(config.topicPrefix)/\(path)/info", string: infoJson, retain: true)
            }
        }

        client.publish(topic: "\(config.topicPrefix)/\(path)/availability",
                       string: isReachable ? "online" : "offline", retain: true)
    }

    /// The retained `/info` payload: what an accessory is, as opposed to its state.
    ///
    /// The state topic carries values only — enough to drive a device, not to draw
    /// one the way the app does. The app reads which service a characteristic
    /// belongs to (an AC is a heater_cooler with a speed, not a fan), its bounds and
    /// valid values, and the manufacturer (whether a blind's 0 means open or
    /// closed). Mirrors `_device_info` in the cloud bridge, key for key.
    static func deviceInfo(_ accessory: [String: Any]) -> [String: Any]? {
        var info: [String: Any] = [:]
        var keys: [String: Any] = [:]
        for service in accessory["services"] as? [[String: Any]] ?? [] {
            let serviceType = service["serviceType"] as? String ?? ""
            for char in service["characteristics"] as? [[String: Any]] ?? [] {
                guard let charType = char["characteristicType"] as? String else { continue }
                if serviceType == "accessory_information" {
                    if charType == "manufacturer" || charType == "model",
                       let value = char["value"] as? String, !value.isEmpty {
                        info[charType] = value
                    }
                    continue
                }
                guard let simpleName = CharacteristicMapper.simpleNameForType(charType),
                      keys[simpleName] == nil else { continue }
                var meta: [String: Any] = [
                    "service": serviceType,
                    "writable": char["isWritable"] as? Bool ?? false,
                ]
                for (src, dst) in [("minValue", "min"), ("maxValue", "max"), ("stepValue", "step"), ("validValues", "valid")] {
                    if let v = char[src], !(v is NSNull) { meta[dst] = v }
                }
                if let words = CharacteristicMapper.doorWords[simpleName] {
                    // The state topic says a door in words, so its bounds mean nothing here.
                    let valid = (meta["valid"] as? [Any])?.map {
                        CharacteristicMapper.publishValue($0, forProperty: simpleName)
                    }
                    meta = ["service": serviceType, "writable": meta["writable"] ?? false, "valid": valid ?? words]
                }
                keys[simpleName] = meta
            }
        }
        guard !keys.isEmpty else { return nil }
        if let category = accessory["category"] as? String, !category.isEmpty {
            info["category"] = category
        }
        info["keys"] = keys
        return info
    }

    // MARK: - HA Discovery (per home, per client)

    private func publishHADiscoveryForHome(homeId: String, client: MQTTClient, config: MQTTBrokerConfig) {
        guard let webView = webView else { return }

        let js = """
        (async function() {
            try {
                \(Self.jsListHelper)
                const accessories = await window.__hcMqttList(
                    'accessories.list', { homeId: '\(homeId)', includeValues: true }, 'accessories');
                return JSON.stringify(accessories);
            } catch (e) {
                return JSON.stringify({ error: e.message || String(e) });
            }
        })();
        """

        DispatchQueue.main.async {
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self,
                      let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let accessories = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

                var configCount = 0
                for accessory in accessories {
                    guard let accId = accessory["id"] as? String,
                          let path = self.reverseAccessoryMap[accId] else { continue }

                    let configs = self.discovery.generateConfigs(
                        accessory: accessory,
                        topicPrefix: config.topicPrefix,
                        topicPath: path,
                        discoveryPrefix: config.haDiscoveryPrefix
                    )

                    for (topic, payload) in configs {
                        client.publish(topic: topic, payload: payload, retain: true)
                        configCount += 1
                    }
                }
                NSLog("[MQTTBridge] Published %d HA discovery configs to '%@'", configCount, config.name)
            }
        }
    }

    // MARK: - Inbound: MQTT → HomeKit

    private func handleIncomingMessage(topic: String, payload: Data, brokerId: String) {
        guard let homeId = brokerHomeMap[brokerId],
              let config = brokerConfigs[homeId]?.first(where: { $0.id == brokerId }) else { return }

        let prefix = config.topicPrefix
        let parts = topic.components(separatedBy: "/")

        // {prefix}/{home}/{room}/{accessory}/set, and the roomless
        // {prefix}/{home}/{accessory}/set for accessories that publish state
        // directly under the home.
        if (parts.count == 5 || parts.count == 4) && parts[0] == prefix && parts[parts.count - 1] == "set" {
            handleSetCommand(topicParts: parts, payload: payload)
        }
        // {prefix}/{home}/scene/{scene}/execute
        else if parts.count == 5 && parts[0] == prefix && parts[2] == "scene" && parts[4] == "execute" {
            handleSceneCommand(topicParts: parts)
        }
    }

    private func handleSetCommand(topicParts: [String], payload: Data) {
        // Everything between the topic prefix and the trailing "set" — which is
        // "{home}/{room}/{accessory}" or, for a home-level accessory,
        // "{home}/{accessory}". Either way it is exactly the path the publish
        // side stored in accessoryMap.
        let path = topicParts[1..<(topicParts.count - 1)].joined(separator: "/")
        guard let accessoryId = accessoryMap[path] else {
            NSLog("[MQTTBridge] Unknown accessory path: %@", path)
            return
        }

        guard let updates = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            NSLog("[MQTTBridge] Invalid set payload")
            return
        }

        for (simpleName, value) in updates {
            guard let charType = CharacteristicMapper.typeForSimpleName(simpleName) else {
                NSLog("[MQTTBridge] Unknown characteristic: %@", simpleName)
                continue
            }
            var value = value
            if CharacteristicMapper.doorWords[simpleName.lowercased()] != nil {
                do {
                    value = try CharacteristicMapper.convertSimpleValue(value, forProperty: simpleName)
                } catch {
                    NSLog("[MQTTBridge] Set refused: %@", error.localizedDescription)
                    continue
                }
            }

            let dedupKey = "\(accessoryId):\(charType)"
            recentPublishes[dedupKey] = Date()

            sendHomeKitCommand(
                action: "characteristic.set",
                payload: [
                    "accessoryId": accessoryId,
                    "characteristicType": charType,
                    "value": value
                ]
            )
        }
    }

    private func handleSceneCommand(topicParts: [String]) {
        let homeSlug = topicParts[1]
        let sceneSlug = topicParts[3]

        guard let homeId = homeSlugMap[homeSlug] else {
            NSLog("[MQTTBridge] Unknown home slug: %@", homeSlug)
            return
        }

        let js = """
        (async function() {
            \(Self.jsListHelper)
            const scenes = await window.__hcMqttList('scenes.list', { homeId: '\(homeId)' }, 'scenes');
            return JSON.stringify(scenes);
        })();
        """

        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self = self,
                      let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let scenes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

                for scene in scenes {
                    guard let sceneId = scene["id"] as? String,
                          let sceneName = scene["name"] as? String else { continue }

                    let slug = self.makeSlug(name: sceneName, id: sceneId)
                    if slug == sceneSlug {
                        self.sendHomeKitCommand(action: "scene.execute", payload: ["sceneId": sceneId])
                        return
                    }
                }
                NSLog("[MQTTBridge] Scene not found: %@", sceneSlug)
            }
        }
    }

    // MARK: - JS Bridge Communication

    private func sendHomeKitCommand(action: String, payload: [String: Any]) {
        guard let webView = webView else { return }

        let clientId = "mqtt_\(UUID().uuidString.prefix(8))"
        let message: [String: Any] = [
            "id": clientId,
            "type": "request",
            "action": action,
            "payload": payload
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let messageJson = String(data: data, encoding: .utf8) else { return }

        let escaped = messageJson
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")

        let js = "window.__localserver_request && window.__localserver_request('\(clientId)', '\(escaped)');"

        DispatchQueue.main.async {
            webView.evaluateJavaScript(js) { _, error in
                if let error = error {
                    NSLog("[MQTTBridge] JS eval error: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // No-op — command responses flow through LocalNetworkBridge
    }

    // MARK: - Status

    var statusDescription: String {
        let connected = clients.values.filter { if case .connected = $0.state { return true }; return false }.count
        let total = clients.count
        if total == 0 { return "no brokers" }
        return "\(connected)/\(total) connected"
    }
}
