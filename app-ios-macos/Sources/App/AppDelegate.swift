import UIKit
import SwiftUI

class AppDelegate: NSObject, UIApplicationDelegate, ObservableObject {
    @Published var homeKitManager: HomeKitManager!
    @Published var connectionManager: ConnectionManager!
    @Published var homeKitBridge: HomeKitBridge!
    private var menuBarPlugin: AnyObject?

    /// Local HTTP server for Community mode. On the Mac it serves the LAN; on
    /// iOS it hosts this device's own copy of the web app on loopback.
    var localHTTPServer: LocalHTTPServer?

    /// MQTT bridge — Mac only. It's the relay that publishes HomeKit state.
    #if targetEnvironment(macCatalyst)
    var mqttBridge: MQTTBridge?
    /// Polls for a Community server that has died — see `startLocalServerWatchdog`.
    private var localServerWatchdog: Timer?
    #endif

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Observability: start persistent logging + MetricKit crash/hang
        // capture as early as possible so startup issues are captured. In
        // cloud mode, wire LogShipper so WARN+ flows to /internal/logs.
        Log.info("app launching isCommunity=\(AppConfig.isCommunity) isStaging=\(AppConfig.isStaging)",
                 category: "lifecycle")
        MetricKitReporter.shared.start()
        if let apiBase = AppConfig.apiBaseURL {
            let logsURL = apiBase.appendingPathComponent("internal/logs")
            LogShipper.shared.configure(
                apiURL: logsURL,
                tokenProvider: { [weak self] in self?.connectionManager?.authToken }
            )
        }

        // Initialize HomeKit manager
        homeKitManager = HomeKitManager()

        // Initialize the HomeKit bridge that backs the WebView.
        //
        // Both iOS and Mac Catalyst get the real bridge: the Mac uses it to act
        // as the relay, and iPhone/iPad use it for Local Mode, where the device
        // in your hand serves its own HomeKit because no relay can.
        homeKitBridge = HomeKitBridge(homeKitManager: homeKitManager)

        // Initialize connection manager (handles auth credentials)
        connectionManager = ConnectionManager()
        connectionManager.authTokenDidChange = { [weak self] token in
            self?.homeKitBridge.updateCameraSession(token: token)
        }
        homeKitBridge.updateCameraSession(token: connectionManager.authToken)

        // Start local HTTP server if Community mode is enabled.
        //
        // Both platforms now, for different reasons. The Mac serves external
        // clients — browsers, Home Assistant, the iOS app — which is what
        // Community mode *is*. iOS serves only itself, hosting the bundled web
        // app so its top-level origin is localhost rather than a user-typed
        // LAN address; see AppConfig.webBaseURL. Hence the exposure split.
        if AppConfig.isCommunity {
            startLocalServer()
        }

        // Load menu bar plugin on Mac
        #if targetEnvironment(macCatalyst)
        // An Apple Home bridge this Mac was hosting is hosted again at once,
        // before the web app has loaded: the home shows "No Response" for as
        // long as nothing is serving it.
        AppleHomeManager.shared.resume()
        loadMenuBarPlugin()

        // Keep the local server alive without depending on a wake notification.
        //
        // This used to observe "NSWorkspaceDidWakeNotification" on
        // NotificationCenter.default. That notification is only ever posted on
        // NSWorkspace.shared.notificationCenter — a different centre — and
        // nothing reposts it, so the handler had never once run. Worse, it was
        // load-bearing in absentia: LocalHTTPServer declines to re-ladder a
        // listener that collapses after it was serving, on the stated grounds
        // that "wake-from-sleep restarts us". Between the two, a relay whose
        // listener died (sleep, a network transition, an interface change) just
        // stayed dead — HTTP, WebSocket and Bonjour all gone — until somebody
        // noticed and relaunched the app.
        //
        // A poll fixes the whole class rather than the one trigger: whatever
        // killed the listener, the server is either running or it isn't, and
        // that question is a boolean read every 30 seconds.
        startLocalServerWatchdog()

        #endif

        // Listen for Community mode toggle. Both platforms — on iOS the
        // server is what hosts the UI, so leaving it stopped after a switch
        // into Community mode would leave the WebView with nothing to load.
        NotificationCenter.default.addObserver(
            forName: .environmentDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if AppConfig.isCommunity {
                self?.startLocalServer()
            } else {
                self?.stopLocalServer()
            }
        }

