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
        // Single-parameter onChange: the two-parameter form needs iOS 17,
        // and this app supports iOS 16 through 27.
        .onChange(of: scenePhase) { phase in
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
        // Localhost rules server: up at launch unless the user turned it off,
        // so Clash's "Import from URL" works whenever it is opened.
        if SettingsStore.shared.localhostRulesEnabled {
            LocalhostRulesServer.shared.start()
        }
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
///     itimer://deep?resume=1                resume after a manual set paused it
///     itimer://speed?rate=2                 Time Rush at 2× (−60…60)
///     itimer://speed?preset=turbo           named speed preset
///     itimer://speed?off=1                  Time Rush off
///     itimer://jump?epoch=… / ?date=…       jump (like set, logs as jump)
///     itimer://jump?list=1                  list saved custom jumps
///     itimer://schedule?add=…&date=…       schedule an event
///     itimer://schedule?clear=1 / ?list=1   clear / list events
///     itimer://alarm?style=haptic           drift alarm: off|haptic|sound
///     itimer://pair                          self-pair (iOS 27)
///     itimer://pair?status=1                 report records + active route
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
                time.pauseDeepModeIfRunning(reason: "deep link set")
                time.setCustomTime(Date(timeIntervalSince1970: epoch))
                log("Deep link: set clock to epoch \(epoch)")
            } else if let iso = value("date"),
                      let date = ISO8601DateFormatter().date(from: iso) {
                time.setOverrideEnabled(true)
                time.pauseDeepModeIfRunning(reason: "deep link set")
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
            time.pauseDeepModeIfRunning(reason: "deep link offset")
            time.shiftVirtualTime(by: seconds)
            log("Deep link: shifted \(seconds) s")

        case "random":
            let max = value("max").flatMap(Double.init) ?? 86_400
            time.setOverrideEnabled(true)
            time.pauseDeepModeIfRunning(reason: "deep link random")
            let roll = Double.random(in: -max...max)
            time.shiftVirtualTime(by: roll)
            log("Deep link: random jump \(String(format: "%.0f", roll)) s")

        case "deep":
            if value("off") == "1" {
                time.setDeepModeEnabled(false)
            } else if value("step") == "1" {
                time.deepStepNow()
            } else if value("resume") == "1" {
                // Resume after a manual set paused the chaos engine.
                time.resumeDeepModeIfPaused()
                log("Deep link: Deep Mode resumed")
            } else {
                time.setDeepModeEnabled(true)
            }

        case "speed":
            // itimer://speed?rate=2          set the rate directly (−60…60)
            // itimer://speed?preset=turbo     named: frozen|half|normal|fast|turbo|ludicrous|backwards
            // itimer://speed?off=1            Time Rush off
            let s = SettingsStore.shared
            if value("off") == "1" {
                s.timeRushEnabled = false
                time.setTimeRushEnabled(false)
                log("Deep link: Time Rush off")
            } else if let preset = value("preset"),
                      let speed = TimeRushSpeed(presetName: preset) {
                s.rushSpeed = speed
                if !s.timeRushEnabled {
                    s.timeRushEnabled = true
                    time.setTimeRushEnabled(true)
                } else {
                    time.noteRushSpeedChanged()
                }
                log("Deep link: Time Rush \(speed.title)")
            } else if let raw = value("rate").flatMap(Double.init),
                      let speed = TimeRushSpeed(rawValue: raw) {
                s.rushSpeed = speed
                if !s.timeRushEnabled {
                    s.timeRushEnabled = true
                    time.setTimeRushEnabled(true)
                } else {
                    time.noteRushSpeedChanged()
                }
                log("Deep link: Time Rush \(speed.title)")
            } else {
                log("Deep link: speed needs ?rate=…, ?preset=… or ?off=1", failure: true)
            }

        case "jump":
            // itimer://jump?epoch=…    land the clock on an epoch
            // itimer://jump?date=…      ISO-8601 moment
            // itimer://jump?list=1      list saved custom jumps to the log
            if value("list") == "1" {
                let jumps = SettingsStore.shared.customJumps
                for jump in jumps {
                    log("Deep link jump: \(jump.title) — epoch \(Int(jump.epoch))")
                }
                if jumps.isEmpty { log("Deep link jump: no saved jumps") }
                return
            }
            if let epoch = value("epoch").flatMap(Double.init) {
                time.setOverrideEnabled(true)
                time.setCustomTime(Date(timeIntervalSince1970: epoch))
                log("Deep link: jump to epoch \(epoch)")
            } else if let iso = value("date"),
                      let date = ISO8601DateFormatter().date(from: iso) {
                time.setOverrideEnabled(true)
                time.setCustomTime(date)
                log("Deep link: jump to \(iso)")
            } else {
                log("Deep link: jump needs ?epoch=…, ?date=… or ?list=1", failure: true)
            }

        case "schedule":
            // itimer://schedule?add=Title&date=2026-12-25T00:00:00Z&move=1&push=0&alarm=1
            // itimer://schedule?clear=1     itimer://schedule?list=1
            let s = SettingsStore.shared
            if value("clear") == "1" {
                s.scheduledEvents = []
                log("Deep link: schedule cleared")
                return
            }
            if value("list") == "1" {
                for event in s.scheduledEvents {
                    log("Deep link schedule: \(event.title) — fires \(Int(event.fireEpoch))")
                }
                if s.scheduledEvents.isEmpty { log("Deep link schedule: empty") }
                return
            }
            guard let title = value("add"),
                  let iso = value("date"),
                  let fireDate = ISO8601DateFormatter().date(from: iso) else {
                log("Deep link: schedule needs ?add=…&date=… (&clear=1 / &list=1)", failure: true)
                return
            }
            let move = value("move") != "0"
            let push = value("push") == "1"
            let alarm = value("alarm") != "0"
            s.scheduledEvents.append(ScheduledEvent(
                title: title,
                fireEpoch: fireDate.timeIntervalSince1970,
                targetEpoch: fireDate.timeIntervalSince1970,
                movesClock: move, pushesToDevice: push, soundsAlarm: alarm))
            if !s.schedulerEnabled {
                s.schedulerEnabled = true
                time.noteSchedulerStateChanged()
            }
            log("Deep link: scheduled \"\(title)\" at \(iso)")

        case "alarm":
            // itimer://alarm?style=off|haptic|sound
            if let raw = value("style"),
               let style = DriftAlarmStyle(rawValue: raw) {
                SettingsStore.shared.driftAlarmStyle = style
                log("Deep link: drift alarm \(style.title)")
            } else {
                log("Deep link: alarm needs ?style=off|haptic|sound", failure: true)
            }

        case "pair":
            // itimer://pair                      start self-pairing (iOS 27)
            // itimer://pair?status=1              report records + active route
            let s = SettingsStore.shared
            if let method = value("method") {
                log("Deep link: pair?method is gone — pushes now route automatically by whichever credential exists (self-pair record wins, then the imported file)", failure: true)
                return
            }
            if value("status") == "1" {
                let p = PairingStore.shared
                let route = p.rpRecord != nil ? "RSD tunnel (self-pair record)"
                    : (p.record != nil ? "VPN tunnel (pairing file)" : "none")
                log("Deep link pair: route \(route) · file record \(p.record != nil) · self-pair record \(p.rpRecord != nil)")
                return
            }
            guard SettingsStore.supportsSelfPairing else {
                log("Deep link: self-pairing needs iOS 27 (this device: \(SettingsStore.osVersionLabel))", failure: true)
                return
            }
            s.engineMode = .lockdownPairing
            Task { @MainActor in
                do {
                    _ = try await SelfPairingController.shared.startPairing()
                    log("Deep link: self-pairing started — complete the PIN in Settings › Privacy & Security › Developer Mode")
                } catch {
                    log("Deep link: self-pairing failed — \(error.localizedDescription)", failure: true)
                }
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
