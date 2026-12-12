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
        .onOpenURL { url in
            DeepLinkRouter.handle(url: url)
        }
    }
}

/// `itimer://` URL scheme — automation entry point for Shortcuts, scripts and
/// other apps. One line per action; every action logs to the sync log.
///
///     itimer://set?epoch=1767225600        anchor the clock at an epoch
///     itimer://set?date=2026-12-25T10:00:00Z  ISO-8601 date (URL-encoded)
///     itimer://offset?seconds=3600         shift by +3600 s (negative works)
///     itimer://random?max=86400            jump to a random offset ±max
///     itimer://deep?on=1  /  itimer://deep  enable Deep Mode
///     itimer://deep?off=1                   disable Deep Mode
///     itimer://deep?step=1                  run one chaos step now
///     itimer://sync                          trigger a lockdownd push
///     itimer://freeze?on=1  /  itimer://freeze?off=1
///     itimer://reset                        clock back to real time
///
/// Unknown hosts fall through silently but are logged, so typos surface in
/// the log instead of doing nothing.
enum DeepLinkRouter {
    @MainActor
    static func handle(url: URL) {
        guard url.scheme?.lowercased() == "itimer", let host = url.host?.lowercased() else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first(where: { $0.name == name })?.value
        }

        let time = TimeManager.shared
        switch host {
        case "set":
            if let epoch = value("epoch").flatMap(Double.init) {
                time.setOverrideEnabled(true)
                time.setCustomTime(Date(timeIntervalSince1970: epoch))
                log("Deep link: set clock to epoch \(epoch)")
            } else if let iso = value("date"),
                      let date = ISO8601DateFormatter().date(from: iso) {
                time.setOverrideEnabled(true)
                time.setCustomTime(date)
                log("Deep link: set clock to \(iso)")
            } else {
                log("Deep link: set needs ?epoch=… or ?date=…", failure: true)
            }

        case "offset":
            guard let seconds = value("seconds").flatMap(Double.init) else {
                log("Deep link: offset needs ?seconds=…", failure: true)
                return
            }
            time.setOverrideEnabled(true)
            time.shiftVirtualTime(by: seconds)
            log("Deep link: shifted \(seconds) s")

        case "random":
            let max = value("max").flatMap(Double.init) ?? 86_400
            time.setOverrideEnabled(true)
            let roll = Double.random(in: -max...max)
            time.shiftVirtualTime(by: roll)
            log("Deep link: random jump \(String(format: "%.0f", roll)) s")

        case "deep":
            if value("off") == "1" {
                time.setDeepModeEnabled(false)
            } else if value("step") == "1" {
                time.deepStepNow()
            } else {
                time.setDeepModeEnabled(true)
            }

        case "freeze":
            if value("off") == "1" {
                time.setFreezeEnabled(false)
            } else {
                time.setFreezeEnabled(true)
            }

        case "sync":
            Task { @MainActor in
                await LockdownSyncEngine.shared.syncNow()
            }
            log("Deep link: manual sync triggered")

        case "reset":
            time.setDeepModeEnabled(false)
            time.setOverrideEnabled(false)
            time.resetToRealTime()
            log("Deep link: clock reset to real time")

        default:
            log("Deep link: unknown action \"\(host)\"", failure: true)
        }
    }

    private static func log(_ message: String, failure: Bool = false) {
        SharedStore.appendSyncLog(.init(date: Date(), channel: .system,
                                        outcome: failure ? .failure : .success,
                                        message: message))
    }
}