        // iOS suspends the app in the background and the listener stops
        // accepting with it. Re-establish before the WebView resumes,
        // otherwise the first request after a foreground lands on a dead
        // socket and the user gets the offline page for no reason.
        #if !targetEnvironment(macCatalyst)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard AppConfig.isCommunity else { return }
            guard let server = self?.localHTTPServer, !server.isRunning else { return }
            Log.info("foregrounded with local server down — restarting", category: "lifecycle")
            server.restart()
        }
        #endif

        // Check notification authorization status
        Task { @MainActor in
            await NotificationManager.shared.checkAuthorizationStatus()
        }

        return true
    }

    // MARK: - Remote Notification Registration

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            NotificationManager.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor in
            NotificationManager.shared.didFailToRegisterForRemoteNotifications(error: error)
        }
    }

    // MARK: - Background pushes

    /// A push that shows nothing and asks the app to do something where it
    /// is. The one kind there is: a home's hub has lost Homecast's bridge, and
    /// a device inside the house can tell it where to look.
    ///
    /// The push carries everything to announce, so nothing has to be loaded
    /// or fetched first. iOS gives a woken app about thirty seconds, which is
    /// several times what a hub has needed to reconnect once told. Apple
    /// delivers these when it chooses and not to an app the person has quit,
    /// so this helps and is never the only way back.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        #if targetEnvironment(macCatalyst)
        completionHandler(.noData)
        #else
        guard let wanted = userInfo["appleHome"] as? [String: Any],
              let host = wanted["host"] as? String,
              let port = (wanted["port"] as? NSNumber)?.intValue,
              let txt = wanted["txt"] as? [String: String] else {
            completionHandler(.noData)
            return
        }
        let seconds: TimeInterval = 25
        let result = AppleHomeAnnouncer.shared.announce(
            name: wanted["name"] as? String ?? "Homecast", host: host, port: port, txt: txt, seconds: seconds)
        guard result["announcing"] as? Bool == true else {
            completionHandler(.failed)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { completionHandler(.newData) }
        #endif
    }

    // MARK: - Local Server Lifecycle

    func startLocalServer() {
        // The MQTT bridge is not the HTTP server's, and must not be gated on
        // whether we are the ones who started it — every return path below has
        // to leave it running. See `ensureMQTTBridge`.
        defer {
            #if targetEnvironment(macCatalyst)
            ensureMQTTBridge()
            #endif
        }

        guard localHTTPServer == nil else { return }

        // The mode selector starts one too, on the iOS path. Guarding only on
        // our own reference let both run: the second bound a different port
        // from the ladder, took over LocalHTTPServer.shared, and left the
        // WebView pointed at whichever one it had asked about first.
        if let existing = LocalHTTPServer.shared {
            localHTTPServer = existing
            if !existing.isRunning { existing.start() }
            return
        }

        // The Mac is the relay: it serves the LAN and advertises over Bonjour.
        // iOS hosts only its own UI, so it stays on loopback — a phone has no
        // external clients, and putting its HomeKit endpoints on Wi-Fi would
        // be a security regression rather than a feature. Loopback also keeps
        // us clear of the iOS Local Network permission prompt.
        #if targetEnvironment(macCatalyst)
        let server = LocalHTTPServer(exposure: .network)
        #else
        let server = LocalHTTPServer(exposure: .loopback)
        #endif
        server.start()
        localHTTPServer = server
        LocalHTTPServer.shared = server
    }

    #if targetEnvironment(macCatalyst)
    /// Bring up the MQTT bridge if it isn't already, and connect saved brokers.
    ///
    /// This used to be the last few lines of `startLocalServer`, which returns
    /// early whenever a server is already up — and on the path that matters one
    /// always is: the mode selector starts its own the moment Community is
    /// chosen, before the delegate is ever asked. So choosing Community left
    /// `mqttBridge` nil for the rest of the session. Saved brokers never
    /// connected, `/health` reported `"mqtt":null`, and every `mqtt` call from
    /// the web app was dropped without a reply — which is what left Settings →
    /// Homes → MQTT sitting on "Loading…" until the web side's 15s timeout gave
    /// up and reported no brokers configured.
    ///
    /// Idempotent, so every entry point can just call it.
    @discardableResult
    func ensureMQTTBridge() -> MQTTBridge? {
        // Cloud mode keeps its brokers server-side; the native bridge is the
        // Community-mode store, and connecting it here would publish twice.
        guard AppConfig.isCommunity else { return nil }
        if let bridge = mqttBridge { return bridge }
        let bridge = MQTTBridge()
        mqttBridge = bridge
        bridge.loadAndConnectSavedBrokers()
        Log.info("mqtt bridge started", category: "lifecycle")
        return bridge
    }
    #endif

    #if targetEnvironment(macCatalyst)
    /// Restarts the Community server if it is down when it ought to be up.
    ///
    /// The relay is expected to serve for months unattended, and the listener
    /// can die without anything asking it to: sleep/wake, an interface change,
    /// a DHCP lease moving. `NWListener` reports that asynchronously as
    /// `.failed`, which LocalHTTPServer records by clearing `isRunning` — so
    /// "should be serving but isn't" is a plain boolean, and nothing was
    /// reading it. Cheap enough to poll: one comparison every 30 seconds.
    private func startLocalServerWatchdog() {
        localServerWatchdog?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self = self, AppConfig.isCommunity else { return }
            guard let server = self.localHTTPServer, !server.isRunning else { return }
            Log.warning("local server found down — restarting", category: "lifecycle")
            server.start()
            // The page is talking to a socket that just came back on a
            // possibly different port; webBaseURL is rebuilt on ready.
            NotificationCenter.default.post(name: .reloadWebView, object: nil)
        }
        // The relay Mac's window is usually in the background, and a default
        // run-loop timer stops firing while a menu or a resize is tracking.
        RunLoop.main.add(timer, forMode: .common)
        localServerWatchdog = timer
    }
    #endif

    func stopLocalServer() {
        #if targetEnvironment(macCatalyst)
        mqttBridge = nil
        #endif
        localHTTPServer?.stop()
        localHTTPServer = nil
        LocalHTTPServer.shared = nil
        print("[Homecast] Community mode: local server stopped")
    }

    // MARK: - Scene Configuration

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    // MARK: - Menu Bar Plugin

    #if targetEnvironment(macCatalyst)
    private func loadMenuBarPlugin() {
        // Load the AppKit bundle for menu bar functionality
        guard let pluginURL = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent("MenuBarPlugin.bundle") else {
            print("[Homecast] MenuBarPlugin.bundle not found in PlugIns")
            return
        }

        guard let bundle = Bundle(url: pluginURL), bundle.load() else {
            print("[Homecast] Failed to load MenuBarPlugin bundle")
            return
        }

        guard let pluginClass = bundle.principalClass as? NSObject.Type else {
            print("[Homecast] Failed to get principal class from MenuBarPlugin")
            return
        }

        // Create the plugin instance
        menuBarPlugin = pluginClass.init()

        // Set up the plugin with our status provider and config
        if let plugin = menuBarPlugin {
            let setupSelector = NSSelectorFromString("setupWithStatusProvider:showWindowOnLaunch:")
            if plugin.responds(to: setupSelector) {
                let method = plugin.method(for: setupSelector)
                typealias SetupMethod = @convention(c) (AnyObject, Selector, AnyObject, Bool) -> Void
                let impl = unsafeBitCast(method, to: SetupMethod.self)
                impl(plugin, setupSelector, self, AppConfig.showWindowOnLaunch)
            }
        }

        // The camera engine window is AppKit's to pin and to hide; the
        // canvas and CameraEngine.setEnabled post these.
        NotificationCenter.default.addObserver(
            forName: .configureEngineWindow, object: nil, queue: .main
        ) { [weak self] _ in
            self?.configureEngineWindow()
        }
        NotificationCenter.default.addObserver(
            forName: .closeEngineWindow, object: nil, queue: .main
        ) { [weak self] _ in
            self?.closeEngineWindow()
        }

        // Listen for relay status changes from WebView for menu bar icon updates
        NotificationCenter.default.addObserver(
            forName: .relayStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo,
                  let connectionState = userInfo["connectionState"] as? String else {
                return
            }
            let relayStatus = userInfo["relayStatus"] as? NSNumber
            self?.forwardRelayStatusToMenuBar(connectionState: connectionState, relayStatus: relayStatus?.boolValue)
        }

        print("[Homecast] Menu bar plugin loaded successfully")
    }

    // MARK: - Engine Window, Open and Quit

    /// Hand the engine window to the AppKit plugin to hide and pin. Called by
    /// the engine canvas once its window exists; harmless if called again.
    /// Not while the engine is off: the canvas's delayed posts must not order
    /// back a window the web app has just had hidden.
    func configureEngineWindow() {
        #if targetEnvironment(macCatalyst)
        guard AppConfig.cameraEngineEnabled else { return }
        guard let plugin = menuBarPlugin else { print("[Homecast] configureEngineWindow: no plugin"); return }
        let selector = NSSelectorFromString("configureEngineWindow")
        if plugin.responds(to: selector) { _ = plugin.perform(selector) } else { print("[Homecast] plugin lacks configureEngineWindow") }
        #endif
    }

    /// Order the engine window out. This Mac is not (or no longer) a
    /// cloud-managed relay — see CameraEngine.setEnabled.
    func closeEngineWindow() {
        #if targetEnvironment(macCatalyst)
        guard let plugin = menuBarPlugin else { print("[Homecast] closeEngineWindow: no plugin"); return }
        let selector = NSSelectorFromString("closeEngineWindow")
        if plugin.responds(to: selector) { _ = plugin.perform(selector) } else { print("[Homecast] plugin lacks closeEngineWindow") }
        #endif
    }

    @objc func showWindow() {
        // Bring the app to front and show window
        NotificationCenter.default.post(name: .showMainWindow, object: nil)
        #if targetEnvironment(macCatalyst)
        // With multiple scenes, a closed UI window is gone, not hidden: ask
        // for a new one if the only scene left is the engine window.
        let uiScenes = UIApplication.shared.connectedScenes.filter { !CameraEngine.shared.owns($0) }
        if uiScenes.isEmpty {
            print("[Homecast] No UI scene — requesting one")
            UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: nil, errorHandler: { error in
                print("[Homecast] Scene activation failed: \(error)")
            })
        }
        #endif
    }

    @objc func quitApp() {
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
    }

    /// Forward relay connection status to the menu bar plugin for icon updates
    private func forwardRelayStatusToMenuBar(connectionState: String, relayStatus: Bool?) {
        guard let plugin = menuBarPlugin else { return }

        // Community mode: the local Mac IS the relay — always active
        let effectiveState = AppConfig.isCommunity ? "connected" : connectionState
        let effectiveRelay: NSNumber? = AppConfig.isCommunity ? NSNumber(value: true) : relayStatus.map { NSNumber(value: $0) }

        let selector = NSSelectorFromString("relayStatusDidChangeWithConnectionState:relayStatus:")
        if plugin.responds(to: selector) {
            let method = plugin.method(for: selector)
            typealias Method = @convention(c) (AnyObject, Selector, String, NSNumber?) -> Void
            let impl = unsafeBitCast(method, to: Method.self)
            impl(plugin, selector, effectiveState, effectiveRelay)
        }
    }

    // MARK: - Dock Visibility

    func showInDock() {
        if let plugin = menuBarPlugin {
            let selector = NSSelectorFromString("showInDock")
            if plugin.responds(to: selector) {
                _ = plugin.perform(selector)
            }
        }
    }

    func hideFromDock() {
        if let plugin = menuBarPlugin {
            let selector = NSSelectorFromString("hideFromDock")
            if plugin.responds(to: selector) {
                _ = plugin.perform(selector)
            }
        }
    }
    #endif
}

