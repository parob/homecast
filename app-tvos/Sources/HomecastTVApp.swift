import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Nothing is ever shown by a push, so no permission is asked for: a
        // push here only wakes the app to say where a bridge is.
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in Keeper.shared.registered(token: token) }
    }

    /// Homecast's hub has lost a bridge and this Apple TV is in the house. The
    /// push carries what to say, so nothing is fetched first. tvOS gives a
    /// woken app about thirty seconds, and Apple delivers these when it
    /// chooses: this helps, and is never the only way back.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            guard Keeper.shared.announce(pushed: userInfo["appleHome"]) else { return completionHandler(.noData) }
            try? await Task.sleep(nanoseconds: UInt64(Keeper.seconds * 1_000_000_000))
            completionHandler(.newData)
        }
    }
}

@main
struct HomecastTVApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear { Keeper.shared.start() }
                .onChange(of: phase) { _, now in
                    if now == .active { Keeper.shared.start() }
                }
        }
    }
}

/// One screen. It says, for each home, whether its Homecast tiles are
/// connected, and that is all there is to do here.
struct ContentView: View {
    @ObservedObject private var keeper = Keeper.shared
    @ObservedObject private var bridges = Keeper.shared.bridges

    var body: some View {
        VStack(alignment: .leading, spacing: 40) {
            Text("Homecast").font(.largeTitle).bold()
            if !bridges.allowed {
                Text("Allow Homecast to use your home in Settings › Apps.").foregroundStyle(.secondary)
            } else if bridges.found.allSatisfy({ $0.serial == nil }) {
                Text("No Homecast tiles in Apple Home yet").font(.title3)
                Text("Add them in the Homecast app on your iPhone.").foregroundStyle(.secondary)
            } else {
                ForEach(bridges.found.filter { $0.serial != nil }) { bridge in
                    HStack(spacing: 24) {
                        Image(systemName: bridge.reachable ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                            .foregroundStyle(bridge.reachable ? .green : .orange)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(bridge.home).font(.title3)
                            Text(line(for: bridge)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer()
            Text("Keep Homecast installed on this Apple TV. It helps your home find its tiles again.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(80)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func line(for bridge: BridgeInHome) -> String {
        if bridge.reachable { return "Tiles connected" }
        return keeper.announcingFor == bridge.id ? "Reconnecting" : "Tiles not responding"
    }
}
