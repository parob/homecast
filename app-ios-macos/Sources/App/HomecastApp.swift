import SwiftUI
import WebKit
import HomeKit
import UIKit
#if os(iOS)
import ReplayKit
#endif
import UniformTypeIdentifiers
import Network

// MARK: - Host info

/// Machine metadata the web layer can't read for itself.
///
/// Injected onto `window` at document start and forwarded to the cloud on the
/// relay's WebSocket handshake. Until this existed a relay was anonymous to the
/// server beyond its generated `device_id`, so the admin panel couldn't tell a
/// stale build or an old macOS from a current one.
///
/// Values are sanitised because they get interpolated into a JS string literal.
enum HostInfo {
    /// e.g. "macOS 15.3.1". `operatingSystemVersionString` returns the noisier
    /// "Version 15.3.1 (Build 24D70)", so build it from the components.
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let name: String
        #if targetEnvironment(macCatalyst)
        name = "macOS"
        #else
        name = UIDevice.current.systemName
        #endif
        let patch = v.patchVersion > 0 ? ".\(v.patchVersion)" : ""
        return jsSafe("\(name) \(v.majorVersion).\(v.minorVersion)\(patch)")
    }

    /// Hardware identifier — "Macmini9,1" on Catalyst, "iPhone15,2" on iOS.
    /// `hw.model` is the Mac's real model; on iOS it reports the same string
    /// `uname` would, which is what we want.
    static var deviceModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return jsSafe(String(cString: bytes))
    }

    /// The machine's name without the Bonjour `.local` suffix — matches how
    /// LocalHTTPServer derives its advertised service name.
    ///
    /// **Never `ProcessInfo.hostName` on iOS.** It performs a *blocking*
    /// reverse-DNS resolution (`-[NSHost blockingResolveUntil:]`), and this is
    /// read from `makeUIView`, on the main thread, during scene creation. On a
    /// phone that resolution stalled for the full 19.96s scene-create budget
    /// and the app was killed with 0x8BADF00D before it ever drew — 20s of wall
    /// clock for 0.587s of CPU, i.e. purely blocked. Macs answer from the local
    /// hostname without a round trip and macOS has no scene watchdog, so that
    /// path keeps the real name.
    static var hostName: String {
        #if targetEnvironment(macCatalyst)
        return jsSafe(ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: ""))
        #else
        // Non-blocking, and a better answer for a phone anyway. iOS 16+ returns
        // the model name rather than the user-chosen one without a special
        // entitlement, which is all the admin panel needs to tell devices apart.
        return jsSafe(UIDevice.current.name)
        #endif
    }

    /// Strip anything that would break out of (or corrupt) a JS string literal.
    private static func jsSafe(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Config

enum AppConfig {
    /// Whether to show the main window when the app launches.
    /// Set to `true` for testing, `false` for production (menu bar only on launch).
    static let showWindowOnLaunch = true

    /// Whether the app is currently configured for the staging environment.
    static var isStaging: Bool {
        UserDefaults.standard.bool(forKey: "com.homecast.stagingMode")
    }

    /// The native header is the standard iOS experience — parob/homecast-cloud#202
    /// removed the Settings opt-out that used to live here. No UserDefaults key
    /// and no setter: iOS always draws it, Catalyst never does.
    static var nativeHeaderPreview: Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    /// A local web origin to load the cloud UI from, instead of homecast.cloud.
    ///
    /// **Debug builds only, cloud mode only.** In cloud mode the UI comes from
    /// `homecast.cloud`, which means a web change cannot be seen inside the
    /// native shell until it has been merged and deployed — and anything that
    /// crosses the native bridge (the native header preview, for one) cannot be
    /// tried at all without shipping half of it first. Pointing the WebView at
    /// a Vite dev server closes that loop: the page comes from the laptop, the
    /// API stays on the cloud.
    ///
    /// Set from outside the app, never from the UI:
    ///
    ///     xcrun simctl spawn booted defaults write cloud.homecast.app \
    ///         com.homecast.devWebOrigin http://localhost:8080
    ///
    /// `localhost` is the only useful value: it is the one non-cloud host in
    /// `WKAppBoundDomains`, and the simulator shares the Mac's loopback. The
    /// web app sees a localhost origin and would call itself Community, so the
    /// shell also injects `__HOMECAST_FORCE_CLOUD__` whenever this is set.
    /// Compiled out of Release, so no App Store build can be redirected.
    static var devWebOrigin: String? {
        #if DEBUG
        guard !isCommunity,
              let raw = UserDefaults.standard.string(forKey: "com.homecast.devWebOrigin")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw), url.scheme != nil, url.host != nil
        else { return nil }
        let origin = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        // Launch arguments live only for that process. Keep a valid Debug
        // override so tapping the app icon reopens the same local preview.
        UserDefaults.standard.set(origin, forKey: "com.homecast.devWebOrigin")
        return origin
        #else
        return nil
        #endif
    }

    /// Whether the app is in Community mode (fully local, no cloud).
    static var isCommunity: Bool {
        UserDefaults.standard.bool(forKey: "com.homecast.communityMode")
    }

    /// Whether this Mac is a cloud-managed relay, and so runs the camera
    /// engine window (`CameraEngine.swift`).
    ///
    /// Cameras are a managed-relay feature: the engine window, the capture
    /// loop and every `camera.*` bridge method exist only on a Mac that
    /// Homecast operates. A customer's own Mac — self-hosted relay, standby,
    /// or Community — never opens the window and refuses the methods.
    ///
    /// The Swift side cannot tell the two apart on its own: the account is
    /// the web app's. It reports through `camera.engine.set` once it knows
    /// who is signed in (`accountType == "managed"`), and the answer is kept
    /// here so the next launch opens the engine before the page has loaded,
    /// as it always did on the managed relay. Cleared on sign-out, and never
    /// read in Community mode.
    static var cameraEngineEnabled: Bool {
        get { !isCommunity && UserDefaults.standard.bool(forKey: "com.homecast.cameraEngine") }
        set { UserDefaults.standard.set(newValue, forKey: "com.homecast.cameraEngine") }
    }

    /// Whether the user has selected a mode (Community or Cloud).
    static var modeSelected: Bool {
        UserDefaults.standard.bool(forKey: "com.homecast.modeSelected")
    }

    /// The port the local HTTP server is running on (set at runtime).
    static var localServerPort: UInt16 = 5656

    /// Saved relay origin for iOS community mode.
    ///
    /// A full origin — `http://192.168.1.50:5656` on the home network,
    /// `https://home.example.com` through a tunnel or VPN. Older installs
    /// stored a bare `host:port`, which is read as http on the way out: that
    /// is what those installs were already doing implicitly.
    static var relayAddress: String? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: "com.homecast.relayAddress") else { return nil }
            return normalizedRelayOrigin(raw)
        }
        set { UserDefaults.standard.set(newValue, forKey: "com.homecast.relayAddress") }
    }

    /// The stable id of the relay this device paired with.
    ///
    /// Distinct from `com.homecast.relayInstanceId`, which is *this* device's
    /// own advertised id. Kept so the relay can be found again by identity
    /// when its address changes, rather than being remembered as an address
    /// that quietly stops being true.
    static var pairedRelayInstanceId: String? {
        get { UserDefaults.standard.string(forKey: "com.homecast.pairedRelayInstanceId") }
        set { UserDefaults.standard.set(newValue, forKey: "com.homecast.pairedRelayInstanceId") }
    }

    /// The relay's WebSocket port, learned from /health. Only meaningful when
    /// the relay is reached on an explicit port; behind a proxy the WebSocket
    /// shares the origin instead.
    static var relayWsPort: Int? {
        get {
            let stored = UserDefaults.standard.integer(forKey: "com.homecast.relayWsPort")
            return stored > 0 ? stored : nil
        }
        set { UserDefaults.standard.set(newValue ?? 0, forKey: "com.homecast.relayWsPort") }
    }

    /// `192.168.1.50:5656` → `http://192.168.1.50:5656`; an explicit scheme is kept.
    static func normalizedRelayOrigin(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let withScheme = trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://")
            ? trimmed
            : "http://\(trimmed)"
        guard let url = URL(string: withScheme), let host = url.host else { return withScheme }
        let scheme = url.scheme ?? "http"
        if let port = url.port {
            // Keep the port only when it isn't the scheme's default, so a
            // proxied relay normalizes to a bare origin.
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefault { return "\(scheme)://\(host):\(port)" }
        }
        return "\(scheme)://\(host)"
    }

    /// Base URL for the web app (changes based on mode).
    ///
    /// Community on iOS serves the *UI* from this device's own loopback server
    /// and points only its API calls at the Mac relay. It used to load the UI
    /// from the relay itself, which made the top-level origin a user-typed LAN
    /// address — impossible to name in WKAppBoundDomains, and every top-level
    /// origin has to be nameable now that the app declares that key (see
    /// Info.plist). localhost is nameable; the relay stays reachable because
    /// only top-level frames are checked, never fetch or WebSocket targets.
    /// The web app already models this split as Community *client* mode.
    static var webBaseURL: String {
        if isCommunity {
            // The port the server actually bound, not the one we hoped for.
            // The ladder can land on 5658 when 5656 is taken — by a previous
            // instance in this same process, most easily — and a WebView aimed
            // at the port we asked for rather than the one that answered just
            // spins on a dead address with no way back.
            let live = LocalHTTPServer.shared?.port ?? 0
            return "http://localhost:\(live != 0 ? live : localServerPort)"
        }
        if let dev = devWebOrigin { return dev }
        return isStaging ? "https://staging.homecast.cloud" : "https://homecast.cloud"
    }

    /// Base URL for the cloud API. Nil in Community mode (no cloud endpoint).
    /// Used by LogShipper to post Mac-side logs to /internal/logs.
    static var apiBaseURL: URL? {
        if isCommunity { return nil }
        return URL(string: isStaging ? "https://staging.api.homecast.cloud" : "https://api.homecast.cloud")
    }
}

// Notifications
extension Notification.Name {
    static let reloadWebView = Notification.Name("reloadWebView")
    static let hardRefreshWebView = Notification.Name("hardRefreshWebView")
    static let environmentDidChange = Notification.Name("environmentDidChange")
    static let relayStatusDidChange = Notification.Name("relayStatusDidChange")
    static let localServerDidStart = Notification.Name("localServerDidStart")
    /// A universal link arrived. `object` is the `URL` to open.
    static let openDeepLink = Notification.Name("openDeepLink")
}

