import Foundation
import WebKit
#if canImport(UIKit)
import UIKit
#endif

/// How much work the native HomeKit bridge is carrying, and for how long.
///
/// The relay can sit connected but answering nothing, and from the server every
/// signal looks healthy — so the app has to say for itself whether its bridge is
/// backed up. Diagnosing that fault the first time took an evening of inference
/// precisely because nothing here was measured.
///
/// Deliberately tiny: two counters and a date. It runs on every bridge call, so
/// it must never be the thing that makes a call slow.
@MainActor
final class BridgeLoad {
    static let shared = BridgeLoad()

    private var inFlight: [Int: (method: String, started: Date)] = [:]
    private var nextTicket = 0
    /// Bridge calls completed since the last read, for a rate.
    private var completed = 0
    private var windowStarted = Date()

    func begin(method: String) -> Int {
        nextTicket &+= 1
        inFlight[nextTicket] = (method, Date())
        return nextTicket
    }

    func finish(_ ticket: Int) {
        inFlight.removeValue(forKey: ticket)
        completed &+= 1
    }

    /// Methods that legitimately sit unanswered because they are waiting on a
    /// person rather than a device — a system permission prompt has no deadline.
    /// They still count towards the load figure, but they must never be read as
    /// a wedged bridge, or the watchdog would reload the page out from under
    /// someone in the middle of answering a prompt.
    private static let userBlockingMethods: Set<String> = ["notification.requestPermission"]

    /// The oldest in-flight call that could indicate a wedged bridge, if any.
    ///
    /// A pure read: unlike `snapshot()` it has no side effects, so the watchdog
    /// can poll it every tick without disturbing the calls-per-minute window.
    func oldestWedgeable(now: Date = Date()) -> (method: String, seconds: TimeInterval)? {
        guard let oldest = inFlight.values
            .filter({ !BridgeLoad.userBlockingMethods.contains($0.method) })
            .min(by: { $0.started < $1.started })
        else { return nil }
        return (oldest.method, now.timeIntervalSince(oldest.started))
    }

    /// Forget everything in flight.
    ///
    /// Called when the page is torn down: those calls would answer into a
    /// WebView that no longer exists, so carrying their age across the reload
    /// would make the fresh page look wedged from the moment it loads — and the
    /// watchdog would reload it again, forever. The underlying Swift tasks are
    /// left alone; they cannot be cancelled, and their results now go nowhere.
    func abandonInFlight() {
        inFlight.removeAll()
    }

    /// A snapshot for the watchdog to attach to its report.
    func snapshot() -> [String: String] {
        let now = Date()
        let oldest = inFlight.values.min(by: { $0.started < $1.started })
        let elapsed = max(now.timeIntervalSince(windowStarted), 0.001)
        let rate = Double(completed) / elapsed * 60.0

        defer { completed = 0; windowStarted = now }
        return [
            "bridgePending": String(inFlight.count),
            "bridgeOldestSeconds": oldest.map { String(format: "%.1f", now.timeIntervalSince($0.started)) } ?? "0",
            "bridgeOldestMethod": oldest?.method ?? "-",
            "bridgeCallsPerMin": String(Int(rate)),
        ]
    }
}

#if !canImport(HomeKit)
/// Stub for platforms without HomeKit.
///
/// This file is compiled into two targets: the app (SDKROOT iphoneos, so iOS
/// **and** Mac Catalyst — both have HomeKit) and MenuBarPlugin (SDKROOT macosx,
/// which does not). The gate is `canImport(HomeKit)` rather than a platform
/// check because availability of the framework is the actual requirement — a
/// `targetEnvironment(macCatalyst)` gate happened to work only because it
/// excluded plain macOS as a side effect, and it also excluded iOS, where the
/// bridge works perfectly well.
@MainActor
class HomeKitBridge: NSObject, ObservableObject {
    func updateCameraSession(token: String?) {}
    func attach(webView: WKWebView) {}
    func detach() {}
    func handle(method: String?, payload: [String: Any]?, callbackId: String?) {}
}
#else

import HomeKit
#if targetEnvironment(macCatalyst)
import ServiceManagement
#endif

/// Bridge exposing HomeKit operations to JavaScript in the WebView.
/// Handles all PROTOCOL.md actions via the webkit message handler system.
@MainActor
class HomeKitBridge: NSObject, ObservableObject, HomeKitManagerDelegate {
    private let homeKitManager: HomeKitManager

    /// WebView for sending events back to JavaScript.
    /// Public read access for AppDelegate to use for menu bar control via JS injection.
    public private(set) weak var webView: WKWebView?

    /// Pending callbacks waiting for async responses
    private var pendingCallbacks: [String: String] = [:]

    #if targetEnvironment(macCatalyst)
    /// Camera snapshots and live frames, cloud relay only. Frames and session
    /// state leave through the same event channel as characteristic changes.
    private lazy var cameras: CameraCaptureService = {
        let service = CameraCaptureService(homeKitManager: homeKitManager)
        service.onFrame = { [weak self] payload in self?.pushEvent(type: "camera_frame", payload: payload) }
        service.onLiveState = { [weak self] payload in self?.pushEvent(type: "camera_live_state", payload: payload) }
        return service
    }()
    #endif

    func updateCameraSession(token: String?) {
        #if targetEnvironment(macCatalyst)
        cameras.updateSession(token: token, staging: AppConfig.isStaging)
        #endif
    }

    /// In-memory relay log buffer (capped to prevent unbounded growth)
    private var relayLogBuffer: [[String: Any]] = []
    private static let maxRelayLogs = 500

    /// Timestamp formatter for relay logs (HH:mm:ss.SSS)
    private static let logTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    init(homeKitManager: HomeKitManager) {
        self.homeKitManager = homeKitManager
        super.init()
        // What a hosted Apple Home bridge has to say reaches the web app as events.
        AppleHomeManager.shared.push = { [weak self] type, payload in self?.pushEvent(type: type, payload: payload) }
        homeKitManager.delegate = self
    }

    /// Attach the WebView for sending events back to JavaScript
    func attach(webView: WKWebView) {
        self.webView = webView
        print("[HomeKitBridge] Attached to WebView")
    }

