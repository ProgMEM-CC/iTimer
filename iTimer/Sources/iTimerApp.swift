import SwiftUI

@main
struct iTimerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var time = TimeManager.shared
    @StateObject private var settings = SettingsStore.shared
    @StateObject private var pairing = PairingStore.shared
    @StateObject private var tunnel = TunnelMonitor.shared
    @StateObject private var syncEngine = LockdownSyncEngine.shared
    @StateObject private var ntpEngine = NTPServerEngine.shared
    @StateObject private var keepAlive = BackgroundKeepAliveManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(time)
                .environmentObject(settings)
                .environmentObject(pairing)
                .environmentObject(tunnel)
                .environmentObject(syncEngine)
                .environmentObject(ntpEngine)
                .environmentObject(keepAlive)
        }
        .onChange(of: scenePhase) { oldPhase, phase in
            handleScenePhase(phase)
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            // Refresh state that may have changed while suspended.
            tunnel.scan()
            switch settings.engineMode {
            case .ntpServer:
                if !ntpEngine.isRunning {
                    ntpEngine.start(port: settings.ntpPort, bind: settings.ntpBind.host)
                }
            case .lockdownPairing, .vpnInterceptor:
                break
            }
            // Re-evaluate drift immediately after returning to the foreground,
            // in case `timed` snapped the clock while we were suspended.
            if settings.autoSyncOnDrift, time.overrideEnabled,
               settings.engineMode == .lockdownPairing {
                Task { await syncEngine.syncNow() }
            }
            // Apply keep-alive configuration.
            keepAlive.update(settings: settings)
        case .inactive:
            break
        case .background:
            // Keep-alive stays running only when explicitly enabled.
            keepAlive.update(settings: settings)
        @unknown default:
            break
        }
    }
}

/// UIKit-level setup: audio session category is configured on demand by the
/// keep-alive manager; the delegate exists for future background task IDs.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Keep the interface upright and simple, like the Clock app.
        UIApplication.shared.isIdleTimerDisabled = false
        return true
    }
}

/// Root: Clock and Settings tabs, Clock-orange accent — the same two-tab
/// structure as Apple's Clock app, so Settings is always one tap away
/// without a stacked navigation state.
struct ContentView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var time: TimeManager

    var body: some View {
        TabView {
            NavigationStack {
                HomeView()
            }
            .tabItem {
                Label("Clock", systemImage: "clock")
            }
            NavigationStack {
                SettingsView()
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape")
            }
        }
        .tint(DesignSystem.accent)
        .onAppear {
            // Restore the previously running engine on launch.
            switch settings.engineMode {
            case .ntpServer:
                NTPServerEngine.shared.start(port: settings.ntpPort, bind: settings.ntpBind.host)
            case .lockdownPairing, .vpnInterceptor:
                break
            }
            BackgroundKeepAliveManager.shared.update(settings: settings)
        }
    }
}