@main
struct HomecastApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appDelegate.homeKitManager)
                .environmentObject(appDelegate.connectionManager)
                .environmentObject(appDelegate.homeKitBridge)
                // A tapped homecast.cloud link — from the waiting-list email, a
                // home invitation, anywhere. The web app is the whole UI, so
                // "handling" it means pointing the WebView at that URL.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    NotificationCenter.default.post(name: .openDeepLink, object: url)
                }
                // Custom scheme, for anywhere a universal link can't reach.
                .onOpenURL { url in
                    NotificationCenter.default.post(name: .openDeepLink, object: url)
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appSettings) {
                Button("Sign Out") {
                    appDelegate.connectionManager.signOut()
                }
                .keyboardShortcut("O", modifiers: [.command, .shift])
                .disabled(!appDelegate.connectionManager.isAuthenticated)
            }
            CommandGroup(after: .toolbar) {
                Button("Reload Page") {
                    NotificationCenter.default.post(name: .reloadWebView, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Hard Refresh (Clear Cache)") {
                    NotificationCenter.default.post(name: .hardRefreshWebView, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
        #if targetEnvironment(macCatalyst)
        // The relay's engine window — see CameraEngine.swift. Opened once from
        // RootView; never shown to the user as a place to go.
        WindowGroup(id: CameraEngine.windowGroupID) {
            CameraEngineView()
        }
        .commandsRemoved()
        #endif
    }
}

// MARK: - Root View

struct RootView: View {
    #if targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
    #endif
    var body: some View {
        #if targetEnvironment(macCatalyst)
        // No minimum here: the window's own sizeRestrictions (AppDelegate,
        // 480x400) are the floor. Asking for a taller minimum than the window
        // allows made SwiftUI centre the overflow, so between 400 and 600pt of
        // window height the top of the page — header, menus — was clipped off.
        ContentView()
            .ignoresSafeArea()
            .onAppear {
                // One engine window per process, and only on a cloud-managed
                // relay. Opened from here because the UI window is what launch
                // shows; the engine outlives it.
                CameraEngine.shared.openIfWanted { openWindow(id: CameraEngine.windowGroupID) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openCameraEngine)) { _ in
                // The web app has just told us this Mac is the managed relay.
                CameraEngine.shared.openIfWanted { openWindow(id: CameraEngine.windowGroupID) }
            }
        #else
        ContentView()
            .ignoresSafeArea()
        #endif
    }
}

// MARK: - Content View

struct ContentView: View {
    @EnvironmentObject var homeKitManager: HomeKitManager
    @EnvironmentObject var connectionManager: ConnectionManager
    @EnvironmentObject var homeKitBridge: HomeKitBridge
    @State private var showModeSelector = !AppConfig.modeSelected
    #if targetEnvironment(macCatalyst)
    @State private var showRelayConnect = false
    #else
    /// iOS has no relay of its own, so Community without a relay address has
    /// nothing to talk to. This was always false on launch, so a cold start in
    /// that state fell through to the WebView, which loaded this device's own
    /// loopback server and posted GraphQL at it — and the loopback bridge is
    /// never attached on iOS, so the request queued forever behind a spinner
    /// with no way out but deleting the app.
    @State private var showRelayConnect =
        AppConfig.modeSelected && AppConfig.isCommunity && AppConfig.relayAddress == nil
    #endif
    @State private var webViewId = UUID()
    #if !targetEnvironment(macCatalyst)
    /// Watches for the phone moving between networks, so the relay can be
    /// looked for again at whichever of its addresses now works.
    @StateObject private var pathWatcher = NetworkPathWatcher()
    /// The in-flight re-check, kept so a burst of path changes collapses into
    /// one race rather than starting several.
    @State private var relayRecheck: Task<Void, Never>?
    #endif

    /// Where the WebView starts on a cold launch.
    ///
    /// Landing on /login when we already hold a keychain token costs a whole
    /// render cycle: React boots on the login route, reads the token, then
    /// client-side redirects to /portal — so the dashboard chunk only starts
    /// downloading after the login route has already mounted. Going straight
    /// to /portal skips that. A stale token still lands correctly: Dashboard
    /// bounces to /login on its own when the session doesn't check out.
    ///
    /// Community mode keeps /login — that page doubles as the first-run relay
    /// setup flow, which has nothing to do with holding a token.
    /// The web view, inside the native header's navigation controller on iOS
    /// (parob/homecast-cloud#120, made standard by #202). Catalyst never draws
    /// the bar, and the layout there is exactly what it was before this existed.
    @ViewBuilder
    private var webViewHost: some View {
        #if targetEnvironment(macCatalyst)
        WebViewContainer(url: webViewURL, authToken: AppConfig.isCommunity ? nil : connectionManager.authToken, connectionManager: connectionManager, homeKitBridge: homeKitBridge)
            .ignoresSafeArea()
            .id(webViewId)
        #else
        NativeHeaderHost {
            WebViewContainer(url: webViewURL, authToken: AppConfig.isCommunity ? nil : connectionManager.authToken, connectionManager: connectionManager, homeKitBridge: homeKitBridge)
                .ignoresSafeArea()
                .id(webViewId)
        }
        .ignoresSafeArea()
        // The status bar's light/dark follows the page while the bar is on.
        .modifier(NativeHeaderColorScheme())
        #endif
    }

    private var webViewURL: URL {
        let path = (!AppConfig.isCommunity && connectionManager.authToken != nil) ? "/portal" : "/login"
        return URL(string: "\(AppConfig.webBaseURL)\(path)")!
    }

    /// Check the relay is still where we left it, and follow it if not.
    ///
    /// The stored address is a cache. A relay that changed network or picked
    /// up a new lease is the same relay somewhere else, and without this the
    /// app kept dialling the old address forever — which looks identical to
    /// the relay being switched off, and was previously only escapable by
    /// re-entering the address by hand.
    ///
    /// This used to ask Bonjour first and overwrite the stored address with
    /// whatever it found. That was wrong twice over: it could not help at all
    /// away from home, where there is no Bonjour, and coming home would
    /// silently replace a hand-typed VPN or tunnel address with the LAN one —
    /// destroying the only address that worked from outside the house.
    ///
    /// So: confirm the current address first and change nothing if it answers.
    /// Only when it is genuinely dead do we look elsewhere, and then we try
    /// every address we know for this relay before asking Bonjour.
    private func refreshRelayAddressIfMoved() async {
        await reevaluateRelayAddress(trustCurrent: true)
    }

    /// Work out which of the relay's addresses to be using, and switch if it
    /// is not the one we are on.
    ///
    /// - Parameter trustCurrent: at launch the address we have is almost always
    ///   right, so confirming it is cheaper than racing everything and avoids
    ///   pointless churn. After the network changes underneath us that
    ///   assumption is exactly what is wrong — the LAN address can still be
    ///   *answering* on a link that no longer reaches the relay, and coming
    ///   home should hand us back the fast address rather than leaving us on a
    ///   mesh relay hop. So a path change races everything by rank instead.
    private func reevaluateRelayAddress(trustCurrent: Bool) async {
        guard AppConfig.isCommunity, let current = AppConfig.relayAddress else { return }
        guard let pairedId = AppConfig.pairedRelayInstanceId else {
            // Paired before the relay published an id, or the id was cleared.
            // Nothing can be filed under an identity we do not have, so learn
            // it from the relay itself and carry on.
            if let health = await RelayProbe.probe(current), let id = health.instanceId {
                AppConfig.pairedRelayInstanceId = id
                SavedRelayStore.remember(health)
                NSLog("[Homecast] Adopted relay id %@ from %@", id, current)
            } else {
                NSLog("[Homecast] No relay id and none offered by %@", current)
            }
            return
        }

        SavedRelayStore.migrateLegacyIfNeeded()

        // Still good? Then learn from it and leave everything alone. This is
        // also where an already-paired device picks up the addresses the relay
        // advertises — it never visits the picker again, so without this it
        // would never learn the mesh address that works away from home.
        if trustCurrent,
           let health = await RelayProbe.probe(current),
           health.instanceId == nil || health.instanceId == pairedId {
            let saved = SavedRelayStore.remember(health)
            NSLog("[Homecast] Relay confirmed at %@ — %d address(es) known",
                  current, saved?.addresses.count ?? 0)
            return
        }

        // Not answering. Everything else we hold for this relay, plus whatever
        // Bonjour can see — a relay on a new lease is at an address no store
        // has yet, and a browse is the only way to learn it.
        var candidates = (SavedRelayStore.load().first { $0.id == pairedId })?.candidateOrigins ?? []
        if trustCurrent {
            // Already known dead — do not spend a probe on it again.
            candidates.removeAll { $0 == current }
        } else if !candidates.contains(current) {
            candidates.append(current)
        }
        // Bonjour only when the LAN is a plausible answer. Off-network it is
        // five seconds of nothing, and this path runs when the user is
        // standing somewhere new and waiting.
        if trustCurrent || candidates.isEmpty,
           let found = await RelayDiscovery.locate(pairedId: pairedId) {
            candidates.insert(found, at: 0)   // freshly observed beats remembered
        }

        // No `prefer` when reconsidering: rank alone decides, which is what
        // walks us back onto the LAN when we get home.
        guard let health = await RelayProbe.pickReachable(candidates, expectedId: pairedId) else { return }

        SavedRelayStore.remember(health)
        if let wsPort = health.wsPort { AppConfig.relayWsPort = wsPort }
        guard health.origin != current else { return }   // already there; no reload

        NSLog("[Homecast] Relay moved %@ -> %@", current, health.origin)
        AppConfig.relayAddress = health.origin

        // Tell the page rather than replacing it. Recreating the WebView
        // blanked the screen and lost the user's place for what is, from where
        // they are standing, only a change of route — and it happens every time
        // they walk out of the front door. The page re-points its API calls and
        // moves its socket in place, and says so with a banner.
        let escaped = health.origin.replacingOccurrences(of: "'", with: "\\'")
        let js = "window.__homecastRelayMoved && window.__homecastRelayMoved('\(escaped)')"
        if let webView = WebViewContainer.Coordinator.liveWebView {
            webView.evaluateJavaScript(js) { _, error in
                guard error != nil else { return }
                // Too early in the boot for the handler to exist, or the page
                // is somewhere that never loaded it. A reload is ugly but it
                // is still correct, and it is better than talking to an
                // address that no longer answers.
                NSLog("[Homecast] In-place switch unavailable, reloading: %@",
                      error?.localizedDescription ?? "?")
                Log.warning("Recreating WebView: in-place relay switch unavailable",
                            category: "webview",
                            metadata: ["error": error?.localizedDescription ?? "-"])
                webViewId = UUID()
            }
        } else {
            Log.warning("Recreating WebView: relay moved with no live web view",
                        category: "webview")
            webViewId = UUID()
        }
    }

    var body: some View {
        if showModeSelector {
            ModeSelector(onSelect: { mode in
                let isCommunity = mode == .community
                UserDefaults.standard.set(true, forKey: "com.homecast.modeSelected")
                UserDefaults.standard.set(isCommunity, forKey: "com.homecast.communityMode")
                Log.info("Recreating WebView: mode selected",
                         category: "webview",
                         metadata: ["community": String(isCommunity)])
                webViewId = UUID()
                if isCommunity {
                    #if targetEnvironment(macCatalyst)
                    LocalHTTPServer.shared?.stop()
                    LocalHTTPServer.shared = nil
                    let server = LocalHTTPServer(exposure: .network)
                    server.onReady = {
                        showModeSelector = false
                    }
                    server.start()
                    LocalHTTPServer.shared = server
                    // We started the server ourselves, so `startLocalServer`
                    // will adopt it and never reach its own bridge setup.
                    (UIApplication.shared.delegate as? AppDelegate)?.ensureMQTTBridge()
                    return
                    #else
                    // iOS: start the loopback server that will host the web app,
                    // then show the native relay address input. Starting it here
                    // rather than on connect gives it the whole time the user
                    // spends typing an address to come up, so the WebView never
                    // races it.
                    if LocalHTTPServer.shared == nil {
                        let server = LocalHTTPServer(exposure: .loopback)
                        server.start()
                        LocalHTTPServer.shared = server
                    }
                    showRelayConnect = true
                    showModeSelector = false
                    return
                    #endif
                }
                showModeSelector = false
            })
        } else if showRelayConnect {
            RelayConnector(onConnect: { address in
                AppConfig.relayAddress = address
                Log.info("Recreating WebView: relay address set", category: "webview")
                webViewId = UUID()
                showRelayConnect = false
            }, onBack: {
                UserDefaults.standard.set(false, forKey: "com.homecast.modeSelected")
                UserDefaults.standard.set(false, forKey: "com.homecast.communityMode")
                showRelayConnect = false
                showModeSelector = true
            })
        } else {
            webViewHost
                .task { await refreshRelayAddressIfMoved() }
                #if !targetEnvironment(macCatalyst)
                .onAppear { pathWatcher.start() }
                .onDisappear { pathWatcher.stop(); relayRecheck?.cancel() }
                .onChange(of: pathWatcher.generation) { _ in
                    // Wi-Fi off, cellular up, a VPN connecting — each of these
                    // arrives as several changes in a second, and each would
                    // otherwise start its own race.
                    relayRecheck?.cancel()
                    relayRecheck = Task { @MainActor in
                        // Let the new path settle. NWPathMonitor reports
                        // satisfied as soon as an interface associates, which
                        // is before it can actually carry anything.
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        guard !Task.isCancelled else { return }
                        await reevaluateRelayAddress(trustCurrent: false)
                    }
                }
                #endif
                .onReceive(NotificationCenter.default.publisher(for: .environmentDidChange)) { _ in
                    if !AppConfig.modeSelected {
                        showModeSelector = true
                    } else {
                        #if !targetEnvironment(macCatalyst)
                        // Losing the relay address has to land on the picker.
                        // Reloading the WebView instead would point it at this
                        // iPhone's own loopback server, whose bridge is never
                        // attached — the exact dead end showRelayConnect exists
                        // to prevent, and the one "Change host" fell into.
                        if AppConfig.isCommunity && AppConfig.relayAddress == nil {
                            showRelayConnect = true
                            return
                        }
                        #endif
                        Log.info("Recreating WebView: host changed", category: "webview")
                        webViewId = UUID()
                    }
                }
        }
    }
}

// MARK: - Mode Selector

enum HomecastMode {
    case community
    case cloud
}

struct ModeSelector: View {
    let onSelect: (HomecastMode) -> Void
    @State private var isStarting = false

    private var logoImage: UIImage? {
        // Load from bundled web-dist (always available)
        if let path = Bundle.main.path(forResource: "web-dist/icon-192", ofType: "png"),
           let image = UIImage(contentsOfFile: path) {
            return image
        }
        // Fallback: try app icon
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last {
            return UIImage(named: name)
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            // Logo + title + buttons as one centered group
            VStack(spacing: 20) {
                VStack(spacing: 16) {
                    if let img = logoImage {
                        Image(uiImage: img)
                            .resizable()
                            .frame(width: 64, height: 64)
                            .cornerRadius(14)
                    }

                    Text("Welcome to Homecast")
                        .font(.system(size: 24, weight: .semibold))

                    Text("Choose how you'd like to connect your devices.")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }

                VStack(spacing: 12) {
                // Homecast Cloud
                Button(action: { onSelect(.cloud) }) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Homecast Cloud")
                                .font(.system(size: 15, weight: .medium))
                            Text("Reach your home from anywhere, share it, and get notifications.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                            Text("Works as soon as you sign in.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary.opacity(0.7))
                        }
                        Spacer()
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .padding(14)
                    .background(Color(.systemBackground))
                    .cornerRadius(16)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.blue.opacity(0.3), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isStarting)

                // Community (local server) — dark card mirroring website pricing style
                Button(action: {
                    isStarting = true
                    onSelect(.community)
                }) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Community")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.white)
                            #if targetEnvironment(macCatalyst)
                            Text("This Mac serves everything itself. Nothing leaves your network.")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.5))
                            Text("This Mac has to stay on, and reaching it from outside is yours to set up — a VPN or a tunnel.")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.4))
                            #else
                            Text("Needs your own Mac on this network running Homecast.")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.5))
                            Text("Only works away from home if you set up a VPN or tunnel yourself.")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.4))
                            #endif
                        }
                        Spacer()
                        if isStarting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.4))
                        }
                    }
                    .padding(14)
                    .background(Color(hue: 222/360, saturation: 0.47, brightness: 0.08))
                    .cornerRadius(16)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color(hue: 217/360, saturation: 0.32, brightness: 0.17).opacity(0.8), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isStarting)

                }
                .frame(maxWidth: 300)
            }

            Spacer(minLength: 0)

            Text("You can log out and swap between modes at any time.")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}


/// Fires whenever the network path changes.
///
/// The relay lives at a different address depending on where this phone is
/// standing, and nothing else notices when that changes: the WebView stays
/// loaded, so its requests simply start failing — "failed to control group" —
/// with no navigation error to hang a retry off.
@MainActor
final class NetworkPathWatcher: ObservableObject {
    /// Bumped on every change. The value means nothing; the change is the event.
    @Published private(set) var generation = 0
    private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.generation &+= 1 }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}

// MARK: - Relay Connector (iOS only)

struct RelayConnector: View {
    let onConnect: (String) -> Void
    let onBack: () -> Void

    // Empty, not "localhost": on a phone localhost is the phone, so the old
    // default was an address that could never work.
    @State private var address = ""
    @State private var isConnecting = false
    @State private var error = ""
    @StateObject private var discovery = RelayDiscovery()
    @State private var showUnprotectedWarning = false
    @State private var pendingOrigin: String?
    @State private var acknowledgedUnprotected = false
    /// Relays this device has connected to before. Loaded once on appear; the
    /// picker is the only thing that writes it while this view is up.
    @State private var savedRelays: [SavedRelay] = []
    /// Which saved relay we are currently racing addresses for, so its row can
    /// show a spinner instead of the whole screen locking up.
    @State private var connectingRelayId: String?
    /// How the address in the field got there. Only affects the provenance
    /// recorded against the address, but "somebody typed this" is exactly what
    /// stops a later merge treating it as disposable.
    @State private var pendingSource: AddressSource = .manual