    /// Detach the WebView
    func detach() {
        self.webView = nil
        print("[HomeKitBridge] Detached from WebView")
    }

    // MARK: - Handle JS Calls

    /// Handle a method call from JavaScript
    /// - Parameters:
    ///   - method: The method name (e.g., "homes.list", "characteristic.set")
    ///   - payload: The payload dictionary
    ///   - callbackId: The callback ID to send the response back
    func handle(method: String?, payload: [String: Any]?, callbackId: String?) {
        guard let method = method, let callbackId = callbackId else {
            print("[HomeKitBridge] Invalid method call - missing method or callbackId")
            return
        }

        print("[HomeKitBridge] Handling method: \(method), callbackId: \(callbackId)")

        let isDebugMethod = method.hasPrefix("debug.")
        // What a bridge is told to be holds its setup code and its signing
        // key. That these calls happened is recorded; what was in them is not.
        let carriesSecrets = method == "appleHome.serveAll" || method == "appleHome.serve"

        Task { @MainActor in
            if !isDebugMethod {
                self.recordRelayLog(method: method, direction: "REQ", payload: carriesSecrets ? nil : payload)
            }

            let startTime = CFAbsoluteTimeGetCurrent()
            let ticket = BridgeLoad.shared.begin(method: method)
            defer { BridgeLoad.shared.finish(ticket) }

            do {
                let result = try await self.executeMethod(method, payload: payload ?? [:])

                if !isDebugMethod {
                    let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    self.recordRelayLog(method: method, direction: "RESP", result: carriesSecrets ? nil : result, durationMs: durationMs)
                }

                self.sendSuccess(callbackId: callbackId, result: result)
            } catch {
                if !isDebugMethod {
                    let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    self.recordRelayLog(method: method, direction: "RESP", error: error.localizedDescription, durationMs: durationMs)
                }

                self.sendError(callbackId: callbackId, error: error)
            }
        }
    }

    /// Format payload for log display (truncated if too long)
    private func formatPayloadForLog(_ payload: [String: Any]?) -> String? {
        guard let payload = payload, !payload.isEmpty else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        if string.count > 200 {
            return String(string.prefix(200)) + "..."
        }
        return string
    }

    /// Format result for log display (truncated if too long)
    private func formatResultForLog(_ result: Any) -> String? {
        let sanitized = sanitizeForJSON(result)
        guard let data = try? JSONSerialization.data(withJSONObject: sanitized, options: []),
              let string = String(data: data, encoding: .utf8) else {
            return String(describing: result)
        }
        if string.count > 200 {
            return String(string.prefix(200)) + "..."
        }
        return string
    }