// MARK: - Scene Delegate

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private static var isFirstLaunch = true

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        #if targetEnvironment(macCatalyst)
        // Configure window for Mac - hide titlebar for full-bleed WebView
        if let titlebar = windowScene.titlebar {
            titlebar.titleVisibility = .hidden
            titlebar.toolbar = nil
            // Separate the title bar so it doesn't capture clicks
            titlebar.separatorStyle = .none
        }

        // Set window size — allow resizing down to mobile-like widths
        windowScene.sizeRestrictions?.minimumSize = CGSize(width: 480, height: 400)
        windowScene.sizeRestrictions?.maximumSize = CGSize(width: 99999, height: 99999)

        // Check if we should show window on first launch
        if SceneDelegate.isFirstLaunch {
            SceneDelegate.isFirstLaunch = false

            if !AppConfig.showWindowOnLaunch {
                // Close the window - app will run in menu bar only
                DispatchQueue.main.async {
                    UIApplication.shared.requestSceneSessionDestruction(
                        session,
                        options: nil,
                        errorHandler: nil
                    )
                }
                return
            }
        }

        // Show in dock when window opens
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            appDelegate.showInDock()
        }
        #endif
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        // Window closed - app continues running in menu bar
        print("[Homecast] Window closed - continuing in background")

        #if targetEnvironment(macCatalyst)
        // Hide from dock when window closes
        if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
            appDelegate.hideFromDock()
        }
        #endif
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        print("[Homecast] Window became active")
    }

    func sceneWillResignActive(_ scene: UIScene) {
        print("[Homecast] Window will resign active")
    }
}

// MARK: - Notifications

extension Notification.Name {
    static let showMainWindow = Notification.Name("showMainWindow")
}