    private var logoImage: UIImage? {
        if let path = Bundle.main.path(forResource: "web-dist/icon-192", ofType: "png"),
           let image = UIImage(contentsOfFile: path) {
            return image
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(spacing: 20) {
                VStack(spacing: 16) {
                    if let img = logoImage {
                        Image(uiImage: img)
                            .resizable()
                            .frame(width: 64, height: 64)
                            .cornerRadius(14)
                    }

                    Text("Connect to Relay")
                        .font(.system(size: 24, weight: .semibold))

                    Text("Enter the address of your Homecast relay running on your Mac.")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    savedRelaySection
                    discoverySection

                    TextField("http://192.168.1.50:5656", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isConnecting)

                    if !error.isEmpty {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                    }

                    Button(action: connect) {
                        HStack {
                            if isConnecting {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.trailing, 4)
                            }
                            Text(isConnecting ? "Connecting..." : "Connect")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }
                    .disabled(isConnecting)

                    Button(action: onBack) {
                        Text("Back")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting)
                }
                .frame(maxWidth: 300)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .onAppear {
            SavedRelayStore.migrateLegacyIfNeeded()
            savedRelays = SavedRelayStore.load()
            discovery.start()
        }
        .onDisappear { discovery.stop() }
        .alert("This relay has no password", isPresented: $showUnprotectedWarning) {
            Button("Cancel", role: .cancel) { pendingOrigin = nil }
            Button("Connect Anyway", role: .destructive) {
                acknowledgedUnprotected = true
                if let origin = pendingOrigin {
                    pendingOrigin = nil
                    onConnect(origin)
                }
            }
        } message: {
            Text("Anyone who can reach this address can control your home. "
                 + "Turn on authentication in Homecast on your Mac, under Settings.")
        }
    }

    /// Relays this device has paired with before.
    ///
    /// The point of the list is that a relay is not one address. Tapping a row
    /// races every address we hold for it — LAN, mesh, a tunnel someone typed —
    /// and connects to whichever answers, so coming home and leaving home need
    /// no action at all.
    @ViewBuilder
    private var savedRelaySection: some View {
        if !savedRelays.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("Your relays")

                ForEach(savedRelays) { relay in
                    Button {
                        connectSaved(relay)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "desktopcomputer")
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(relay.displayName)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(.primary)
                                HStack(spacing: 6) {
                                    Text(addressSummary(relay))
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                    if relay.authEnabled == false {
                                        Label("No password", systemImage: "lock.open")
                                            .font(.system(size: 11))
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                            if connectingRelayId == relay.id {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 12)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(10)
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting)
                    .contextMenu {
                        Button(role: .destructive) {
                            SavedRelayStore.forget(relay.id)
                            savedRelays = SavedRelayStore.load()
                        } label: {
                            Label("Forget this relay", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    /// "2 addresses" beats listing them: the row is about which Mac this is,
    /// and the addresses are an implementation detail until one stops working.
    private func addressSummary(_ relay: SavedRelay) -> String {
        let n = relay.addresses.count
        return n == 1 ? (URL(string: relay.addresses[0].origin)?.host ?? relay.addresses[0].origin)
                      : "\(n) addresses"
    }

    /// Race every address we hold for this relay and connect to the winner.
    private func connectSaved(_ relay: SavedRelay) {
        isConnecting = true
        connectingRelayId = relay.id
        error = ""
        Task { @MainActor in
            let health = await RelayProbe.pickReachable(
                relay.candidateOrigins,
                // Refuse a different Mac that has since been handed this
                // address — connecting would open someone else's home.
                expectedId: relay.id,
                prefer: relay.lastConnectedOrigin
            )
            isConnecting = false
            connectingRelayId = nil
            guard let health = health else {
                error = "Couldn't reach \(relay.displayName) at any of its addresses."
                return
            }
            if let wsPort = health.wsPort { AppConfig.relayWsPort = wsPort }
            AppConfig.pairedRelayInstanceId = relay.id
            SavedRelayStore.remember(health, source: .manual)
            savedRelays = SavedRelayStore.load()

            if health.authEnabled == false, !Self.isLocalHost(health.origin), !acknowledgedUnprotected {
                pendingOrigin = health.origin
                showUnprotectedWarning = true
                return
            }
            onConnect(health.origin)
        }
    }

    /// Relays found on the network, above the address field.
    ///
    /// Everything here is additive — if discovery finds nothing, is refused
    /// permission, or fails outright, the address field below is untouched and
    /// remains the way to connect. That also covers being away from home,
    /// where there is no relay to discover at all.
    @ViewBuilder
    private var discoverySection: some View {
        // `.idle` means discovery never ran — the Mac, where this app is the
        // relay rather than a client looking for one.
        if discovery.state != .idle {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    sectionLabel("On your network")
                    Spacer(minLength: 0)
                    // The spinner stands in for the button only while there is
                    // nothing to show yet: a browse that has found a relay
                    // stays open indefinitely, so spinning on `.searching`
                    // alone would spin forever.
                    if discovery.relays.isEmpty && discovery.state == .searching {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button(action: discovery.refresh) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)
                        .disabled(isConnecting)
                        .accessibilityLabel("Scan again")
                    }
                }

                ForEach(discovery.relays) { relay in
                    Button {
                        address = relay.origin
                        pendingSource = .discovered
                        if let wsPort = relay.wsPort { AppConfig.relayWsPort = wsPort }
                        // Distinct from com.homecast.relayInstanceId, which is *this* device's
                        // own advertised id. A Mac can run a relay and connect to
                        // another one, and sharing the key would rewrite its identity.
                        UserDefaults.standard.set(relay.id, forKey: "com.homecast.pairedRelayInstanceId")
                        connect()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "desktopcomputer")
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(relay.name)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(.primary)
                                HStack(spacing: 6) {
                                    Text(relay.origin)
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                    if relay.authEnabled == false {
                                        Label("No password", systemImage: "lock.open")
                                            .font(.system(size: 11))
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 12)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(10)
                    }
                    .buttonStyle(.plain)
                    .disabled(isConnecting)
                }

                if discovery.relays.isEmpty { discoveryStatus }

                sectionLabel("Or enter an address")
            }
        }
    }

    /// What to say when the list is empty. Every one of these is a state the
    /// address field below recovers from, so none of them is an error — they
    /// say what happened and point down.
    @ViewBuilder
    private var discoveryStatus: some View {
        switch discovery.state {
        case .denied:
            VStack(alignment: .leading, spacing: 6) {
                Text("Local Network access is off, so Homecast can't find relays on your network.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.system(size: 12, weight: .medium))
            }
        case .empty:
            Text("Nothing found. Check your Mac is awake with Homecast open on this network, "
                 + "then scan again — or enter its address below.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        case .failed:
            Text("Couldn't search the network. Scan again, or enter the address below.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        case .searching:
            Text("Looking for relays on your network…")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        case .idle:
            EmptyView()
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .kerning(0.5)
    }

    private func connect() {
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else {
            error = "Enter a relay address"
            return
        }
        isConnecting = true
        error = ""

        // A bare host gets http and, because plain http is the on-the-network
        // case, the local server's default port. Anything with a scheme is
        // taken as written, so https://home.example.com stays on 443.
        var typed = address.trimmingCharacters(in: .whitespaces)
        let hasScheme = typed.lowercased().hasPrefix("http://") || typed.lowercased().hasPrefix("https://")
        if !hasScheme { typed = "http://\(typed)" }

        // Set the port on the parsed URL rather than appending to the string:
        // "http://mac/dashboard" + ":5656" is not an address at all.
        guard var components = URLComponents(string: typed), components.host != nil else {
            error = "Invalid address"
            isConnecting = false
            return
        }
        if components.scheme?.lowercased() == "http", components.port == nil {
            components.port = 5656
        }

        let origin = AppConfig.normalizedRelayOrigin(components.string ?? typed)

        guard URL(string: origin)?.host != nil else {
            error = "Invalid address"
            isConnecting = false
            return
        }

        Task { @MainActor in
            // One probe implementation, shared with the address race that picks
            // between a relay's several addresses — a second copy here would be
            // the one that drifts.
            let health = await RelayProbe.probe(origin)
            self.isConnecting = false
            guard let health = health else {
                self.error = "Could not reach a Homecast relay at that address"
                return
            }
            // The relay reports its real WebSocket port; the web app would
            // otherwise have to guess it as HTTP + 1.
            if let wsPort = health.wsPort { AppConfig.relayWsPort = wsPort }
            // Pin the relay's identity, not just where it happens to live.
            // /health reports it, so this works for a hand-typed address as
            // well as a discovered one, and lets us find this relay again
            // after it changes network.
            if let instanceId = health.instanceId { AppConfig.pairedRelayInstanceId = instanceId }

            // File it, learning every address the relay just told us about.
            // This is what makes pairing on the sofa enough to work from a
            // train: /health lists the mesh address, and it lands here.
            SavedRelayStore.remember(health, source: self.pendingSource)
            self.savedRelays = SavedRelayStore.load()
            self.pendingSource = .manual

            // A relay with no password is a nuisance on your own network and a
            // genuine exposure off it, so reaching one at a public address is
            // worth stopping for.
            if health.authEnabled == false, !Self.isLocalHost(origin), !self.acknowledgedUnprotected {
                self.pendingOrigin = origin
                self.showUnprotectedWarning = true
                return
            }

            onConnect(origin)
        }
    }

    /// Whether the relay is on a network the user plausibly controls: private
    /// ranges, link-local, the CGNAT block mesh VPNs hand out, or `.local`.
    static func isLocalHost(_ origin: String) -> Bool {
        RelayProbe.isLocalHost(origin)
    }
}

// MARK: - Focusable WebView

/// Custom WKWebView that properly handles keyboard input on Mac Catalyst
class FocusableWebView: WKWebView {
    override var canBecomeFirstResponder: Bool { true }

    #if os(iOS)
    /// Shake to report.
    ///
    /// A shake is a motion event, and motion events are delivered to the first
    /// responder and then up the responder chain — so the override has to be on
    /// something in that chain. This view is it: `didMoveToWindow` below already
    /// makes it first responder, and it is a real subclass we own.
    ///
    /// It must be a real subclass. The first attempt put this on
    /// `extension UIWindow`, which compiles and does nothing — Swift cannot
    /// override a method in an extension, so `motionEnded:with:` never reached
    /// the binary and the gesture was dead in build 51. Check with
    /// `strings -a <binary> | grep -x 'motionEnded:with:'` before believing it
    /// works; the symbol being absent is the whole bug, and it is silent.
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            postShakeNotification()
        }
    }
    #endif

    #if targetEnvironment(macCatalyst)
    // On Mac, override safe area insets for full-bleed content
    override var safeAreaInsets: UIEdgeInsets { .zero }
    #endif
    // On iOS, keep real safe area insets so CSS env(safe-area-inset-*) works

    override func didMoveToWindow() {

        super.didMoveToWindow()
        if window != nil && !isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }
    }

    /// Handle Tab key to move between form fields.
    ///
    /// Return is deliberately **not** handled here. Swallowing a key means
    /// WebKit never sees it, so the page gets no `keydown` at all — and the web
    /// app is full of fields that finish on Enter (a virtual accessory's text
    /// value, search boxes, dialogs). Those worked in a browser and did nothing
    /// in this app, which is exactly the shape of a key that never arrived.
    ///
    /// Nothing is lost by letting it through: WebKit already clicks a focused
    /// button on Return and already submits a field's form, which is all the
    /// interception did, and it does it after the page has had its say.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false

        for press in presses {
            guard let key = press.key else { continue }

            if key.keyCode == .keyboardTab {
                // Tab key - move to next/previous focusable element
                // Blur first to dismiss any autofill popups and avoid WebKit warnings
                let shift = key.modifierFlags.contains(.shift)
                let js = """
                (function() {
                    var focusable = Array.from(document.querySelectorAll('input:not([disabled]), button:not([disabled]), select:not([disabled]), textarea:not([disabled]), a[href], [tabindex]:not([tabindex="-1"])'));
                    var current = document.activeElement;
                    var idx = focusable.indexOf(current);
                    var next = \(shift ? "idx - 1" : "idx + 1");
                    if (next < 0) next = focusable.length - 1;
                    if (next >= focusable.length) next = 0;
                    if (current) current.blur();
                    if (focusable[next]) setTimeout(function() { focusable[next].focus(); }, 0);
                })();
                """
                evaluateJavaScript(js, completionHandler: nil)
                handled = true
            }
        }

        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
    }
}

// MARK: - WebView

struct WebViewContainer: UIViewRepresentable {
    let url: URL
    let authToken: String?
    let connectionManager: ConnectionManager
    let homeKitBridge: HomeKitBridge

    func makeCoordinator() -> Coordinator {
        Coordinator(connectionManager: connectionManager, homeKitBridge: homeKitBridge)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()

        // Opt in to app-bound domains. This is not optional once
        // WKAppBoundDomains is in Info.plist: declaring that key puts every
        // web view that *doesn't* opt in into a restricted mode with no
        // script injection and no message handlers, which would take the
        // native bridge — HomeKit, notifications, purchases, openUrl — with
        // it. Opting in is what restores those, and it's also what lets
        // WebKit run the web app's service worker.
        //
        // The cost is that every top-level navigation must be to a domain
        // listed in Info.plist. That holds for both modes: cloud loads
        // homecast.cloud, Community loads localhost. Subresources, fetch and
        // WebSockets are unrestricted — only the top-level frame is checked.
        if #available(iOS 14.0, macCatalyst 14.0, *) {
            config.limitsNavigationsToAppBoundDomains = true
        }

        // The initial page load uses the default cache policy on purpose.
        //
        // It used to pass .reloadIgnoringLocalCacheData to keep the HTML fresh
        // after an app-web deploy. That isn't needed — index.html is served
        // `cache-control: no-cache`, so WebKit revalidates it anyway and a
        // deploy still lands — and it cost us twice: every cold start paid a
        // full document fetch before rendering, and a cache-bypassing load
        // skips the service worker entirely, which is what makes the app
        // start instantly and work offline.

        // Suppress autofill/suggestions to avoid WebKit warnings during focus changes
        if #available(iOS 16.0, macCatalyst 16.0, *) {
            let prefs = WKWebpagePreferences()
            prefs.allowsContentJavaScript = true
            #if targetEnvironment(macCatalyst)
            // Use mobile content mode so the viewport matches the actual window width
            // instead of Mac Catalyst's fixed ~960px scaled viewport.
            // This allows the web app to switch to mobile layout at small window sizes.
            prefs.preferredContentMode = .mobile
            #endif
            config.defaultWebpagePreferences = prefs
        }

        // Enable Web Inspector for debugging (remove in production)
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) {
            // isInspectable is set after WebView creation below
        }
        #endif

        // Add message handler for native bridge
        config.userContentController.add(context.coordinator, name: "homecast")

        // Feedback capture — a real screenshot and a ReplayKit recording, both
        // of which WKWebView cannot do for itself.
        //
        // Top level, deliberately. This was nested inside
        // `#if targetEnvironment(macCatalyst)` with a comment saying "iOS
        // only", so it registered on the one platform with no shake gesture
        // and was skipped on the iPhone that has one. Every postMessage from
        // the report bridge then threw — and the web layer's fallbacks hid it:
        // the screenshot quietly downgraded to DOM rasterisation, and only
        // recording, which has no fallback on a phone, surfaced as "screen
        // recording could not start".
        #if os(iOS)
        config.userContentController.add(context.coordinator.reportBridge, name: "homecastReport")
        #endif

        // Add message handler for Community mode local server bridge
        #if targetEnvironment(macCatalyst)
        if AppConfig.isCommunity {
            config.userContentController.add(context.coordinator.localNetworkBridge, name: "localServer")
        }
        #endif

        // Add message handler for the native cloud-relay WebSocket bridge.
        // Registered in both cloud and community mode — the JS adapter only
        // activates on the cloud-relay socket, and leaving the handler
        // registered means switching modes at runtime doesn't require a
        // separate wiring path.
        #if targetEnvironment(macCatalyst)
        config.userContentController.add(context.coordinator.relayWSBridge, name: "relayWs")
        #endif

        // Set platform detection flags and HomeKit bridge for the web app
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        // CFBundleVersion is the number App Store Connect and TestFlight number
        // a build by — the one "which build are you on?" is actually asking
        // for. BuildInfo.gitHash says which commit that build was cut from,
        // which is a different question; the web app printed the hash in the
        // build number's place for want of anything else.
        let appBuildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        let appBuild = BuildInfo.gitHash
        // Host metadata for the cloud relay handshake — JS can't read any of
        // this itself. The relay sends it as WebSocket query params so the
        // admin panel can tell which machine and build is serving a home.
        let osVersion = HostInfo.osVersion
        let deviceModel = HostInfo.deviceModel
        let hostName = HostInfo.hostName

        // The JS half of the HomeKit bridge, shared by every platform that has
        // HomeKit. It used to live only in the Catalyst branch; iPhone and iPad
        // need exactly the same object for Local Mode, and keeping one copy is
        // the only way the two stay identical.
        // The JS half of the report bridge. Same callback-id convention as the
        // HomeKit bridge: call() returns a promise that Swift settles by id.
        // Whether the screen can actually be recorded on THIS device, not
        // whether the platform supports it in principle. A Record button that
        // rejects the moment it is pressed is worse than no button.
        //
        // The simulator check is not belt-and-braces, it is the load-bearing
        // half: `RPScreenRecorder.isAvailable` returns **true** in the
        // Simulator (measured, 2026-08-25) and `startCapture` then fails every
        // time, so availability alone gates nothing there. `isAvailable` still
        // earns its place on a real device, where it goes false during a call
        // or another capture.
        #if targetEnvironment(simulator) || targetEnvironment(macCatalyst)
        // The Simulator reports isAvailable == true and then fails every
        // startCapture; Mac Catalyst has no ReplayKit screen capture at all.
        let canRecordScreen = false
        #elseif os(iOS)
        let canRecordScreen = RPScreenRecorder.shared().isAvailable
        #else
        let canRecordScreen = false
        #endif
        // Worth a line: when the Record button is missing, this is the reason,
        // and it is invisible from the web side. `isAvailable` goes false under
        // a Screen Time restriction on Screen Recording, during a call, and
        // while another capture holds the recorder.
        NSLog("[Report] canRecordScreen=\(canRecordScreen)")

        let reportBridgeScript = """
        window.__report_callbacks = {};
        window.__report_shake_handlers = [];
        window.isNativeCaptureCapable = true;
        window.isNativeRecordingCapable = \(canRecordScreen);
        window.homecastReport = {
            call: function(method, payload) {
                return new Promise(function(resolve, reject) {
                    var id = 'r' + Date.now() + Math.random().toString(36).slice(2);
                    window.__report_callbacks[id] = { resolve: resolve, reject: reject };
                    window.webkit.messageHandlers.homecastReport.postMessage({
                        method: method, payload: payload || {}, callbackId: id
                    });
                });
            },
            onShake: function(handler) {
                window.__report_shake_handlers.push(handler);
                return function() {
                    var i = window.__report_shake_handlers.indexOf(handler);
                    if (i >= 0) window.__report_shake_handlers.splice(i, 1);
                };
            },
            _resolve: function(id, value) {
                var cb = window.__report_callbacks[id];
                if (cb) { delete window.__report_callbacks[id]; cb.resolve(value); }
            },
            _reject: function(id, code) {
                var cb = window.__report_callbacks[id];
                if (cb) { delete window.__report_callbacks[id]; cb.reject(new Error(code)); }
            },
            _onShake: function() {
                window.__report_shake_handlers.slice().forEach(function(h) {
                    try { h(); } catch (e) { console.error('[Report] shake handler failed:', e); }
                });
            }
        };
        console.log('[Homecast] Native report bridge ready');
        """

        let homeKitBridgeScript = """
        // HomeKit bridge setup
        window.__homekit_callbacks = {};
        window.__homekit_event_handlers = [];

        window.__homekit_callback = function(payload) {
            var callbackId = payload.callbackId;
            var callback = window.__homekit_callbacks[callbackId];
            if (callback) {
                delete window.__homekit_callbacks[callbackId];
                if (payload.success) {
                    callback.resolve(payload.data);
                } else {
                    callback.reject(payload.error);
                }
            }
        };

        window.__homekit_event = function(payload) {
            window.__homekit_event_handlers.forEach(function(handler) {
                try {
                    handler(payload);
                } catch (e) {
                    console.error('[HomeKit Bridge] Event handler error:', e);
                }
            });
        };

        window.homekit = {
            _callbackIdCounter: 0,
            _generateCallbackId: function() {
                return 'hk_' + (++this._callbackIdCounter) + '_' + Date.now();
            },
            call: function(method, payload) {
                var self = this;
                return new Promise(function(resolve, reject) {
                    var callbackId = self._generateCallbackId();
                    window.__homekit_callbacks[callbackId] = { resolve: resolve, reject: reject };
                    webkit.messageHandlers.homecast.postMessage({
                        action: 'homekit',
                        method: method,
                        payload: payload || {},
                        callbackId: callbackId
                    });
                });
            },
            onEvent: function(handler) {
                window.__homekit_event_handlers.push(handler);
                return function() {
                    var idx = window.__homekit_event_handlers.indexOf(handler);
                    if (idx >= 0) window.__homekit_event_handlers.splice(idx, 1);
                };
            }
        };

        console.log('[Homecast] HomeKit bridge ready');
        """

        #if targetEnvironment(macCatalyst)
        let platformScript = """
        window.isHomecastApp = true;
        window.isHomecastMacApp = true;
        // "can BE the relay" — drives relay claim, relay duties, the relay
        // status badge and the Settings relay pane. Mac only, deliberately.
        window.isHomeKitRelayCapable = true;
        // "can serve HomeKit from this device" — the Local Mode capability.
        // Both flags are true here; on iPhone only the second one is.
        window.isHomeKitLocalCapable = true;
        window.homecastAppVersion = "\(appVersion)";
        window.homecastAppBuildNumber = "\(appBuildNumber)";
        window.homecastAppBuild = "\(appBuild)";
        window.homecastOSVersion = "\(osVersion)";
        window.homecastDeviceModel = "\(deviceModel)";
        window.homecastHostName = "\(hostName)";
        window.homecastPlatform = "macos";
        // This Mac runs the camera engine window (cloud-managed relay only —
        // see AppConfig.cameraEngineEnabled). Whether it can capture is asked
        // live via camera.capabilities.
        window.homecastCameraEngine = \(AppConfig.cameraEngineEnabled ? "true" : "false");

        console.log('[Homecast] Mac app detected - HomeKit relay capable');

        \(homeKitBridgeScript)

        // ── Native relay WebSocket bridge ────────────────────────────────
        // The web app's ServerWebSocket can use window.NativeRelayWebSocket
        // as a drop-in replacement for `new WebSocket(url)` when
        // window.homecastNativeRelayWs === true.
        window.homecastNativeRelayWs = true;
        window.homecastNativeRelayWsBackpressure = true;
        window.__relay_ws_sockets = {};
        window.__relay_ws_event = function(payload) {
            try {
                var sock = window.__relay_ws_sockets[payload.socketId];
                if (!sock) return;
                switch (payload.type) {
                    case 'sent':
                        if (sock._onSent) sock._onSent(payload.bytes);
                        break;
                    case 'open':
                        sock._onOpen();
                        break;
                    case 'message':
                        sock._onMessage(payload.data);
                        break;
                    case 'error':
                        sock._onError(payload.message);
                        break;
                    case 'close':
                        sock._onClose(payload.code, payload.reason, payload.wasClean);
                        break;
                }
            } catch (e) {
                console.error('[RelayWS] event dispatch failed:', e);
            }
        };
        console.log('[Homecast] Native relay WebSocket bridge ready');
        """
        #else
        let platformScript = """
        window.isHomecastApp = true;
        window.isHomecastIOSApp = true;
        // NOT isHomeKitRelayCapable: an iPhone must never claim relay duty or
        // suppress the genuine relay-offline warning. It can serve its own
        // HomeKit, which is a different and smaller claim.
        window.isHomeKitLocalCapable = true;
        window.homecastAppVersion = "\(appVersion)";
        window.homecastAppBuildNumber = "\(appBuildNumber)";
        window.homecastAppBuild = "\(appBuild)";
        window.homecastOSVersion = "\(osVersion)";
        window.homecastDeviceModel = "\(deviceModel)";
        window.homecastHostName = "\(hostName)";
        window.homecastPlatform = "ios";
        // Native top chrome. `Available` says this build can draw it at all —
        // the web app needs that to know whether to trust `Enabled` and hide
        // its own header row — and `Enabled` says whether it is drawing it
        // right now (always true on this build; there is no opt-out). An
        // older build sets neither, so the web app reads both as absent and
        // keeps its own header.
        window.homecastNativeHeaderAvailable = true;
        window.homecastNativeHeaderEnabled = \(AppConfig.nativeHeaderPreview ? "true" : "false");
        // This build's bar draws Agent's own button when the page asks
        // (`showAgent`). The page reads this before taking Agent out of its
        // ⋯ menu; a build without it keeps the menu row.
        window.homecastNativeHeaderAgent = true;

        console.log('[Homecast] iOS app detected - HomeKit local capable');

        \(homeKitBridgeScript)
        \(reportBridgeScript)
        """
        #endif
        config.userContentController.addUserScript(WKUserScript(
            source: platformScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        // Loading the cloud UI from a local dev server (see
        // `AppConfig.devWebOrigin`). The web app decides Community-vs-Cloud from
        // its hostname, and localhost reads as Community — so tell it otherwise
        // before any of its modules run. Debug builds only; `devWebOrigin` is
        // nil everywhere else and this adds nothing.
        if let dev = AppConfig.devWebOrigin {
            NSLog("[Homecast] DEV: loading web app from %@ in cloud mode", dev)
            config.userContentController.addUserScript(WKUserScript(
                source: "window.__HOMECAST_FORCE_CLOUD__ = true; console.log('[Homecast] DEV web origin: \(dev)');",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }

        // Native purchase bridge — App Store builds only. Signals the React app
        // to route Plan/Cloud upgrade flows through StoreKit instead of Stripe.
        let purchaseBootstrap = """
        window.isHomecastNativePurchaseAvailable = true;
        console.log('[Homecast] Native purchase bridge available');
        """
        config.userContentController.addUserScript(WKUserScript(
            source: purchaseBootstrap,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        // iOS community mode: inject client state so web app knows it's connected to a relay.
        //
        // The mode and address are now load-bearing rather than informational.
        // The page used to be served *by* the relay, so config.ts's "API is on
        // the same origin" branch happened to be right. Now the page comes
        // from this device's own loopback server, so the relay has to be named
        // explicitly — otherwise resolveApiBase() falls through to its local
        // dev fallback and the app talks to nothing.
        #if !targetEnvironment(macCatalyst)
        if AppConfig.isCommunity, let addr = AppConfig.relayAddress {
            // Hand over the WebSocket port we learned from /health, so the web
            // app uses the relay's real port instead of assuming HTTP + 1.
            let wsPortLine = AppConfig.relayWsPort.map {
                "localStorage.setItem('homecast-relay-ws-port', '\($0)');"
            } ?? ""
            let communityScript = """
            window.__HOMECAST_COMMUNITY__ = true;
            (function () {
              var send = function (level, args) {
                try {
                  var text = Array.prototype.map.call(args, function (a) {
                    if (a instanceof Error) return (a.message || String(a)) + " " + (a.stack || "");
                    if (typeof a === "object") { try { return JSON.stringify(a); } catch (e) { return String(a); } }
                    return String(a);
                  }).join(" ").slice(0, 900);
                  webkit.messageHandlers.homecast.postMessage({ action: "log", level: level, text: text });
                } catch (e) {}
              };
              var realError = console.error, realWarn = console.warn;
              console.error = function () { send("error", arguments); realError.apply(console, arguments); };
              console.warn = function () { send("warn", arguments); realWarn.apply(console, arguments); };
              window.addEventListener("unhandledrejection", function (ev) {
                send("rejection", [ev.reason && (ev.reason.message || ev.reason)]);
              });
              window.addEventListener("error", function (ev) {
                send("exception", [ev.message, ev.filename + ":" + ev.lineno]);
              });
            })();
            // The authority for "which relay". This web app is served from
            // this device's own loopback server, so without it the app falls
            // back to same-origin and the phone talks to itself — a loopback
            // server with no bridge, where every request hangs and the relay
            // looks unreachable while being perfectly healthy. A global cannot
            // be cleared by page code the way the localStorage keys below can.
            window.__HOMECAST_RELAY_ORIGIN__ = '\(addr)';
            localStorage.setItem('cookie-consent', 'granted');
            localStorage.setItem('homecast-mode', 'client');
            localStorage.setItem('homecast-relay-address', '\(addr)');
            \(wsPortLine)
            console.log('[Homecast] iOS community client — relay: \(addr)');
            """
            config.userContentController.addUserScript(WKUserScript(
                source: communityScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }
        #endif

        // Inject local server bridge globals (Community mode only)
        #if targetEnvironment(macCatalyst)
        if AppConfig.isCommunity {
            let localServerScript = """
            // Local server bridge — receives requests from external WebSocket clients
            // and sends responses/broadcasts back via Swift
            window.__localserver_request = function(clientId, messageJson) {
                try {
                    var msg = JSON.parse(messageJson);
                    if (window.__localserver_handler) {
                        window.__localserver_handler(clientId, msg);
                    } else {
                        console.warn('[LocalServer] No handler registered yet');
                    }
                } catch (e) {
                    console.error('[LocalServer] Failed to parse message:', e);
                }
            };

            window.__localserver_disconnect = function(clientId) {
                if (window.__localserver_disconnect_handler) {
                    window.__localserver_disconnect_handler(clientId);
                }
            };

            // Helper to send a response to a specific client
            window.__localserver_respond = function(clientId, message) {
                webkit.messageHandlers.localServer.postMessage({
                    action: 'response',
                    clientId: clientId,
                    message: typeof message === 'string' ? message : JSON.stringify(message)
                });
            };

            // Helper to broadcast a message to all clients, or only to those listed
            window.__localserver_broadcast = function(message, clientIds) {
                webkit.messageHandlers.localServer.postMessage({
                    action: 'broadcast',
                    message: typeof message === 'string' ? message : JSON.stringify(message),
                    clientIds: Array.isArray(clientIds) ? clientIds : null
                });
            };

            // Helper to handle GraphQL requests forwarded from Swift
            window.__localserver_graphql = function(clientId, bodyJson, authorization) {
                try {
                    var request = JSON.parse(bodyJson);
                    if (authorization) request.authorization = authorization;
                    if (window.__localserver_graphql_handler) {
                        window.__localserver_graphql_handler(clientId, request);
                    } else {
                        // Handler not registered yet — retry until web app finishes loading
                        var retries = 0;
                        var retry = function() {
                            if (window.__localserver_graphql_handler) {
                                window.__localserver_graphql_handler(clientId, request);
                            } else if (retries++ < 20) {
                                setTimeout(retry, 250);
                            } else {
                                webkit.messageHandlers.localServer.postMessage({
                                    action: 'graphqlResponse',
                                    clientId: clientId,
                                    response: JSON.stringify({data: null, errors: [{message: 'Handler not ready after 5s'}]})
                                });
                            }
                        };
                        setTimeout(retry, 250);
                    }
                } catch (e) {
                    webkit.messageHandlers.localServer.postMessage({
                        action: 'graphqlResponse',
                        clientId: clientId,
                        response: JSON.stringify({data: null, errors: [{message: e.message}]})
                    });
                }
            };

            // Helper to handle HTTP requests (REST, MCP, OAuth) forwarded from Swift
            window.__localserver_http = function(clientId, requestJson) {
                try {
                    var request = JSON.parse(requestJson);
                    if (window.__localserver_http_handler) {
                        window.__localserver_http_handler(clientId, request);
                    } else {
                        var retries = 0;
                        var retry = function() {
                            if (window.__localserver_http_handler) {
                                window.__localserver_http_handler(clientId, request);
                            } else if (retries++ < 20) {
                                setTimeout(retry, 250);
                            } else {
                                webkit.messageHandlers.localServer.postMessage({
                                    action: 'httpResponse',
                                    clientId: clientId,
                                    response: JSON.stringify({error: 'HTTP handler not ready after 5s'})
                                });
                            }
                        };
                        setTimeout(retry, 250);
                    }
                } catch (e) {
                    webkit.messageHandlers.localServer.postMessage({
                        action: 'httpResponse',
                        clientId: clientId,
                        response: JSON.stringify({error: e.message})
                    });
                }
            };

            console.log('[Homecast] Local server bridge ready');
            """
            config.userContentController.addUserScript(WKUserScript(
                source: localServerScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        #endif

        // Sync auth state with WebView at document start
        if let token = authToken {
            // Logged in - inject token
            let tokenScript = "localStorage.setItem('homekit-token', '\(token)'); console.log('[Homecast] Token pre-injected');"
            let script = WKUserScript(
                source: tokenScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(script)
        } else {
            // Not logged in - clear any stale token in WebView
            let clearScript = "localStorage.removeItem('homekit-token'); console.log('[Homecast] Token cleared - not logged in');"
            let script = WKUserScript(
                source: clearScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(script)
        }

        // Watch for dark/light background changes and sync the WebView background
        // color so CSS backdrop-blur doesn't pick up white at viewport edges.
        // Observes the root div's class for 'bg-black' (set by MainLayout when
        // there's a dark background image). Runs on Mac AND iOS: on iOS the
        // webview backdrop shows through at the safe areas (landscape notch),
        // and without this it stayed hardcoded black in light mode.
        config.userContentController.addUserScript(WKUserScript(source: """
        (function() {
            var last = null, pending = false;
            function check() {
                var isDark = !!document.querySelector('.bg-black');
                if (isDark !== last) {
                    last = isDark;
                    window.webkit.messageHandlers.homecast.postMessage({ action: 'backgroundDark', isDark: isDark });
                }
            }
            new MutationObserver(function() {
                if (!pending) {
                    pending = true;
                    requestAnimationFrame(function() { pending = false; check(); });
                }
            }).observe(document.body || document.documentElement, {
                childList: true, subtree: true, attributes: true, attributeFilter: ['class']
            });
            check();
        })();
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))

        // iOS text selection prevention is handled by CSS (html.ios-app in index.css
        // sets user-select:none and -webkit-touch-callout:none). Do NOT use
        // isTextInteractionEnabled=false — it suppresses the CSS :active pseudo-class,
        // preventing touch press feedback on buttons and menu items.

        // Use a reasonable initial frame to avoid CoreGraphics NaN errors
        let webView = FocusableWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100), configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.authToken = authToken
        context.coordinator.webView = webView
        Coordinator.liveWebView = webView
        Log.info("WebView created", category: "webview")
        // Watch for the connected-but-not-executing state; see the watchdog.
        context.coordinator.beginLivenessWatch()

        // Enable Safari Web Inspector for debugging
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) {
            webView.isInspectable = true
        }
        #endif

        // Attach the HomeKit bridge on every platform that has HomeKit: the Mac
        // uses it to serve as the relay, iPhone/iPad for Local Mode.
        homeKitBridge.attach(webView: webView)

        #if os(iOS)
        context.coordinator.reportBridge.webView = webView
        context.coordinator.reportBridge.observeShakes()
        #endif

        #if targetEnvironment(macCatalyst)
        // Attach native relay WebSocket bridge
        context.coordinator.relayWSBridge.attach(webView: webView)

        // Attach local network bridge for Community mode (external WebSocket clients)
        // Bridge attachment for Community mode happens in didFinish navigation delegate
        #endif

        // Attach StoreKit purchase bridge (Mac Catalyst + iOS — App Store builds)
        if #available(iOS 15.0, macCatalyst 15.0, *) {
            PurchaseBridge.shared.attach(webView: webView)
        }

        #if targetEnvironment(macCatalyst)
        // Observe WebView frame changes to sync actual window width to JavaScript.
        // Mac Catalyst scales the CSS viewport, so window.innerWidth doesn't match
        // the real window frame. We post the UIKit frame width so the web app can
        // switch to mobile layout at small window sizes.
        context.coordinator.startFrameObserver(for: webView)

        // On Mac, disable content inset adjustment for full-bleed layout
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // The page draws its own header. UIKit's top edge effect otherwise
        // leaves a tinted strip and hairline behind the Mac window buttons.
        if #available(macCatalyst 26.0, *) {
            webView.scrollView.topEdgeEffect.isHidden = true
        }
        webView.scrollView.bounces = false
        // Disable pinch-to-zoom — the web app handles its own layout
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        // Allow the web app to control the background color behind the page
        // via the "backgroundDark" bridge message. Default black since most
        // users have dark backgrounds.
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        #else
        // On iOS, set mobile user agent so website renders mobile layout
        let iOSVersion = UIDevice.current.systemVersion
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS \(iOSVersion.replacingOccurrences(of: ".", with: "_")) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(iOSVersion) Mobile/15E148 Safari/604.1"
        // Disable automatic content inset adjustment — CSS env(safe-area-inset-*) handles safe areas.
        // With the native header, the opposite: the navigation bar insets the
        // content and the page scrolls under it (see syncNativeHeader).
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = AppConfig.nativeHeaderPreview
        // Disable pinch-to-zoom
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        // Transparent background so the web app controls the color
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        #endif

        NSLog("[Homecast] Loading URL: %@", url.absoluteString)
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let oldToken = context.coordinator.authToken

        if oldToken != authToken {
            if let token = authToken {
                // Token appeared - check if this was from WebView login or keychain restore
                if context.coordinator.webViewInitiatedLogin {
                    // WebView initiated - frontend already has token and is navigating
                    print("[WebView] Token synced (WebView-initiated login)")
                    context.coordinator.webViewInitiatedLogin = false
                } else {
                    // Keychain restore - inject token and notify frontend via storage event
                    let js = """
                    localStorage.setItem('homekit-token', '\(token)');
                    console.log('[Homecast] Token restored from keychain');
                    window.dispatchEvent(new StorageEvent('storage', { key: 'homekit-token', newValue: '\(token)' }));
                    """
                    webView.evaluateJavaScript(js, completionHandler: nil)
                    print("[WebView] Token injected from keychain restore")
                }
            } else {
                // Token was cleared (sign out)
                if context.coordinator.webViewInitiatedLogout {
                    // WebView initiated - frontend already cleared and is navigating
                    print("[WebView] Token cleared (WebView-initiated logout)")
                    context.coordinator.webViewInitiatedLogout = false
                } else {
                    // Mac app sign out - clear localStorage and reload to login
                    let js = """
                    localStorage.removeItem('homekit-token');
                    console.log('[Homecast] Signed out from Mac app');
                    """
                    let loginURL = "\(AppConfig.webBaseURL)/login"
                    webView.evaluateJavaScript(js) { [weak webView] _, _ in
                        // Force load login page after clearing token
                        if let url = URL(string: loginURL) {
                            webView?.load(URLRequest(url: url))
                        }
                    }
                    print("[WebView] Loading login page (Mac-initiated sign out)")
                }
            }
        }
        context.coordinator.authToken = authToken
    }

    /// SwiftUI is discarding this container — `.id(webViewId)` changed, or the
    /// view left the hierarchy.
    ///
    /// The coordinator's `deinit` already invalidates its timers once ARC gets
    /// there; this exists so the teardown is *visible* and its timing is
    /// deterministic. A WebView that was thrown away and never replaced looks
    /// exactly like a hung one from the outside, and neither left a trace.
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        Log.info("WebView container dismantled",
                 category: "webview",
                 metadata: ["url": uiView.url?.absoluteString ?? "-"])
        coordinator.tearDown()
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var authToken: String?
        weak var webView: WKWebView?
        /// The WebView currently on screen.
        ///
        /// ContentView is a struct with no route to its own coordinator, and
        /// it needs one to tell the page the relay moved instead of throwing
        /// the page away. Weak, and only ever read on the main thread.
        static weak var liveWebView: WKWebView?
        let connectionManager: ConnectionManager
        private let homeKitBridge: HomeKitBridge
        private var reloadTimer: Timer?
        private var networkMonitor: NWPathMonitor?
        private var pendingReloadURL: URL?
        private var isShowingErrorPage = false

        // Community mode: bridge for external WebSocket clients
        let localNetworkBridge = LocalNetworkBridge()

        // Cloud mode: native WebSocket client that replaces the browser
        // WebSocket inside the WKWebView for the api.homecast.cloud relay
        // connection. Gives us real WS ping/pong, NWPathMonitor-driven
        // teardown, and lifecycle events shipped through LogShipper.
        #if targetEnvironment(macCatalyst)
        let relayWSBridge = RelayWebSocketBridge()
        #endif

        #if os(iOS)
        // Shake-to-report capture (screenshot + ReplayKit).
        let reportBridge = ReportBridge()
        #endif

        // Track whether auth changes were initiated by WebView (vs Mac app)
        var webViewInitiatedLogin = false
        // When true, the "backgroundDark" fallback (black/white) is suppressed
        // because Dashboard is sending the precise "backgroundColor" hex color.
        private var hasExplicitBackgroundColor = false
        var webViewInitiatedLogout = false
        private var frameObservation: NSKeyValueObservation?
        private var lastReportedWidth: Int = 0

        init(connectionManager: ConnectionManager, homeKitBridge: HomeKitBridge) {
            self.connectionManager = connectionManager
            self.homeKitBridge = homeKitBridge
            super.init()

            // Listen for reload notification
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleReload),
                name: .reloadWebView,
                object: nil
            )

            // Listen for hard refresh notification
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleHardRefresh),
                name: .hardRefreshWebView,
                object: nil
            )

            // Listen for environment change (staging <-> production)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleEnvironmentChange),
                name: .environmentDidChange,
                object: nil
            )

            // Listen for a tapped universal link
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDeepLink(_:)),
                name: .openDeepLink,
                object: nil
            )

            // Auto-reload WebView every 24 hours
            self.reloadTimer = Timer.scheduledTimer(
                withTimeInterval: 24 * 60 * 60,
                repeats: true
            ) { [weak self] _ in
                self?.handleAutoReload()
            }
        }

        /// Stop everything this coordinator owns, at a known moment.
        func tearDown() {
            stopLivenessWatchdog()
            reloadTimer?.invalidate()
            reloadTimer = nil
            stallTimer?.invalidate()
            stallTimer = nil
            stopNetworkMonitor()
            // The WebView this bridge served is going away. Without this the
            // bridge, its URLSession (which retains it as delegate) and any
            // socket the page did not close outlive it — and the cloud keeps
            // seeing a relay whose events now go nowhere.
            //
            // Mac only, like the bridge itself: the native relay socket
            // exists to serve relay duty, and only the Mac is ever the relay.
            #if targetEnvironment(macCatalyst)
            relayWSBridge.shutdown()
            #endif
        }

        deinit {
            reloadTimer?.invalidate()
            livenessTimer?.invalidate()
            stallTimer?.invalidate()
            networkMonitor?.cancel()
        }

        /// The first path segment of every screen the app itself owns.
        ///
        /// Everything else on our hosts is the website: the landing page, the
        /// pricing table, the legal copy. The AASA claims the bare root because
        /// that is what our emails link to — and the bare root serves the
        /// marketing site, so a tap on Safari's "Open in the Homecast app"
        /// banner used to hand the WebView our own advertising.
        ///
        /// Kept in step with the web app's route table by
        /// app-web/src/lib/__tests__/deep-link-paths.test.ts.
        private static let appPathSegments: Set<String> = [
            "portal", "login", "signup", "verify-email", "forgot-password",
            "reset-password", "subscribe", "oauth", "analytics", "history",
            "diagnostics", "mqtt", "s", "delete-account",
            // The doormat the AASA claims. Letting it through keeps its ?to=
            // intact; collapsing it here would send every emailed link to the
            // dashboard regardless of where it asked to go.
            "open",
        ]

        /// Does this path lead to a screen of the app, rather than the website?
        private static func isAppPath(_ path: String) -> Bool {
            guard let first = path.split(separator: "/").first else { return false }
            return appPathSegments.contains(first.lowercased())
        }

        /// Point the WebView at a link the user tapped outside the app.
        ///
        /// Only ever our own hosts: the AASA already restricts which paths reach
        /// us, but a custom scheme has no such gate, and a WebView that will load
        /// whatever a URL tells it to is somebody else's phishing page waiting to
        /// happen. Anything else is handed back to the system.
        ///
        /// And only ever our own *screens*: a host we trust is not the same as a
        /// page the app should be showing.
        @objc private func handleDeepLink(_ note: Notification) {
            guard let url = note.object as? URL else { return }

            let allowedHosts: Set<String> = [
                "homecast.cloud", "www.homecast.cloud", "staging.homecast.cloud",
            ]

            var components: URLComponents
            if let host = url.host?.lowercased(), allowedHosts.contains(host) {
                guard let parsed = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
                components = parsed
            } else if url.scheme?.lowercased() == "homecast" {
                // homecast://portal/... — rebuild it against the current
                // environment rather than trusting anything in the URL's host.
                //
                // A custom-scheme URL has no real host to trust anyway: this
                // parses as host "portal", path "/admin". Stitching the two back
                // together is what makes it one path again — without it,
                // homecast://portal/admin asked for /admin.
                components = URLComponents()
                components.scheme = "https"
                components.host = AppConfig.isStaging ? "staging.homecast.cloud" : "homecast.cloud"
                var segments = url.path.split(separator: "/").map(String.init)
                if let first = url.host, !first.isEmpty { segments.insert(first, at: 0) }
                components.path = "/" + segments.joined(separator: "/")
                components.query = url.query
                components.fragment = url.fragment
            } else {
                print("[DeepLink] Ignoring link to an unexpected host: \(url.absoluteString)")
                return
            }

            // Both branches arrive here, so the rule is applied exactly once and
            // a custom-scheme URL cannot smuggle in a page a universal link
            // could not. Only the path moves: the query is the whole reason the
            // link was tapped — ?enrollment=, ?home=, ?checkout= are all read by
            // the dashboard — and an empty path is a link to the root, which is
            // the marketing page, i.e. exactly the case being fixed.
            if !Self.isAppPath(components.path) {
                print("[DeepLink] \(components.path.isEmpty ? "/" : components.path) is not a screen of the app — opening /portal")
                components.path = "/portal"
            }

            guard let target = components.url else { return }
            print("[DeepLink] Opening \(target.absoluteString)")
            DispatchQueue.main.async { [weak self] in
                self?.webView?.load(URLRequest(url: target))
            }
        }

        private func handleAutoReload() {
            print("[WebView] Auto-reloading (24h timer)")
            DispatchQueue.main.async { [weak self] in
                self?.webView?.reloadFromOrigin()
            }
        }

        /// Observe the WKWebView's bounds and post the actual UIKit width to JavaScript.
        /// Mac Catalyst scales the CSS viewport, so window.innerWidth doesn't reflect
        /// the real frame width. This lets the web app switch to mobile layout.
        func startFrameObserver(for webView: WKWebView) {
            frameObservation = webView.observe(\.bounds, options: [.new, .initial]) { [weak self] wv, _ in
                let width = Int(wv.bounds.width)
                guard width != self?.lastReportedWidth, width > 0 else { return }
                self?.lastReportedWidth = width
                let js = "window.__nativeWidth = \(width); console.log('[Homecast] nativeWidth=' + \(width) + ' innerWidth=' + window.innerWidth); window.dispatchEvent(new Event('nativeResize'))"
                wv.evaluateJavaScript(js, completionHandler: nil)
                print("[Homecast] Frame width: \(width)pt")
            }
        }

        // MARK: - Main-thread stall detector

        /// A main-thread timer fires late by exactly as long as the thread was
        /// blocked. That is the cheapest way to measure the one thing we cannot
        /// see from the server: whether the app's main thread — which is what
        /// hands the WebView each request — was unavailable.
        ///
        /// Recorded here so the next occurrence of the stuck-relay fault arrives
        /// with its cause attached, rather than being inferred from the outside
        /// as it was the first time.
        private static let stallTickSeconds: TimeInterval = 1.0
        /// Lateness worth reporting. Below this is ordinary scheduling jitter.
        private static let stallReportThreshold: TimeInterval = 3.0
        private var stallTimer: Timer?
        /// Time awake, not the time of day: a Mac back from a night's sleep has
        /// not stalled for the night.
        private var lastStallTick: TimeInterval?
        private(set) var worstStallSeconds: TimeInterval = 0
        private var lastStallAt: Date?
        private var lastStallDuration: TimeInterval = 0
        private var lastStallReportAt = Date.distantPast
        /// At most one stall warning per this interval.
        private static let stallReportIntervalSeconds: TimeInterval = 60

        /// How badly the main thread stalled inside the last liveness window.
        /// Used to tell "the page is stuck" apart from "the main thread was busy",
        /// which look identical from the probe's point of view.
        private func recentStallSeconds() -> TimeInterval {
            guard let at = lastStallAt,
                  Date().timeIntervalSince(at) <= Coordinator.livenessTimeoutSeconds * 2 else { return 0 }
            return lastStallDuration
        }

        private func startStallDetector() {
            lastStallTick = ProcessInfo.processInfo.systemUptime
            stallTimer?.invalidate()
            stallTimer = Timer.scheduledTimer(withTimeInterval: Coordinator.stallTickSeconds,
                                              repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let now = Date()
                let awake = ProcessInfo.processInfo.systemUptime
                defer { self.lastStallTick = awake }
                guard let last = self.lastStallTick else { return }

                let late = awake - last - Coordinator.stallTickSeconds
                guard late >= Coordinator.stallReportThreshold else { return }

                self.worstStallSeconds = max(self.worstStallSeconds, late)
                self.lastStallAt = now
                self.lastStallDuration = late

                // Rate limited: a main thread stalling constantly would otherwise
                // ship a warning per second, which costs money and makes the very
                // problem it is reporting worse.
                if now.timeIntervalSince(self.lastStallReportAt) >= Coordinator.stallReportIntervalSeconds {
                    self.lastStallReportAt = now
                    Log.warning("Main thread stalled",
                                category: "watchdog",
                                metadata: ["seconds": String(format: "%.1f", late),
                                           "worstSeconds": String(format: "%.1f", self.worstStallSeconds)])
                }
            }
        }

        // MARK: - WebView liveness watchdog

        /// Seconds without a JS reply before the WebView is considered stuck.
        private static let livenessTimeoutSeconds: TimeInterval = 25
        /// How often to ask.
        private static let livenessIntervalSeconds: TimeInterval = 20
        private var livenessTimer: Timer?
        private var livenessOutstandingSince: Date?
        private var livenessReloads = 0
        /// Reloads in a row before we stop trying. Past this the page is not
        /// coming back and looping only guarantees nothing ever runs.
        private static let maxConsecutiveReloads = 3

        /// A native call outstanding this long means the bridge has stopped
        /// answering, not that a device is slow.
        ///
        /// Comfortably past everything with a real ceiling: Swift bounds a
        /// characteristic write at 10s, the web app bounds any bridge call at
        /// 20s, and the cloud gives up on a request at 30s. Anything still in
        /// flight past 45s is not late, it is gone.
        private static let bridgeWedgeSeconds: TimeInterval = 45
        private var bridgeReloads = 0
        /// Set once we stop reloading for a wedged bridge, so the give-up notice
        /// is logged once rather than every tick.
        private var bridgeGaveUp = false

        /// Consecutive liveness checks skipped because the main thread was
        /// stalled. Deferring is meant to ride out a momentary stall.
        private var stallDeferrals = 0
        private static let maxStallDeferrals = 3

        /// Watch for the state where the relay is connected but not working.
        ///
        /// The relay's cloud WebSocket is handled natively, so the socket stays up
        /// and heartbeats keep flowing regardless of what has gone wrong above it.
        /// The server therefore sees a healthy relay while every request it
        /// forwards times out — observed in production for minutes at a stretch,
        /// with reads and writes failing alike.
        ///
        /// There are two ways to reach that state and they need different tests:
        ///
        /// - **The page stopped executing.** Ask it a question only a running page
        ///   can answer (`evaluateJavaScript`), and reload when it stops answering.
        ///
        /// - **The page is fine but the bridge beneath it stopped answering.** The
        ///   JS probe cannot see this — it comes back instantly, because JavaScript
        ///   is not what broke. The 2026-08-09 occurrence was this one: pure-JS
        ///   actions replied in 32ms for the whole twelve-minute outage while every
        ///   HomeKit-backed action timed out. So also ask `BridgeLoad` how long its
        ///   oldest native call has been outstanding.
        ///
        /// Reloading is the cure for both, and it works remotely too — `app.reload`
        /// cleared the bridge fault twice in production, answering in ~32ms and
        /// restoring service about three seconds later.
        func beginLivenessWatch() {
            startLivenessWatchdog()
            startStallDetector()
        }

        /// Everything we know about why the page might be stuck, for the report.
        private func bridgeAndStallMetadata() -> [String: String] {
            var meta = BridgeLoad.shared.snapshot()
            meta["reloads"] = String(livenessReloads)
            meta["worstMainThreadStallSeconds"] = String(format: "%.1f", worstStallSeconds)
            meta["recentMainThreadStallSeconds"] = String(format: "%.1f", recentStallSeconds())
            return meta
        }

        private func startLivenessWatchdog() {
            livenessTimer?.invalidate()
            livenessTimer = Timer.scheduledTimer(withTimeInterval: Coordinator.livenessIntervalSeconds,
                                                 repeats: true) { [weak self] _ in
                self?.checkWebViewLiveness()
            }
        }

        private func stopLivenessWatchdog() {
            livenessTimer?.invalidate()
            livenessTimer = nil
            livenessOutstandingSince = nil
        }

        private func checkWebViewLiveness() {
            // A nil reference here is not "nothing to do". `webView` is weak,
            // so this is exactly what a deallocated WebView looks like from in
            // here — SwiftUI rebuilt the container (`.id(webViewId)`) and this
            // is the outgoing coordinator. Returning silently is how a blank
            // screen survives indefinitely: the timer keeps firing, nothing is
            // ever probed, nothing is ever reloaded, and nothing is ever
            // logged. Observed 2026-08-24: a grey screen with zero probes and
            // zero watchdog output, which is unreadable from the outside.
            guard let webView = webView else {
                livenessOutstandingSince = nil
                if Coordinator.liveWebView == nil {
                    Log.error("WebView watchdog stopping: no live web view to probe",
                              category: "watchdog")
                } else {
                    Log.info("WebView watchdog stopping: this coordinator's web view was replaced",
                             category: "watchdog")
                }
                stopLivenessWatchdog()
                return
            }

            // Check the bridge before the page. The page can be executing
            // perfectly while the native bridge underneath it has stopped
            // answering — observed in production, with pure-JS actions replying
            // in 32ms while every HomeKit-backed one timed out for twelve
            // minutes. The JS probe below is blind to that by construction: it
            // asks whether JavaScript runs, and JavaScript was never what broke.
            if let wedged = BridgeLoad.shared.oldestWedgeable(),
               wedged.seconds >= Coordinator.bridgeWedgeSeconds {
                reloadForWedgedBridge(webView, method: wedged.method, seconds: wedged.seconds)
                return
            }
            bridgeReloads = 0
            bridgeGaveUp = false

            // A probe is already outstanding: if it has been too long, the page is
            // stuck. Reload rather than pile up more probes.
            if let since = livenessOutstandingSince {
                if Date().timeIntervalSince(since) >= Coordinator.livenessTimeoutSeconds {
                    livenessOutstandingSince = nil

                    // The probe's completion handler is delivered on the main
                    // thread, so a blocked main thread looks exactly like a stuck
                    // page. Reloading would not fix that — it needs the main
                    // thread too — and would destroy in-flight work for nothing.
                    // Report it and leave the page alone.
                    if recentStallSeconds() >= Coordinator.livenessTimeoutSeconds * 0.5 {
                        stallDeferrals += 1
                        if stallDeferrals <= Coordinator.maxStallDeferrals {
                            Log.warning("WebView probe unanswered, but the main thread was stalled — not reloading (\(stallDeferrals)/\(Coordinator.maxStallDeferrals))",
                                        category: "watchdog",
                                        metadata: bridgeAndStallMetadata())
                            return
                        }

                        // Deferring was meant to ride out a momentary stall. A
                        // main thread that is still stalling several windows
                        // later is not momentary, and holding off indefinitely
                        // leaves the relay dead — the exact outcome the deferral
                        // was there to avoid. Fall through and reload.
                        Log.error("WebView probe unanswered through \(Coordinator.maxStallDeferrals) main-thread stalls — reloading anyway",
                                  category: "watchdog",
                                  metadata: bridgeAndStallMetadata())
                    }

                    // Reloading has not helped: stop rather than loop forever.
                    // A relay reloading every 25s is worse than a stuck one — it
                    // never finishes starting, so no automation ever runs.
                    guard livenessReloads < Coordinator.maxConsecutiveReloads else {
                        Log.error("WebView still unresponsive after \(livenessReloads) reloads — giving up until the app is restarted",
                                  category: "watchdog",
                                  metadata: bridgeAndStallMetadata())
                        stopLivenessWatchdog()
                        return
                    }

                    livenessReloads += 1
                    print("[Watchdog] WebView unresponsive for \(Int(Coordinator.livenessTimeoutSeconds))s — reloading (count: \(livenessReloads))")
                    Log.warning("WebView unresponsive — reloading",
                                category: "watchdog",
                                metadata: bridgeAndStallMetadata())
                    webView.reloadFromOrigin()
                }
                return
            }

            livenessOutstandingSince = Date()
            // Deliberately trivial: this measures whether JS runs at all, not
            // whether the app's own state is healthy.
            webView.evaluateJavaScript("1") { [weak self] _, _ in
                // Any answer at all — value or error — proves JS executed.
                guard let self = self else { return }
                self.livenessOutstandingSince = nil
                // Recovered: only consecutive failures should count towards the cap.
                self.livenessReloads = 0
                self.stallDeferrals = 0
            }
        }

        /// Reload the page because the native bridge stopped answering.
        ///
        /// Reloading is the cure we have evidence for: in the two occurrences on
        /// record the relay started serving again about three seconds after its
        /// page was reloaded, having served nothing for the twelve minutes before.
        private func reloadForWedgedBridge(_ webView: WKWebView, method: String, seconds: TimeInterval) {
            var meta = bridgeAndStallMetadata()
            meta["wedgedMethod"] = method
            meta["wedgedSeconds"] = String(format: "%.1f", seconds)

            // Reloading has not helped: stop rather than loop forever. The
            // watchdog keeps running, so if the bridge frees up on its own the
            // counter resets and this arms again.
            guard bridgeReloads < Coordinator.maxConsecutiveReloads else {
                if !bridgeGaveUp {
                    bridgeGaveUp = true
                    Log.error("HomeKit bridge still wedged after \(bridgeReloads) reloads — giving up until it frees or the app is restarted",
                              category: "watchdog",
                              metadata: meta)
                }
                return
            }

            bridgeReloads += 1
            print("[Watchdog] HomeKit bridge wedged on \(method) for \(Int(seconds))s — reloading (count: \(bridgeReloads))")
            Log.warning("HomeKit bridge wedged — reloading",
                        category: "watchdog",
                        metadata: meta)

            // Before the reload, not after: the calls in flight answer into a
            // page that is about to stop existing, and carrying their age over
            // would make the new page look wedged on arrival.
            BridgeLoad.shared.abandonInFlight()
            // Any probe outstanding against the old page is void. Left set, it
            // would age past the liveness timeout and earn a second reload for
            // a page that has already been replaced.
            livenessOutstandingSince = nil
            webView.reloadFromOrigin()
        }

        @objc private func handleReload() {
            print("[WebView] Reloading page (Cmd+R)")
            if isShowingErrorPage, let url = pendingReloadURL {
                isShowingErrorPage = false
                pendingReloadURL = nil
                stopNetworkMonitor()
                webView?.load(URLRequest(url: url))
            } else {
                webView?.reloadFromOrigin()
            }
        }

        @objc private func handleEnvironmentChange() {
            print("[WebView] Environment changed to \(AppConfig.isStaging ? "staging" : "production"), reloading")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Clear stale auth from the previous environment
                self.webViewInitiatedLogout = true
                self.connectionManager.signOut()
                if let url = URL(string: "\(AppConfig.webBaseURL)/login") {
                    self.webView?.load(URLRequest(url: url))
                }
            }
        }

        @objc private func handleHardRefresh() {
            print("[WebView] Hard refresh - clearing cache")
            guard let webView = webView else { return }

            // Clear all website data (cache, cookies, etc.) for this domain
            let dataStore = WKWebsiteDataStore.default()
            // FetchCache is the Cache Storage API the service worker precaches
            // into; ServiceWorkerRegistrations is the worker itself. Without
            // the latter the old worker survives a "hard" refresh and keeps
            // answering from its own cache — which would make this command
            // quietly stop doing what it says.
            let dataTypes = Set([
                WKWebsiteDataTypeDiskCache,
                WKWebsiteDataTypeMemoryCache,
                WKWebsiteDataTypeOfflineWebApplicationCache,
                WKWebsiteDataTypeFetchCache,
                WKWebsiteDataTypeServiceWorkerRegistrations
            ])

            dataStore.fetchDataRecords(ofTypes: dataTypes) { records in
                let homecastRecords = records.filter { record in
                    record.displayName.contains("homecast")
                }
                if homecastRecords.isEmpty {
                    print("[WebView] No cached data found, reloading anyway")
                } else {
                    print("[WebView] Clearing \(homecastRecords.count) cache records")
                }

                dataStore.removeData(ofTypes: dataTypes, for: homecastRecords) {
                    print("[WebView] Cache cleared, reloading page")
                    DispatchQueue.main.async {
                        if let url = URL(string: "\(AppConfig.webBaseURL)/login") {
                            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
                        }
                    }
                }
            }
        }

        #if os(iOS) && !targetEnvironment(macCatalyst)
        /// Bring the navigation chrome, the scroll view and the page into step
        /// with the flag.
        ///
        /// Three things move together, and all three have to:
        ///
        /// - the bar (`NativeHeaderModel.enabled`, read by the SwiftUI chrome);
        /// - the scroll view — `.automatic` insets so the page starts below the
        ///   bar and scrolls under it, and rubber-banding, which is what makes
        ///   a large title collapse feel like one. Off, both go back to the
        ///   values the app has always used;
        /// - the page, which hides its own header row and switches to document
        ///   scrolling, because UIKit can only watch the web view's scroll view
        ///   and the dashboard normally scrolls an inner container.
        ///
        /// Idempotent, because it is called both when the flag is toggled and
        /// on every navigation — a page load discards the JS side of the
        /// handshake, so the page has to be told again once it is back.
        func syncNativeHeader(on webView: WKWebView) {
            let enabled = AppConfig.nativeHeaderPreview
            let model = NativeHeaderModel.shared
            model.enabled = enabled
            model.runScript = { [weak webView] js in
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
            // Insets stay `.never` in both states: the page draws under the bar
            // (the Home app's content runs under its transparent bar) and pads
            // itself by the height the shell reports below. Automatic insets
            // were tried and left the scroll view's black backdrop showing
            // through the bar, because the page's layout viewport then began
            // beneath it.
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            webView.scrollView.bounces = enabled
            // `bar` is the whole band above the content — compact bar plus the
            // large title, plus the eyebrow line on a room page. `base` is the
            // same without the eyebrow: a page that knows it reads `base` and
            // adds the eyebrow itself the moment IT changes page, instead of
            // waiting a round trip for this to say so (during which the home
            // view sat 18pt low after a pop, then jumped). An older page reads
            // `bar` as before.
            let tell: (CGFloat, CGFloat) -> Void = { [weak webView] bar, status in
                let eyebrow = WebHostingLayout.eyebrowHeight
                let base = bar - (NativeHeaderModel.shared.isOnPage && bar > status ? eyebrow : 0)
                webView?.evaluateJavaScript(
                    "window.__homecastNativeHeader && window.__homecastNativeHeader.setEnabled(\(enabled), \(Int(bar.rounded())), \(Int(status.rounded())), \(Int(base.rounded())), \(Int(eyebrow.rounded())));",
                    completionHandler: nil
                )
            }
            model.insetsChanged = enabled ? tell : nil
            if enabled, let report = model.reportInsets {
                report(tell)
            } else {
                tell(0, 0)
            }
        }
        #endif

        // Handle messages from JavaScript
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "homecast",
                  let body = message.body as? [String: Any],
                  let action = body["action"] as? String else {
                return
            }

            print("[WebView] Received message: \(action)")

            switch action {
            case "login":
                guard let token = body["token"] as? String else {
                    print("[WebView] Login action missing token")
                    return
                }
                print("[WebView] Received login token from web")
                // Mark as WebView-initiated so updateUIView doesn't interfere with frontend navigation
                self.webViewInitiatedLogin = true
                Task { @MainActor in
                    do {
                        try await connectionManager.authenticateWithToken(token)
                        self.authToken = token
                    } catch {
                        print("[WebView] Failed to authenticate with token: \(error)")
                        self.webViewInitiatedLogin = false  // Reset on failure
                    }
                }
            case "logout":
                print("[WebView] Received logout from web")
                // Mark as WebView-initiated so updateUIView doesn't interfere with frontend navigation
                self.webViewInitiatedLogout = true
                // Show "Change install type" button on login page
                Task { @MainActor in
                    connectionManager.signOut()
                    #if targetEnvironment(macCatalyst)
                    // Whoever signs in next may not be the managed relay.
                    CameraEngine.shared.setEnabled(false)
                    #endif
                }
            case "authSuccess":
                print("[WebView] User authenticated")

            case "header.setState":
                // The page publishing what the native bar should draw. Silently
                // ignored on Mac, which has no bar — the web app sends this
                // unconditionally, and a message with no bar to draw into is
                // normal, not an error.
                #if os(iOS) && !targetEnvironment(macCatalyst)
                NativeHeaderModel.shared.merge(body)
                #endif

            case "header.refreshDone":
                #if os(iOS) && !targetEnvironment(macCatalyst)
                Task { @MainActor in NativeHeaderModel.shared.refreshDone?() }
                #endif
                // The Mac has no native bar, so the `#if` above compiles to
                // nothing there — and a case needs a statement.
                break
            case "header.painted":
                // The page has drawn the view whose heading it just sent;
                // the navigator's slide waits for this.
                #if os(iOS) && !targetEnvironment(macCatalyst)
                Task { @MainActor in NativeHeaderModel.shared.painted?() }
                #endif
                // The Mac has no native bar, so the `#if` above compiles to
                // nothing there — and a case needs a statement.
                break
            case "header.ready":
                // The page's bridge has just mounted and wants the current
                // state again — `didFinish` ran before React did, so the
                // insets it was told then went nowhere.
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if let webView = self.webView {
                    syncNativeHeader(on: webView)
                }
                #endif
            case "forgetRelay":
                // "Change host". The web app cannot do this by clearing
                // localStorage: on iOS the address is injected from
                // UserDefaults as __HOMECAST_RELAY_ORIGIN__, and
                // getRelayAddress() reads that *before* localStorage. So the
                // old address survived, the reload came straight back to the
                // same unreachable host, and with relayAddress still set there
                // was no route to the picker — a spinner with no way out.
                //
                // Deliberately not resetMode: the user is changing which relay,
                // not reconsidering Community mode.
                print("[WebView] Forget relay")
                AppConfig.relayAddress = nil
                AppConfig.relayWsPort = nil
                UserDefaults.standard.removeObject(forKey: "com.homecast.pairedRelayInstanceId")
                NotificationCenter.default.post(name: .environmentDidChange, object: nil)

            case "resetMode":
                // Reset mode selection — stop server, clean up, show mode selector
                print("[WebView] Reset mode selection")
                // Switch the UI over *first*. This used to happen only inside
                // removeData's completion, which can take seconds and is not
                // guaranteed to be prompt — and by then the server hosting the
                // UI had already been stopped, so the user sat on a "no
                // internet" error page over a dead port with no way forward.
                // Pressing Start Over again just repeated it.
                UserDefaults.standard.set(false, forKey: "com.homecast.modeSelected")
                UserDefaults.standard.set(false, forKey: "com.homecast.communityMode")
                // All three, not just the address. Leaving the ws port and the
                // paired id behind meant the next relay inherited the last
                // one's port and identity — and a mismatched identity is now
                // load-bearing, because the address race refuses a relay whose
                // id does not match.
                AppConfig.relayAddress = nil
                AppConfig.relayWsPort = nil
                UserDefaults.standard.removeObject(forKey: "com.homecast.pairedRelayInstanceId")
                NotificationCenter.default.post(name: .environmentDidChange, object: nil)

                // Then tear down, with the mode selector already on screen.
                LocalHTTPServer.shared?.stop()
                LocalHTTPServer.shared = nil
                WKWebsiteDataStore.default().removeData(
                    ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                    modifiedSince: .distantPast
                ) {
                    print("[WebView] Web data cleared")
                }
            case "copy":
                if let text = body["text"] as? String {
                    let textCopy = String(text)
                    Task { @MainActor in
                        UIPasteboard.general.string = textCopy
                    }
                }
            case "backgroundDark":
                // Coarse fallback (black/white) — only apply when Dashboard
                // hasn't sent a precise color via "backgroundColor".
                guard !hasExplicitBackgroundColor else { break }
                let isDark = body["isDark"] as? Bool ?? false
                Task { @MainActor in
                    self.webView?.backgroundColor = isDark ? .black : .white
                    self.webView?.scrollView.backgroundColor = isDark ? .black : .white
                }
            case "backgroundColor":
                if let hex = body["color"] as? String {
                    hasExplicitBackgroundColor = true
                    Task { @MainActor in
                        let color = Self.colorFromHex(hex)
                        self.webView?.backgroundColor = color
                        self.webView?.scrollView.backgroundColor = color
                    }
                } else {
                    // Dashboard unmounted — fall back to backgroundDark
                    hasExplicitBackgroundColor = false
                }
            case "openUrl":
                if let urlString = body["url"] as? String,
                   let url = URL(string: urlString) {
                    Task { @MainActor in
                        await UIApplication.shared.open(url)
                    }
                }
            case "homekit":
                // Route HomeKit bridge calls. Available on iPhone/iPad as well
                // as the Mac — an iOS device with Home access serves its own
                // HomeKit in Local Mode.
                let method = body["method"] as? String
                let payload = body["payload"] as? [String: Any]
                let callbackId = body["callbackId"] as? String
                Task { @MainActor in
                    self.homeKitBridge.handle(method: method, payload: payload, callbackId: callbackId)
                }
            case "purchase":
                // Route StoreKit IAP calls (App Store builds)
                let method = body["method"] as? String
                let payload = body["payload"] as? [String: Any]
                let callbackId = body["callbackId"] as? String
                if #available(iOS 15.0, macCatalyst 15.0, *) {
                    Task { @MainActor in
                        PurchaseBridge.shared.handle(method: method, payload: payload, callbackId: callbackId)
                    }
                }
            case "file":
                // Handle file operations
                let method = body["method"] as? String
                let payload = body["payload"] as? [String: Any]
                let callbackId = body["callbackId"] as? String
                Task { @MainActor in
                    self.handleFileOperation(method: method, payload: payload, callbackId: callbackId)
                }
            case "mqtt":
                // Handle MQTT broker management from the web app.
                //
                // Every branch has to answer. The web side registers a callback
                // and waits 15s for it, so a dropped message is not a no-op: it
                // is a quarter-minute spinner followed by a confident wrong
                // answer ("No custom brokers configured"), with the real reason
                // never leaving this switch.
                let mqttCallbackId = body["callbackId"] as? String ?? ""
                #if targetEnvironment(macCatalyst)
                guard let method = body["method"] as? String else {
                    sendMQTTError(callbackId: mqttCallbackId, message: "MQTT call had no method")
                    return
                }
                guard let appDelegate = UIApplication.shared.delegate as? AppDelegate,
                      let bridge = appDelegate.ensureMQTTBridge() else {
                    // ensureMQTTBridge() returns nil for exactly one reason:
                    // this Mac is in Cloud mode, where brokers live server-side.
                    // The old wording claimed MQTT was "only available in
                    // Community mode" — which, since Community is the only mode
                    // that can reach this line without the bridge existing, read
                    // as the opposite of the truth to anyone who saw it.
                    sendMQTTError(callbackId: mqttCallbackId,
                                  message: "This Mac is in Cloud mode — MQTT brokers are stored in your account, not on the Mac")
                    return
                }
                let callbackId = mqttCallbackId
                switch method {
                case "getBrokers":
                    let brokers = bridge.getBrokers()
                    if let data = try? JSONSerialization.data(withJSONObject: brokers),
                       let json = String(data: data, encoding: .utf8) {
                        sendMQTTCallback(callbackId: callbackId, json: json)
                    } else {
                        sendMQTTError(callbackId: callbackId, message: "Could not encode the broker list")
                    }

                case "addBroker":
                    guard let homeId = body["homeId"] as? String,
                          let host = body["host"] as? String else {
                        sendMQTTError(callbackId: callbackId, message: "Broker needs a home and a host")
                        return
                    }
                    let config = MQTTBrokerConfig(
                        id: UUID().uuidString,
                        name: body["name"] as? String ?? host,
                        host: host,
                        port: UInt16(body["port"] as? Int ?? 1883),
                        username: body["username"] as? String,
                        password: body["password"] as? String,
                        useTLS: body["useTLS"] as? Bool ?? false,
                        topicPrefix: body["topicPrefix"] as? String ?? "homecast",
                        haDiscovery: body["haDiscovery"] as? Bool ?? true,
                        haDiscoveryPrefix: body["haDiscoveryPrefix"] as? String ?? "homeassistant",
                        enabled: true
                    )
                    let added = bridge.addBroker(config, forHome: homeId)
                    if let data = try? JSONEncoder().encode(added),
                       let json = String(data: data, encoding: .utf8) {
                        sendMQTTCallback(callbackId: callbackId, json: json)
                    } else {
                        sendMQTTError(callbackId: callbackId, message: "Could not encode the saved broker")
                    }

                case "removeBroker":
                    guard let homeId = body["homeId"] as? String,
                          let brokerId = body["brokerId"] as? String else {
                        sendMQTTError(callbackId: callbackId, message: "Remove needs a home and a broker")
                        return
                    }
                    bridge.removeBroker(id: brokerId, forHome: homeId)
                    sendMQTTCallback(callbackId: callbackId, json: "{\"ok\":true}")

                case "updateBroker":
                    guard let homeId = body["homeId"] as? String,
                          let brokerId = body["brokerId"] as? String,
                          let updates = body["updates"] as? [String: Any] else {
                        sendMQTTError(callbackId: callbackId, message: "Update needs a home, a broker and changes")
                        return
                    }
                    bridge.updateBroker(id: brokerId, forHome: homeId, updates: updates)
                    sendMQTTCallback(callbackId: callbackId, json: "{\"ok\":true}")

                case "testConnection":
                    guard let host = body["host"] as? String else {
                        sendMQTTError(callbackId: callbackId, message: "Test needs a host")
                        return
                    }
                    let port = UInt16(body["port"] as? Int ?? 1883)
                    bridge.testConnection(
                        host: host,
                        port: port,
                        username: body["username"] as? String,
                        password: body["password"] as? String,
                        useTLS: body["useTLS"] as? Bool ?? false
                    ) { [weak self] success, error in
                        var result: [String: Any] = ["success": success]
                        if let error = error { result["error"] = error }
                        if let data = try? JSONSerialization.data(withJSONObject: result),
                           let json = String(data: data, encoding: .utf8) {
                            self?.sendMQTTCallback(callbackId: callbackId, json: json)
                        } else {
                            self?.sendMQTTError(callbackId: callbackId, message: "Could not encode the test result")
                        }
                    }

                default:
                    sendMQTTError(callbackId: callbackId, message: "Unknown MQTT method \(method)")
                }
                #else
                // iOS has no relay duties, so no broker bridge. Say so rather
                // than leaving the caller to time out.
                sendMQTTError(callbackId: mqttCallbackId, message: "MQTT brokers are configured on the Mac")
                #endif
            case "relayStatus":
                let connectionState = body["connectionState"] as? String ?? "disconnected"
                let relayStatus = body["relayStatus"] as? NSNumber
                NotificationCenter.default.post(
                    name: .relayStatusDidChange,
                    object: nil,
                    userInfo: [
                        "connectionState": connectionState,
                        "relayStatus": relayStatus as Any
                    ]
                )
            case "log":
                // The web app's console is otherwise invisible on a device —
                // "failed to …" messages have a cause that never leaves the
                // WebView. Errors and rejections come through here so they
                // land in the same log as everything else.
                let level = (body["level"] as? String) ?? "log"
                let text = (body["text"] as? String) ?? ""
                NSLog("[WebConsole/%@] %@", level, text)

            case "retry":
                if let url = pendingReloadURL {
                    print("[WebView] Manual retry from error page")
                    isShowingErrorPage = false
                    pendingReloadURL = nil
                    stopNetworkMonitor()
                    webView?.load(URLRequest(url: url))
                }
            default:
                print("[WebView] Unknown action: \(action)")
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            // A new document has no header owner until AppHeader mounts.
            // Do not carry the dashboard's controls onto sign-in or an error page.
            NativeHeaderModel.shared.covered = true
            #endif
            // Pairs with didFinish and the two failure delegates below. Without
            // it, a navigation that starts and never ends — which is what a
            // blank screen actually is — leaves no trace whatsoever.
            Log.info("WebView navigation started",
                     category: "webview",
                     metadata: ["url": webView.url?.absoluteString ?? "-"])
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Log.info("WebView navigation finished",
                     category: "webview",
                     metadata: ["url": webView.url?.absoluteString ?? "-",
                                "errorPage": String(isShowingErrorPage)])
            // When the error page HTML finishes loading, didFinish fires.
            // Don't stop the network monitor — we need it to detect restoration.
            if isShowingErrorPage { return }
            stopNetworkMonitor()

            // Re-establish the native header handshake. The bar is a UIKit view
            // and survives a navigation; the page's half of the handshake does
            // not, so a reload would otherwise leave the bar drawn over a web
            // header that has just un-hidden itself.
            #if os(iOS) && !targetEnvironment(macCatalyst)
            syncNativeHeader(on: webView)
            #endif

            // Attach local network bridge for Community mode (once, on first load)
            #if targetEnvironment(macCatalyst)
            if AppConfig.isCommunity && localNetworkBridge.webView == nil {
                if let server = LocalHTTPServer.shared {
                    // Set MQTT bridge before attaching (attach forwards it to
                    // WebView). This runs once, on the first load — so reading
                    // a bridge that hasn't been created yet wired nil in for
                    // the whole session and no state ever reached a broker.
                    if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
                        localNetworkBridge.mqttBridge = appDelegate.ensureMQTTBridge()
                    }
                    localNetworkBridge.attach(webView: webView, server: server)
                }
            }
            #endif

            // Ensure WebView has keyboard focus (only if not already)
            if !webView.isFirstResponder {
                DispatchQueue.main.async {
                    guard !webView.isFirstResponder else { return }
                    webView.becomeFirstResponder()
                }
            }

            // Always inject auth token after page loads (including reloads)
            guard let token = authToken else { return }

            let js = """
            (function() {
                var currentToken = localStorage.getItem('homekit-token');
                var newToken = '\(token)';
                if (currentToken !== newToken) {
                    localStorage.setItem('homekit-token', newToken);
                    console.log('[Homecast] Auth token injected/updated');
                    window.dispatchEvent(new StorageEvent('storage', { key: 'homekit-token', newValue: newToken }));
                } else {
                    console.log('[Homecast] Auth token already set');
                }
            })();
            """

            webView.evaluateJavaScript(js) { _, error in
                if let error = error {
                    Log.warning("WebView token injection failed",
                                category: "webview",
                                metadata: ["error": error.localizedDescription])
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            Log.error("WebView navigation failed",
                      category: "webview",
                      metadata: ["error": nsError.localizedDescription,
                                 "domain": nsError.domain,
                                 "code": String(nsError.code),
                                 "url": webView.url?.absoluteString ?? "-"])
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // WKWebView's content process was terminated by the OS (memory pressure, etc.)
            // The WebView shows a blank white screen until we reload.
            Log.error("WebView content process terminated — reloading",
                      category: "webview",
                      metadata: ["url": webView.url?.absoluteString ?? "-"])
            if let url = webView.url {
                webView.load(URLRequest(url: url))
            } else {
                let baseURL = URL(string: "\(AppConfig.webBaseURL)/portal")!
                webView.load(URLRequest(url: baseURL))
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            Log.error("WebView provisional navigation failed",
                      category: "webview",
                      metadata: ["error": nsError.localizedDescription,
                                 "domain": nsError.domain,
                                 "code": String(nsError.code),
                                 "url": webView.url?.absoluteString ?? "-"])

            let networkErrorCodes: Set<Int> = [
                NSURLErrorNotConnectedToInternet,   // -1009
                NSURLErrorNetworkConnectionLost,     // -1005
                NSURLErrorCannotFindHost,            // -1003
                NSURLErrorCannotConnectToHost,       // -1004
                NSURLErrorTimedOut,                  // -1001
                NSURLErrorDNSLookupFailed,           // -1006
                NSURLErrorSecureConnectionFailed,    // -1200
            ]

            // In Community mode the UI is served by this device's own server.
            // If that has stopped — a mode reset tears it down — the failure is
            // not a network problem at all, and no amount of retrying fixes it.
            // Bring it back before deciding we are offline.
            if AppConfig.isCommunity {
                let server = LocalHTTPServer.shared
                if server == nil || server?.isRunning != true {
                    Log.warning("Local server not running — restarting before reporting offline",
                                category: "webview")
                    let revived = server ?? {
                        #if targetEnvironment(macCatalyst)
                        return LocalHTTPServer(exposure: .network)
                        #else
                        return LocalHTTPServer(exposure: .loopback)
                        #endif
                    }()
                    LocalHTTPServer.shared = revived
                    revived.onReady = { [weak webView] in
                        webView?.load(URLRequest(url: URL(string: "\(AppConfig.webBaseURL)/login")!))
                    }
                    revived.start()
                    return
                }
            }

            if nsError.domain == NSURLErrorDomain && networkErrorCodes.contains(nsError.code) {
                let failingURL = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
                pendingReloadURL = URL(string: failingURL ?? "\(AppConfig.webBaseURL)/login")
                isShowingErrorPage = true
                loadErrorPage(in: webView)
                startNetworkMonitor()
            }
        }

        private func loadErrorPage(in webView: WKWebView) {
            // Retry alone is a trap when the address itself is the problem —
            // a relay that moved, or a port nothing is listening on. Retrying
            // fails identically every time, and the only way out was to delete
            // the app. "Start Over" returns to the mode selector, which clears
            // the saved mode and relay address on its way.
            let startOverHTML = "<button class=\"retry-btn secondary\" onclick=\"webkit.messageHandlers.homecast.postMessage({action:'resetMode'})\">Start Over</button>"
            #if targetEnvironment(macCatalyst)
            let hintHTML = "<p class=\"hint\">or press &#8984;R to retry</p>" + startOverHTML
            #else
            let hintHTML = "<button class=\"retry-btn\" onclick=\"webkit.messageHandlers.homecast.postMessage({action:'retry'})\">Tap to Retry</button>" + startOverHTML
            #endif

            let html = """
            <!DOCTYPE html>
            <html>
            <head>
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
              * { margin: 0; padding: 0; box-sizing: border-box; }
              body {
                background: #000; color: #fff;
                font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                display: flex; align-items: center; justify-content: center;
                height: 100vh; text-align: center;
                -webkit-user-select: none;
              }
              .container { max-width: 360px; padding: 24px; }
              .icon { font-size: 48px; margin-bottom: 16px; opacity: 0.7; }
              h1 { font-size: 20px; font-weight: 600; margin-bottom: 8px; }
              p { font-size: 14px; color: rgba(255,255,255,0.5); line-height: 1.5; }
              .spinner {
                margin: 24px auto 0; width: 20px; height: 20px;
                border: 2px solid rgba(255,255,255,0.15);
                border-top-color: rgba(255,255,255,0.5);
                border-radius: 50%;
                animation: spin 0.8s linear infinite;
              }
              .hint { margin-top: 16px; font-size: 12px; color: rgba(255,255,255,0.3); }
              .retry-btn {
                margin-top: 20px; padding: 12px 32px;
                background: rgba(255,255,255,0.12); color: rgba(255,255,255,0.7);
                border: 1px solid rgba(255,255,255,0.2); border-radius: 10px;
                font-size: 15px; font-weight: 500;
                font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                -webkit-tap-highlight-color: transparent;
              }
              .retry-btn:active { background: rgba(255,255,255,0.2); }
              .retry-btn.secondary {
                display: block; margin: 12px auto 0;
                background: none; border-color: rgba(255,255,255,0.12);
                color: rgba(255,255,255,0.45); font-size: 14px;
              }
              @keyframes spin { to { transform: rotate(360deg); } }
            </style>
            </head>
            <body>
              <div class="container">
                <div class="icon">&#127760;</div>
                <h1>No Internet Connection</h1>
                <p>Homecast will reconnect automatically when your connection is restored.</p>
                <div class="spinner"></div>
                \(hintHTML)
              </div>
            </body>
            </html>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }

        private func startNetworkMonitor() {
            stopNetworkMonitor()
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied, let self = self else { return }
                // Small delay — NWPathMonitor can report .satisfied when WiFi
                // associates but before the internet route is actually usable.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard let url = self.pendingReloadURL, let webView = self.webView else { return }
                    print("[WebView] Network restored, reloading \(url)")
                    self.isShowingErrorPage = false
                    self.pendingReloadURL = nil
                    self.stopNetworkMonitor()
                    webView.load(URLRequest(url: url))
                }
            }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
            networkMonitor = monitor
            print("[WebView] Network monitor started, waiting for connectivity")
        }

        private func stopNetworkMonitor() {
            networkMonitor?.cancel()
            networkMonitor = nil
        }

        // MARK: - File Operations

        private func handleFileOperation(method: String?, payload: [String: Any]?, callbackId: String?) {
            guard let method = method, let callbackId = callbackId else {
                print("[WebView] File operation missing method or callbackId")
                return
            }

            print("[WebView] File operation: \(method)")

            switch method {
            case "select":
                #if targetEnvironment(macCatalyst)
                selectFileWithNSOpenPanel(payload: payload, callbackId: callbackId)
                #else
                // iOS - use UIDocumentPickerViewController
                selectFileWithDocumentPicker(payload: payload, callbackId: callbackId)
                #endif
            default:
                sendFileCallback(callbackId: callbackId, error: "Unknown file method: \(method)")
            }
        }

        #if targetEnvironment(macCatalyst)
        private func selectFileWithNSOpenPanel(payload: [String: Any]?, callbackId: String) {
            // Get allowed file types from payload
            let accept = payload?["accept"] as? [String] ?? ["public.image"]
            let maxSizeBytes = payload?["maxSize"] as? Int ?? (10 * 1024 * 1024) // Default 10MB

            // Use AppKit via dynamic loading for NSOpenPanel
            guard let nsOpenPanelClass = NSClassFromString("NSOpenPanel") as? NSObject.Type else {
                sendFileCallback(callbackId: callbackId, error: "NSOpenPanel not available")
                return
            }

            let panel = nsOpenPanelClass.perform(NSSelectorFromString("openPanel"))?.takeUnretainedValue() as? NSObject
            guard let openPanel = panel else {
                sendFileCallback(callbackId: callbackId, error: "Failed to create open panel")
                return
            }

            // Configure panel
            openPanel.perform(NSSelectorFromString("setCanChooseFiles:"), with: true)
            openPanel.perform(NSSelectorFromString("setCanChooseDirectories:"), with: false)
            openPanel.perform(NSSelectorFromString("setAllowsMultipleSelection:"), with: false)
            openPanel.perform(NSSelectorFromString("setMessage:"), with: "Select a file")

            // Set allowed content types
            if #available(macCatalyst 14.0, *) {
                var contentTypes: [UTType] = []
                for mimeType in accept {
                    if mimeType == "image/*" || mimeType == "public.image" {
                        contentTypes.append(UTType.image)
                    } else if mimeType == "image/jpeg" {
                        contentTypes.append(UTType.jpeg)
                    } else if mimeType == "image/png" {
                        contentTypes.append(UTType.png)
                    } else if mimeType == "image/webp" {
                        contentTypes.append(UTType.webP)
                    } else if let utType = UTType(mimeType: mimeType) {
                        contentTypes.append(utType)
                    }
                }
                if !contentTypes.isEmpty {
                    openPanel.setValue(contentTypes, forKey: "allowedContentTypes")
                }
            }

            // Show panel
            let runModalSelector = NSSelectorFromString("runModal")
            let result = openPanel.perform(runModalSelector)
            let modalResult = Int(bitPattern: result?.toOpaque())

            // NSModalResponseOK = 1
            if modalResult == 1 {
                // Get selected URL
                let urlsSelector = NSSelectorFromString("URLs")
                guard let urls = openPanel.perform(urlsSelector)?.takeUnretainedValue() as? [URL],
                      let selectedURL = urls.first else {
                    sendFileCallback(callbackId: callbackId, error: "No file selected")
                    return
                }

                processSelectedFile(url: selectedURL, maxSizeBytes: maxSizeBytes, callbackId: callbackId)
            } else {
                // User cancelled
                sendFileCallback(callbackId: callbackId, error: "cancelled")
            }
        }
        #endif

        private func selectFileWithDocumentPicker(payload: [String: Any]?, callbackId: String) {
            // iOS implementation using UIDocumentPickerViewController
            // For now, return an error - can be implemented if needed
            sendFileCallback(callbackId: callbackId, error: "File picker not implemented on iOS")
        }

        private func processSelectedFile(url: URL, maxSizeBytes: Int, callbackId: String) {
            do {
                // Check file size
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let fileSize = attributes[.size] as? Int ?? 0

                if fileSize > maxSizeBytes {
                    let maxMB = maxSizeBytes / (1024 * 1024)
                    sendFileCallback(callbackId: callbackId, error: "File too large. Maximum size is \(maxMB)MB")
                    return
                }

                // Read file data
                let data = try Data(contentsOf: url)
                let base64String = data.base64EncodedString()

                // Determine MIME type
                let mimeType: String
                let ext = url.pathExtension.lowercased()
                switch ext {
                case "jpg", "jpeg":
                    mimeType = "image/jpeg"
                case "png":
                    mimeType = "image/png"
                case "webp":
                    mimeType = "image/webp"
                case "gif":
                    mimeType = "image/gif"
                case "heic":
                    mimeType = "image/heic"
                case "pdf":
                    mimeType = "application/pdf"
                default:
                    mimeType = "application/octet-stream"
                }

                // Send success callback with file data
                let result: [String: Any] = [
                    "name": url.lastPathComponent,
                    "size": fileSize,
                    "type": mimeType,
                    "data": "data:\(mimeType);base64,\(base64String)"
                ]
                sendFileCallback(callbackId: callbackId, result: result)

            } catch {
                sendFileCallback(callbackId: callbackId, error: "Failed to read file: \(error.localizedDescription)")
            }
        }

        /// Invoke `window.__mqtt_callback(callbackId, json)` with the JSON string safely
        /// embedded as a JS single-quoted string literal.
        private func sendMQTTCallback(callbackId: String, json: String) {
            let escaped = json
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
            let js = "window.__mqtt_callback && window.__mqtt_callback('\(callbackId)', '\(escaped)');"
            DispatchQueue.main.async { [weak self] in
                self?.webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }

        /// Answer an MQTT bridge call that cannot be served.
        ///
        /// `mqtt-bridge.ts` rejects on this envelope, so the reason reaches a
        /// toast instead of dying here as a dropped message.
        private func sendMQTTError(callbackId: String, message: String) {
            guard let data = try? JSONSerialization.data(withJSONObject: ["__mqttError": message]),
                  let json = String(data: data, encoding: .utf8) else { return }
            NSLog("[MQTTBridge] %@", message)
            sendMQTTCallback(callbackId: callbackId, json: json)
        }

        private func sendFileCallback(callbackId: String, result: [String: Any]? = nil, error: String? = nil) {
            guard let webView = webView else { return }

            var response: [String: Any] = ["callbackId": callbackId]
            if let result = result {
                response["result"] = result
            }
            if let error = error {
                response["error"] = error
            }

            guard let jsonData = try? JSONSerialization.data(withJSONObject: response),
                  let jsonString = String(data: jsonData, encoding: .utf8) else {
                print("[WebView] Failed to serialize file callback response")
                return
            }

            let js = "window.__file_callback && window.__file_callback(\(jsonString));"
            webView.evaluateJavaScript(js) { _, error in
                if let error = error {
                    print("[WebView] File callback failed: \(error.localizedDescription)")
                }
            }
        }

        /// Parse a hex color string (#rrggbb) to UIColor.
        static func colorFromHex(_ hex: String) -> UIColor {
            var h = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.hasPrefix("#") { h.removeFirst() }
            guard h.count == 6, let rgb = UInt64(h, radix: 16) else { return .black }
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}