    /// Convert a value to a JSON-safe type (handles Data, NSNumber edge cases, etc.)
    private func toJSONSafe(_ value: Any) -> Any {
        switch value {
        case let data as Data:
            // Convert Data to base64 string
            return data.base64EncodedString()
        case let number as NSNumber:
            // NSNumber can represent bools, ints, or doubles
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            } else if number.doubleValue == Double(number.intValue) {
                return number.intValue
            } else {
                return number.doubleValue
            }
        case let array as [Any]:
            return array.map { toJSONSafe($0) }
        case let dict as [String: Any]:
            return dict.mapValues { toJSONSafe($0) }
        default:
            return value
        }
    }

    /// Recursively sanitize a value for JSON serialization
    private func sanitizeForJSON(_ value: Any) -> Any {
        return toJSONSafe(value)
    }

    // MARK: - Method Execution

    private func executeMethod(_ method: String, payload: [String: Any]) async throws -> Any {
        switch method {
        // Capability probe. Deliberately does NOT wait for readiness — it is
        // the call the web app makes to decide whether Local Mode is even
        // offerable, so it has to answer promptly even when HomeKit is denied
        // or still loading. Everything else here waits; this one reports.
        case "homekit.status":
            return homeKitStatus()

        // Home operations
        case "homes.list":
            return try await listHomes()

        // Room operations
        case "rooms.list":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await listRooms(homeId: homeId)

        case "room.create":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            guard let name = payload["name"] as? String else {
                throw HomeKitBridgeError.missingParameter("name")
            }
            return try await createRoom(homeId: homeId, name: name)

        case "room.delete":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            guard let roomId = payload["roomId"] as? String else {
                throw HomeKitBridgeError.missingParameter("roomId")
            }
            return try await deleteRoom(homeId: homeId, roomId: roomId)

        // Zone operations
        case "zones.list":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await listZones(homeId: homeId)

        // Service group operations
        case "serviceGroups.list":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await listServiceGroups(homeId: homeId)

        case "serviceGroup.set":
            let homeId = payload["homeId"] as? String
            guard let groupId = payload["groupId"] as? String,
                  let characteristicType = payload["characteristicType"] as? String else {
                throw HomeKitBridgeError.missingParameter("groupId or characteristicType")
            }
            guard let value = payload["value"] else {
                throw HomeKitBridgeError.missingParameter("value")
            }
            return try await setServiceGroupCharacteristic(
                homeId: homeId,
                groupId: groupId,
                characteristicType: characteristicType,
                value: value
            )

        // Accessory operations
        case "accessories.list":
            let homeId = payload["homeId"] as? String
            let roomId = payload["roomId"] as? String
            let includeValues = payload["includeValues"] as? Bool ?? true
            return try await listAccessories(homeId: homeId, roomId: roomId, includeValues: includeValues)

        case "accessory.get":
            guard let accessoryId = payload["accessoryId"] as? String else {
                throw HomeKitBridgeError.missingParameter("accessoryId")
            }
            return try await getAccessory(accessoryId: accessoryId)

        case "accessory.refresh":
            guard let accessoryId = payload["accessoryId"] as? String else {
                throw HomeKitBridgeError.missingParameter("accessoryId")
            }
            return try await refreshAccessory(accessoryId: accessoryId)

        // Characteristic operations
        case "characteristic.get":
            guard let accessoryId = payload["accessoryId"] as? String,
                  let characteristicType = payload["characteristicType"] as? String else {
                throw HomeKitBridgeError.missingParameter("accessoryId or characteristicType")
            }
            return try await getCharacteristic(accessoryId: accessoryId, characteristicType: characteristicType)

        case "characteristic.set":
            guard let accessoryId = payload["accessoryId"] as? String,
                  let characteristicType = payload["characteristicType"] as? String else {
                throw HomeKitBridgeError.missingParameter("accessoryId or characteristicType")
            }
            guard let value = payload["value"] else {
                throw HomeKitBridgeError.missingParameter("value")
            }
            return try await setCharacteristic(accessoryId: accessoryId, characteristicType: characteristicType, value: value)

        case "characteristics.set":
            guard let writes = payload["writes"] as? [[String: Any]] else {
                throw HomeKitBridgeError.missingParameter("writes")
            }
            return try await setCharacteristics(writes)

        // Scene operations
        case "scenes.list":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await listScenes(homeId: homeId)

        case "scene.execute":
            guard let sceneId = payload["sceneId"] as? String else {
                throw HomeKitBridgeError.missingParameter("sceneId")
            }
            return try await executeScene(sceneId: sceneId)

        case "scene.create":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await createScene(homeId: homeId, params: payload)

        case "scene.update":
            guard let sceneId = payload["sceneId"] as? String else {
                throw HomeKitBridgeError.missingParameter("sceneId")
            }
            return try await updateScene(sceneId: sceneId, params: payload)

        case "scene.delete":
            guard let sceneId = payload["sceneId"] as? String else {
                throw HomeKitBridgeError.missingParameter("sceneId")
            }
            return try await deleteScene(sceneId: sceneId)

        // Automation operations
        case "automations.list":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await listAutomations(homeId: homeId)

        case "automation.get":
            guard let automationId = payload["automationId"] as? String else {
                throw HomeKitBridgeError.missingParameter("automationId")
            }
            return try await getAutomation(automationId: automationId)

        case "automation.create":
            guard let homeId = payload["homeId"] as? String else {
                throw HomeKitBridgeError.missingParameter("homeId")
            }
            return try await createAutomation(homeId: homeId, params: payload)

        case "automation.update":
            guard let automationId = payload["automationId"] as? String else {
                throw HomeKitBridgeError.missingParameter("automationId")
            }
            return try await updateAutomation(automationId: automationId, params: payload)

        case "automation.delete":
            guard let automationId = payload["automationId"] as? String else {
                throw HomeKitBridgeError.missingParameter("automationId")
            }
            return try await deleteAutomation(automationId: automationId)

        case "automation.enable":
            guard let automationId = payload["automationId"] as? String else {
                throw HomeKitBridgeError.missingParameter("automationId")
            }
            return try await setAutomationEnabled(automationId: automationId, enabled: true)

        case "automation.disable":
            guard let automationId = payload["automationId"] as? String else {
                throw HomeKitBridgeError.missingParameter("automationId")
            }
            return try await setAutomationEnabled(automationId: automationId, enabled: false)

        // State operations (bulk)
        case "state.set":
            guard let state = payload["state"] as? [String: [String: [String: Any]]] else {
                throw HomeKitBridgeError.missingParameter("state")
            }
            let homeId = payload["homeId"] as? String
            return try await setState(state: state, homeId: homeId)

        // Observation operations
        case "observe.start":
            return startObserving()

        case "observe.stop":
            return stopObserving()

        case "observe.reset":
            return resetObservationTimeout()

        // MARK: Apple Home (saying where a bridge is, from inside the house; see AppleHomeAnnouncer)
        case "appleHome.announce":
            return AppleHomeAnnouncer.shared.announce(
                name: payload["name"] as? String ?? "Homecast",
                host: payload["host"] as? String ?? "",
                port: (payload["port"] as? NSNumber)?.intValue ?? 0,
                txt: payload["txt"] as? [String: String] ?? [:],
                seconds: (payload["seconds"] as? NSNumber)?.doubleValue ?? 30)
        case "appleHome.stopAnnouncing":
            AppleHomeAnnouncer.shared.stop()
            return ["announcing": false]
        case "appleHome.announcing":
            return AppleHomeAnnouncer.shared.status()
        case "appleHome.addAccessory":
            // Apple's own Add Accessory sheet, opened over Homecast so that
            // Homecast stays in front and goes on announcing while it is used.
            #if targetEnvironment(macCatalyst)
            return ["added": false, "cancelled": false, "error": "Adding to Apple Home is done on an iPhone or iPad."]
            #else
            // Only a home this device has. Given an id Apple does not know
            // (Homecast's own, on a device that has not matched the home yet),
            // the sheet is opened with none and asks which home.
            let asked = (payload["homeId"] as? String).flatMap { UUID(uuidString: $0) }
            let home = asked.flatMap { id in homeKitManager.homes.contains { $0.uniqueIdentifier == id } ? id : nil }
            return await withCheckedContinuation { continuation in
                AppleHomeAccessorySetup.open(homeIdentifier: home) { continuation.resume(returning: $0) }
            }
            #endif

        case "appleHome.readiness":
            // Before anything is created: does this home have a hub, and is
            // this phone on the network that hub is on?
            #if targetEnvironment(macCatalyst)
            return ["supported": false]
            #else
            let wanted = (payload["homeId"] as? String).flatMap { UUID(uuidString: $0) }
            let home = wanted.flatMap { id in homeKitManager.homes.first { $0.uniqueIdentifier == id } }
            return await withCheckedContinuation { continuation in
                AppleHomeReadiness.check(home: home) { continuation.resume(returning: $0) }
            }
            #endif

        // MARK: Apple Home (the bridges this Mac hosts; see AppleHomeManager)
        case "appleHome.status", "appleHome.serveAll", "appleHome.serve", "appleHome.stop", "appleHome.forgetHome",
             "appleHome.setThings", "appleHome.setValue", "appleHome.setPicture", "appleHome.setOwnSerials",
             "appleHome.rooms":
            // Which accessories are Homecast's own matters to anything that
            // reads a home, so the phone is told too. Hosting is the Mac's.
            if method == "appleHome.setOwnSerials" {
                AppleHomeManager.shared.setOwnSerials(payload["serials"] as? [String] ?? [])
                return ["ok": true]
            }
            #if targetEnvironment(macCatalyst)
            let manager = AppleHomeManager.shared
            let homeId = payload["homeId"] as? String ?? ""
            switch method {
            case "appleHome.serveAll":
                return manager.serveAll(payload["bridges"] as? [[String: Any]] ?? [], ownSerials: payload["ownSerials"] as? [String] ?? [],
                                        forget: payload["forget"] as? [String] ?? [])
            case "appleHome.serve":
                return manager.serve(payload)
            case "appleHome.stop":
                // The home's bridge was removed in Homecast. Stopped and forgotten.
                return manager.remove(homeId: homeId)
            case "appleHome.rooms":
                return manager.rooms(homeId: homeId, homes: homeKitManager.homes)
            case "appleHome.forgetHome":
                return manager.forgetHome(homeId: homeId)
            case "appleHome.setThings":
                return manager.setThings(homeId: homeId, things: payload["things"] as? [[String: Any]] ?? [])
            case "appleHome.setValue":
                return manager.setValue(homeId: homeId, id: payload["id"] as? String ?? "", value: payload["value"] ?? NSNull())
            case "appleHome.setPicture":
                return manager.setPicture(homeId: homeId, id: payload["id"] as? String ?? "",
                                          picture: payload["picture"] as? String, glance: payload["glance"] as? String)
            default:
                return manager.status(homeId: payload["homeId"] as? String)
            }
            #else
            return ["supported": false]
            #endif

        // MARK: Cameras (cloud-managed relay only)
        case "camera.engine.set":
            // The web app's verdict on this Mac — see AppConfig.cameraEngineEnabled.
            // Callable whatever the current answer is; everything below is not.
            #if targetEnvironment(macCatalyst)
            guard !AppConfig.isCommunity else { throw CameraError.managedOnly }
            let enabled = payload["enabled"] as? Bool ?? false
            if !enabled, AppConfig.cameraEngineEnabled {
                // Viewers on a Mac that is no longer the managed relay.
                _ = cameras.stopLive(accessoryId: nil, viewerId: nil)
            }
            CameraEngine.shared.setEnabled(enabled)
            return ["enabled": enabled, "engineWindow": CameraEngine.shared.isAvailable]
            #else
            throw CameraError.managedOnly
            #endif
        case "camera.capabilities", "camera.snapshot", "camera.live.start", "camera.live.keepalive",
             "camera.live.stop", "camera.requestScreenRecording":
            #if targetEnvironment(macCatalyst)
            // A self-hosted relay has no engine window and answers as one
            // that could never capture — the cloud refuses these before they
            // reach a relay, so this is the backstop, not the gate.
            guard AppConfig.cameraEngineEnabled else { throw CameraError.managedOnly }
            switch method {
            case "camera.capabilities":
                return cameras.capabilities()
            case "camera.requestScreenRecording":
                return cameras.requestScreenRecording()
            case "camera.snapshot":
                guard let accessoryId = payload["accessoryId"] as? String else { throw HomeKitBridgeError.missingParameter("accessoryId") }
                return try await cameras.snapshot(accessoryId: accessoryId,
                                                  maxWidth: payload["maxWidth"] as? Int,
                                                  maxAgeSec: payload["maxAgeSec"] as? Double,
                                                  allowStaleOnError: payload["allowStaleOnError"] as? Bool ?? false)
            case "camera.live.start":
                guard let accessoryId = payload["accessoryId"] as? String else { throw HomeKitBridgeError.missingParameter("accessoryId") }
                return try await cameras.startLive(accessoryId: accessoryId,
                                                   fps: payload["fps"] as? Double,
                                                   maxWidth: payload["maxWidth"] as? Int,
                                                   quality: payload["quality"] as? Double,
                                                   viewerId: payload["viewerId"] as? String,
                                                   viewerInstance: payload["viewerInstance"] as? String)
            case "camera.live.keepalive":
                guard let accessoryId = payload["accessoryId"] as? String else { throw HomeKitBridgeError.missingParameter("accessoryId") }
                return cameras.keepalive(accessoryId: accessoryId, viewerId: payload["viewerId"] as? String)
            default:
                return cameras.stopLive(accessoryId: payload["accessoryId"] as? String, viewerId: payload["viewerId"] as? String)
            }
            #else
            throw CameraError.managedOnly
            #endif

        // Debug operations
        case "debug.getRelayLogs":
            return getRelayLogs()

        case "debug.getWebViewLogs":
            return getWebViewLogs()

        case "debug.getStats":
            return try await getStats()

        case "debug.clearRelayLogs":
            return clearRelayLogs()

        case "debug.clearWebViewLogs":
            return clearWebViewLogs()

        // Settings operations
        case "settings.getLaunchAtLogin":
            return getLaunchAtLogin()

        case "settings.setLaunchAtLogin":
            guard let enabled = payload["enabled"] as? Bool else {
                throw HomeKitBridgeError.missingParameter("enabled")
            }
            return setLaunchAtLogin(enabled: enabled)

        case "settings.getEnvironment":
            return getEnvironment()

        case "settings.setEnvironment":
            guard let environment = payload["environment"] as? String else {
                throw HomeKitBridgeError.missingParameter("environment")
            }
            return setEnvironment(environment: environment)

        // Notification operations
        case "notification.show":
            let message = payload["message"] as? String ?? ""
            let title = payload["title"] as? String
            let data = payload["data"] as? [String: Any]
            NotificationManager.shared.showLocalNotification(
                title: title,
                message: message,
                data: data
            )
            return ["success": true]

        case "notification.requestPermission":
            let granted = await NotificationManager.shared.requestPermission()
            return ["granted": granted]

        case "notification.getAPNsToken":
            return ["token": NotificationManager.shared.apnsToken as Any]

        // File export. A blob download from an <a download> silently does
        // nothing in WKWebView unless the host implements WKDownloadDelegate,
        // which is why Export CSV appeared broken in the app. The web app
        // probes file.canSave and routes here when it answers yes.
        case "file.canSave":
            #if canImport(UIKit)
            return ["canSave": true]
            #else
            return ["canSave": false]
            #endif

        case "file.save":
            #if canImport(UIKit)
            guard let filename = payload["filename"] as? String else {
                throw HomeKitBridgeError.missingParameter("filename")
            }
            guard let contents = payload["contents"] as? String else {
                throw HomeKitBridgeError.missingParameter("contents")
            }
            return try await saveFile(filename: filename, contents: contents)
            #else
            throw HomeKitBridgeError.operationFailed("File export is not available here")
            #endif

        default:
            throw HomeKitBridgeError.unknownMethod(method)
        }
    }

    // MARK: - HomeKit Operations

    private func listHomes() async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let homes = homeKitManager.listHomes()
        return homes.map { home in
            [
                "id": home.id,
                "name": home.name,
                "isPrimary": home.isPrimary,
                "roomCount": home.roomCount,
                "accessoryCount": home.accessoryCount,
                "isAdmin": home.isAdmin
            ]
        }
    }

    private func listRooms(homeId: String) async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let rooms = try homeKitManager.listRooms(homeId: homeId)
        return rooms.map { room in
            [
                "id": room.id,
                "name": room.name,
                "accessoryCount": room.accessoryCount,
                "isDefault": room.isDefault
            ]
        }
    }

    private func createRoom(homeId: String, name: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let room = try await homeKitManager.createRoom(homeId: homeId, name: name)
        return ["id": room.id, "name": room.name, "accessoryCount": room.accessoryCount]
    }

    private func deleteRoom(homeId: String, roomId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        try await homeKitManager.deleteRoom(homeId: homeId, roomId: roomId)
        return ["success": true]
    }

    private func listZones(homeId: String) async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let zones = try homeKitManager.listZones(homeId: homeId)
        return zones.map { zone in
            [
                "id": zone.id,
                "name": zone.name,
                "roomIds": zone.roomIds
            ]
        }
    }

    private func listServiceGroups(homeId: String) async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let groups = try homeKitManager.listServiceGroups(homeId: homeId)
        return groups.map { group in
            [
                "id": group.id,
                "name": group.name,
                "serviceIds": group.serviceIds,
                "accessoryIds": group.accessoryIds
            ]
        }
    }

    private func setServiceGroupCharacteristic(
        homeId: String?,
        groupId: String,
        characteristicType: String,
        value: Any
    ) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let successCount = try await homeKitManager.setServiceGroupCharacteristic(
            homeId: homeId,
            groupId: groupId,
            characteristicType: characteristicType,
            value: value
        )
        return [
            "success": true,
            "groupId": groupId,
            "successCount": successCount
        ]
    }

    private func listAccessories(homeId: String?, roomId: String?, includeValues: Bool) async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let accessories = try homeKitManager.listAccessories(homeId: homeId, roomId: roomId, includeValues: includeValues)
        return accessories.map { accessory in
            var dict: [String: Any] = [
                "id": accessory.id,
                "name": accessory.name,
                "category": accessory.category,
                "isReachable": accessory.isReachable,
                "services": accessory.services.map { service in
                    [
                        "id": service.id,
                        "name": service.name,
                        "serviceType": service.serviceType,
                        "characteristics": service.characteristics.map { char in
                            var charDict: [String: Any] = [
                                "id": char.id,
                                "characteristicType": char.characteristicType,
                                "isReadable": char.isReadable,
                                "isWritable": char.isWritable
                            ]
                            if let value = char.rawValue {
                                charDict["value"] = value
                            }
                            if let validValues = char.validValues {
                                charDict["validValues"] = validValues
                            }
                            if let minValue = char.minValue {
                                charDict["minValue"] = minValue
                            }
                            if let maxValue = char.maxValue {
                                charDict["maxValue"] = maxValue
                            }
                            if let stepValue = char.stepValue {
                                charDict["stepValue"] = stepValue
                            }
                            return charDict
                        }
                    ]
                }
            ]
            if let homeId = accessory.homeId {
                dict["homeId"] = homeId
            }
            if let roomId = accessory.roomId {
                dict["roomId"] = roomId
            }
            if let roomName = accessory.roomName {
                dict["roomName"] = roomName
            }
            if let camera = accessory.camera {
                dict["camera"] = camera
            }
            return dict
        }
    }

    private func getAccessory(accessoryId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let accessory = try homeKitManager.getAccessory(id: accessoryId)
        var dict: [String: Any] = [
            "id": accessory.id,
            "name": accessory.name,
            "category": accessory.category,
            "isReachable": accessory.isReachable,
            "services": accessory.services.map { service in
                [
                    "id": service.id,
                    "name": service.name,
                    "serviceType": service.serviceType,
                    "characteristics": service.characteristics.map { char in
                        var charDict: [String: Any] = [
                            "id": char.id,
                            "characteristicType": char.characteristicType,
                            "isReadable": char.isReadable,
                            "isWritable": char.isWritable
                        ]
                        if let value = char.rawValue {
                            charDict["value"] = value
                        }
                        if let validValues = char.validValues {
                            charDict["validValues"] = validValues
                        }
                        if let minValue = char.minValue {
                            charDict["minValue"] = minValue
                        }
                        if let maxValue = char.maxValue {
                            charDict["maxValue"] = maxValue
                        }
                        if let stepValue = char.stepValue {
                            charDict["stepValue"] = stepValue
                        }
                        return charDict
                    }
                ]
            }
        ]
        if let homeId = accessory.homeId {
            dict["homeId"] = homeId
        }
        if let roomId = accessory.roomId {
            dict["roomId"] = roomId
        }
        if let camera = accessory.camera {
            dict["camera"] = camera
        }
        if let roomName = accessory.roomName {
            dict["roomName"] = roomName
        }
        return dict
    }

    private func refreshAccessory(accessoryId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        try await homeKitManager.refreshAccessoryValues(id: accessoryId)
        return ["success": true, "accessoryId": accessoryId]
    }

    private func getCharacteristic(accessoryId: String, characteristicType: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let value = try await homeKitManager.readCharacteristic(accessoryId: accessoryId, characteristicType: characteristicType)
        return [
            "accessoryId": accessoryId,
            "characteristicType": characteristicType,
            "value": value
        ]
    }

    private func setCharacteristic(accessoryId: String, characteristicType: String, value: Any) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let result = try await homeKitManager.setCharacteristic(
            accessoryId: accessoryId,
            characteristicType: characteristicType,
            value: value
        )
        return [
            "success": result.success,
            "accessoryId": result.accessoryId,
            "characteristicType": result.characteristic,
            "value": result.newValue
        ]
    }

    /// Bulk sibling of `setCharacteristic`.
    ///
    /// Entries that cannot be read at all are reported as failures rather than
    /// dropped: a caller counting "how many of my lights moved" must not be told
    /// twenty of twenty when it asked for twenty-two.
    private func setCharacteristics(_ writes: [[String: Any]]) async throws -> [String: Any] {
        await homeKitManager.waitForReady()

        var requests: [HomeKitManager.BulkWrite] = []
        var malformed: [[String: Any]] = []
        for write in writes {
            guard let accessoryId = write["accessoryId"] as? String,
                  let characteristicType = write["characteristicType"] as? String,
                  let value = write["value"] else {
                malformed.append([
                    "accessoryId": (write["accessoryId"] as? String) ?? "",
                    "characteristicType": (write["characteristicType"] as? String) ?? "",
                    "success": false,
                    "error": "accessoryId, characteristicType and value are all required",
                ])
                continue
            }
            requests.append(HomeKitManager.BulkWrite(
                accessoryId: accessoryId, characteristicType: characteristicType, value: value
            ))
        }

        let (results, timing) = await homeKitManager.setCharacteristics(requests)
        var changes: [[String: Any]] = results.map { result in
            var entry: [String: Any] = [
                "accessoryId": result.accessoryId,
                "characteristicType": result.characteristicType,
                "success": result.success,
            ]
            if let value = result.value { entry["value"] = value }
            if let error = result.error { entry["error"] = error }
            if result.unreachable { entry["unreachable"] = true }
            return entry
        }
        changes.append(contentsOf: malformed)

        let ok = results.filter { $0.success }.count
        return [
            "success": ok == writes.count,
            "ok": ok,
            "total": writes.count,
            "changes": changes,
            // Where the time went, so a slow batch can be diagnosed from a
            // report instead of from someone's Mac. The JS bridge records a
            // call's response into the relay activity buffer, so this is
            // readable remotely via `debug.getActivity`. See homecast#36.
            "_timing": timing.asDictionary,
        ]
    }

    private func listScenes(homeId: String) async throws -> [[String: Any]] {
        await homeKitManager.waitForReady()
        let scenes = try homeKitManager.listScenes(homeId: homeId)
        return scenes.map { sceneDict($0) }
    }

    private func executeScene(sceneId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let result = try await homeKitManager.executeScene(sceneId: sceneId)
        return [
            "success": result.success,
            "sceneId": result.sceneId
        ]
    }

    private func deleteScene(sceneId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        try await homeKitManager.deleteScene(sceneId: sceneId)
        return [
            "success": true,
            "sceneId": sceneId
        ]
    }

    private func createScene(homeId: String, params: [String: Any]) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let scene = try await homeKitManager.createScene(homeId: homeId, params: params)
        return sceneDict(scene)
    }

    private func updateScene(sceneId: String, params: [String: Any]) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let scene = try await homeKitManager.updateScene(sceneId: sceneId, params: params)
        return sceneDict(scene)
    }

    private func sceneDict(_ scene: SceneModel) -> [String: Any] {
        var obj: [String: Any] = [
            "id": scene.id,
            "name": scene.name,
            "actionCount": scene.actionCount,
            "actionSetType": scene.actionSetType,
            "actions": scene.actions.map { $0.toJSON().toFoundation() }
        ]
        // Non-nil when the scene is an automation's action list — clients
        // should route deletion through the automation, not the scene.
        if let automationName = scene.automationName {
            obj["automationName"] = automationName
        }
        return obj
    }

    private func listAutomations(homeId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let automations = try homeKitManager.listAutomations(homeId: homeId)
        return [
            "automations": automations.map { $0.toJSON().toFoundation() },
            // Said here too, so a home with no automations yet still tells a
            // caller this relay reads and writes condition groups.
            "conditionGroups": true,
        ]
    }

    private func getAutomation(automationId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let automation = try homeKitManager.getAutomation(automationId: automationId)
        return automation.toJSON().toFoundation() as! [String: Any]
    }

    private func createAutomation(homeId: String, params: [String: Any]) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let automation = try await homeKitManager.createAutomation(homeId: homeId, params: params)
        return automation.toJSON().toFoundation() as! [String: Any]
    }

    private func updateAutomation(automationId: String, params: [String: Any]) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let automation = try await homeKitManager.updateAutomation(automationId: automationId, params: params)
        return automation.toJSON().toFoundation() as! [String: Any]
    }

    private func deleteAutomation(automationId: String) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        try await homeKitManager.deleteAutomation(automationId: automationId)
        return [
            "success": true,
            "automationId": automationId
        ]
    }

    private func setAutomationEnabled(automationId: String, enabled: Bool) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let automation = try await homeKitManager.setAutomationEnabled(automationId: automationId, enabled: enabled)
        return automation.toJSON().toFoundation() as! [String: Any]
    }

    private func setState(state: [String: [String: [String: Any]]], homeId: String?) async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let (ok, failed, changes) = try await homeKitManager.setState(state: state, homeId: homeId)
        return [
            "success": failed.isEmpty,
            "ok": ok,
            "failed": failed,
            "changes": changes.map { [
                "accessoryId": $0.accessoryId,
                "characteristicType": $0.characteristicType,
                "value": $0.value
            ] }
        ]
    }

    private func startObserving() -> [String: Any] {
        homeKitManager.startObservingChanges()
        return ["success": true, "observing": true]
    }

    private func stopObserving() -> [String: Any] {
        homeKitManager.stopObservingChanges()
        return ["success": true, "observing": false]
    }

    private func resetObservationTimeout() -> [String: Any] {
        homeKitManager.resetObservationTimeout()
        return ["success": true]
    }

    // MARK: - Relay Log Recording

    private func recordRelayLog(
        method: String,
        direction: String,
        payload: [String: Any]? = nil,
        result: Any? = nil,
        error: String? = nil,
        durationMs: Int? = nil
    ) {
        var entry: [String: Any] = [
            "id": UUID().uuidString,
            "timestamp": Self.logTimestampFormatter.string(from: Date()),
            "method": method,
            "direction": direction,
        ]

        if let payload = payload {
            entry["payload"] = formatPayloadForLog(CameraLogPolicy.metadata(method: method, value: payload) as? [String: Any])
        }
        if let result = result {
            entry["result"] = formatResultForLog(CameraLogPolicy.metadata(method: method, value: result))
        }
        if let error = error {
            entry["error"] = error
        }
        if let durationMs = durationMs {
            entry["durationMs"] = durationMs
        }

        relayLogBuffer.append(entry)

        // Cap buffer size
        if relayLogBuffer.count > Self.maxRelayLogs {
            relayLogBuffer.removeFirst(relayLogBuffer.count - Self.maxRelayLogs)
        }
    }

    // MARK: - Debug Operations

    private func getRelayLogs() -> [[String: Any]] {
        return relayLogBuffer
    }

    private func getWebViewLogs() -> [[String: Any]] {
        return []
    }

    private func getStats() async throws -> [String: Any] {
        await homeKitManager.waitForReady()
        let homes = homeKitManager.listHomes()

        var totalAccessories = 0
        var onlineAccessories = 0
        var offlineAccessories = 0
        var totalRooms = 0
        var totalZones = 0
        var totalScenes = 0
        var totalServiceGroups = 0

        for home in homes {
            totalRooms += home.roomCount
            totalAccessories += home.accessoryCount

            // Get accessories to count online/offline
            if let accessories = try? homeKitManager.listAccessories(homeId: home.id, roomId: nil, includeValues: false) {
                for accessory in accessories {
                    if accessory.isReachable {
                        onlineAccessories += 1
                    } else {
                        offlineAccessories += 1
                    }
                }
            }

            // Get zones count
            if let zones = try? homeKitManager.listZones(homeId: home.id) {
                totalZones += zones.count
            }

            // Get scenes count
            if let scenes = try? homeKitManager.listScenes(homeId: home.id) {
                totalScenes += scenes.count
            }

            // Get service groups count
            if let groups = try? homeKitManager.listServiceGroups(homeId: home.id) {
                totalServiceGroups += groups.count
            }
        }

        return [
            "homes": homes.count,
            "accessories": totalAccessories,
            "accessoriesOnline": onlineAccessories,
            "accessoriesOffline": offlineAccessories,
            "rooms": totalRooms,
            "zones": totalZones,
            "scenes": totalScenes,
            "serviceGroups": totalServiceGroups
        ]
    }

    private func clearRelayLogs() -> [String: Any] {
        relayLogBuffer.removeAll()
        return ["success": true]
    }

    private func clearWebViewLogs() -> [String: Any] {
        return ["success": true]
    }

    // MARK: - Capability

    /// Can this device serve HomeKit itself, and if not, why not?
    ///
    /// The web app needs to tell three states apart before it promises the user
    /// anything: permission refused, permission granted but no homes on this
    /// Apple ID, and ready. They look identical from an empty accessory list,
    /// and only the last one should offer Local Mode.
    private func homeKitStatus() -> [String: Any] {
        // Live, not the cached copy: the cache only moves when the
        // authorization delegate fires, and it does not fire when permission
        // was already granted on a previous launch.
        let status = homeKitManager.liveAuthorizationStatus
        let homeCount = homeKitManager.listHomes().count

        // `HMHomeManagerAuthorizationStatusDetermined` is named the opposite of
        // its meaning — Apple's header says it "indicates the user has not yet
        // made a choice". So this flag being SET means undecided.
        let undecided = status.contains(.determined)

        return [
            "ready": homeKitManager.isReady,
            "authorized": homeKitManager.isHomeDataAuthorized,
            "restricted": status.contains(.restricted),
            // Kept in the shape the web app already reads, but now actually
            // meaning "HomeKit has settled": either it says the user chose, or
            // it has handed us homes, which settles it either way.
            "determined": !undecided || homeCount > 0,
            "homeCount": homeCount,
            "rawStatus": status.rawValue,
        ]
    }

    // MARK: - Settings Operations

    // Launch-at-login is the one Mac-only capability in this bridge:
    // ServiceManagement has no iOS counterpart, and an iPhone has no concept of
    // launching at login. iOS reports it as permanently off rather than failing
    // the call, so a shared settings screen can ask without branching.
    private func getLaunchAtLogin() -> [String: Any] {
        #if targetEnvironment(macCatalyst)
        let status = SMAppService.mainApp.status
        return ["launchAtLogin": status == .enabled]
        #else
        return ["launchAtLogin": false, "supported": false]
        #endif
    }

    private func setLaunchAtLogin(enabled: Bool) -> [String: Any] {
        #if targetEnvironment(macCatalyst)
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            let status = SMAppService.mainApp.status
            return ["success": true, "launchAtLogin": status == .enabled]
        } catch {
            print("[HomeKitBridge] Failed to \(enabled ? "enable" : "disable") launch at login: \(error)")
            let status = SMAppService.mainApp.status
            return ["success": false, "launchAtLogin": status == .enabled]
        }
        #else
        return ["success": false, "launchAtLogin": false, "supported": false]
        #endif
    }

    #if canImport(UIKit)
    /// Write text to a temp file and present the system export sheet.
    ///
    /// Mac Catalyst has no NSSavePanel, so the document picker in export mode
    /// is the supported route — it gives the user Downloads, iCloud, anywhere.
    /// The temp file is the picker's source; the OS copies it to the chosen
    /// destination.
    @MainActor
    private func saveFile(filename: String, contents: String) async throws -> [String: Any] {
        let safeName = filename
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
        try contents.write(to: url, atomically: true, encoding: .utf8)

        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? scene.windows.first?.rootViewController else {
            throw HomeKitBridgeError.operationFailed("No window to present the export sheet")
        }

        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        // Presented from whatever is topmost — settings is itself a sheet.
        var presenter = root
        while let presented = presenter.presentedViewController { presenter = presented }
        presenter.present(picker, animated: true)
        return ["success": true]
    }
    #endif

    private func getEnvironment() -> [String: Any] {
        if AppConfig.isCommunity {
            return ["environment": "community"]
        }
        return ["environment": AppConfig.isStaging ? "staging" : "production"]
    }

    private func setEnvironment(environment: String) -> [String: Any] {
        let isCommunity = environment == "community"
        let isStaging = environment == "staging"

        // Set Community mode flag
        UserDefaults.standard.set(isCommunity, forKey: "com.homecast.communityMode")
        // Only update staging flag when not switching to Community
        if !isCommunity {
            UserDefaults.standard.set(isStaging, forKey: "com.homecast.stagingMode")
        }

        print("[HomeKitBridge] Environment set to \(environment)")
        NotificationCenter.default.post(name: .environmentDidChange, object: nil)
        return ["success": true, "environment": environment]
    }

    // MARK: - Send Responses to JavaScript

    private func sendSuccess(callbackId: String, result: Any) {
        sendCallback(callbackId: callbackId, success: true, data: result, error: nil)
    }

    private func sendError(callbackId: String, error: Error) {
        let errorMessage = error.localizedDescription
        let errorCode: String

        if let bridgeError = error as? HomeKitBridgeError {
            errorCode = bridgeError.code
        } else if let homeKitError = error as? HomeKitError {
            errorCode = homeKitError.code
        } else if let cameraError = error as? CameraError {
            errorCode = cameraError.code
        } else {
            errorCode = "INTERNAL_ERROR"
        }

        sendCallback(callbackId: callbackId, success: false, data: nil, error: [
            "code": errorCode,
            "message": errorMessage
        ])
    }

    private func sendCallback(callbackId: String, success: Bool, data: Any?, error: [String: String]?) {
        guard let webView = webView else {
            print("[HomeKitBridge] No WebView attached, cannot send callback")
            return
        }

        var payload: [String: Any] = [
            "callbackId": callbackId,
            "success": success
        ]

        if let data = data {
            // Sanitize data to ensure it's JSON-serializable (handles Data, etc.)
            payload["data"] = sanitizeForJSON(data)
        }

        if let error = error {
            payload["error"] = error
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            print("[HomeKitBridge] Failed to serialize callback payload")
            return
        }

        let js = "window.__homekit_callback(\(jsonString));"
        webView.evaluateJavaScript(js) { _, error in
            if let error = error {
                print("[HomeKitBridge] Failed to send callback: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Push Events to JavaScript

    private func pushEvent(type: String, payload: [String: Any]) {
        guard let webView = webView else {
            return
        }

        var eventPayload = sanitizeForJSON(payload) as? [String: Any] ?? [:]
        eventPayload["type"] = type

        guard let jsonData = try? JSONSerialization.data(withJSONObject: eventPayload),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            print("[HomeKitBridge] Failed to serialize event payload")
            return
        }

        let js = "window.__homekit_event(\(jsonString));"
        webView.evaluateJavaScript(js) { _, error in
            if let error = error {
                print("[HomeKitBridge] Failed to push event: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Manual Event Push (for menu bar control)

    /// Push a characteristic update event to the WebView.
    /// Used when we control devices directly and need to notify the UI.
    public func pushCharacteristicUpdate(accessoryId: String, homeId: String, characteristicType: String, value: Any) {
        let payload: [String: Any] = [
            "accessoryId": accessoryId,
            "characteristicType": characteristicType,
            "value": value,
            "homeId": homeId
        ]
        pushEvent(type: "characteristic.updated", payload: payload)
    }

    // MARK: - HomeKitManagerDelegate

    func characteristicDidUpdate(accessoryId: String, characteristicType: String, value: Any, context: AccessoryEventContext) {
        var payload: [String: Any] = [
            "accessoryId": accessoryId,
            "characteristicType": characteristicType,
            "value": value,
            "homeId": context.homeId
        ]
        if let roomId = context.roomId {
            payload["roomId"] = roomId
        }
        if !context.serviceGroupIds.isEmpty {
            payload["serviceGroupIds"] = context.serviceGroupIds
        }
        pushEvent(type: "characteristic.updated", payload: payload)

        // Forward to menu bar plugin for real-time updates. Mac-only: the menu
        // bar surface lives in AppDelegate's macCatalyst block, and there is no
        // menu bar to update on iPhone. The pushEvent above is the part the web
        // app consumes, and it runs on both.
        #if targetEnvironment(macCatalyst)
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            appDelegate.forwardCharacteristicUpdate(accessoryId: accessoryId, type: characteristicType, value: value)
        }
        #endif
    }

    func accessoryReachabilityDidUpdate(accessoryId: String, isReachable: Bool, context: AccessoryEventContext) {
        var payload: [String: Any] = [
            "accessoryId": accessoryId,
            "isReachable": isReachable,
            "homeId": context.homeId
        ]
        if let roomId = context.roomId {
            payload["roomId"] = roomId
        }
        if !context.serviceGroupIds.isEmpty {
            payload["serviceGroupIds"] = context.serviceGroupIds
        }
        pushEvent(type: "accessory.reachability", payload: payload)

        // Mac-only, for the same reason as characteristicDidUpdate above.
        #if targetEnvironment(macCatalyst)
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            appDelegate.forwardReachabilityUpdate(accessoryId: accessoryId, isReachable: isReachable)
        }
        #endif
    }

    func homesDidUpdate() {
        pushEvent(type: "homes.updated", payload: [:])
    }
}

// MARK: - Errors

enum HomeKitBridgeError: LocalizedError {
    case unknownMethod(String)
    case missingParameter(String)
    case invalidPayload
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .operationFailed(let reason):
            return reason
        case .unknownMethod(let method):
            return "Unknown method: \(method)"
        case .missingParameter(let param):
            return "Missing required parameter: \(param)"
        case .invalidPayload:
            return "Invalid payload format"
        }
    }

    var code: String {
        switch self {
        case .unknownMethod:
            return "UNKNOWN_METHOD"
        case .missingParameter:
            return "MISSING_PARAMETER"
        case .invalidPayload:
            return "INVALID_PAYLOAD"
        case .operationFailed:
            return "OPERATION_FAILED"
        }
    }
}

#endif // canImport(HomeKit)
