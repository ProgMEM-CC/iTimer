import Foundation
import Combine
import SwiftUI

/// Which lockdown route the sync engine takes. `pairingFile` is the classic
/// computer-imported lockdownd record (works on every iOS, 16 through 27);
/// `selfPair` is the iOS 27 RemotePairing route where the phone pairs with
/// iTimer itself and pushes travel the phone's own RSD TLS-PSK tunnel.
///
/// The picker grays `selfPair` out below iOS 27 (the phone's remotepairing
/// listener does not exist there), but `pairingFile` stays selectable on 27
/// so users who already have a computer pairing record can keep using it.
enum PairingMethod: String, Codable, CaseIterable, Identifiable {
    case pairingFile = "file"
    case selfPair    = "self"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pairingFile: return "Pairing File (computer)"
        case .selfPair:    return "Self Pair (this iPhone)"
        }
    }

    var subtitle: String {
        switch self {
        case .pairingFile:
            return "lockdownd over the VPN tunnel with an imported pairing file — iOS 16-27"
        case .selfPair:
            return "iOS 27 RemotePairing — the phone pairs with iTimer; pushes go over its own RSD tunnel"
        }
    }

    /// Minimum iOS that can run this route.
    var requirediOS: Int {
        switch self {
        case .pairingFile: return 16
        case .selfPair:    return 27
        }
    }
}

/// The three sync engines, exactly as offered in Settings ▸ Routing & Sync Engine.
enum EngineMode: String, Codable, CaseIterable, Identifiable {
    case lockdownPairing = "lockdown"
    case ntpServer       = "ntp"
    case vpnInterceptor = "interceptor"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lockdownPairing: return "Lockdown Clock Push"
        case .ntpServer:       return "NTP Server (Port 12300)"
        case .vpnInterceptor:  return "VPN Interceptor"
        }
    }

    var subtitle: String {
        switch self {
        case .lockdownPairing:
            return "lockdownd over StosVPN / LocalDevVPN · free Apple ID"
        case .ntpServer:
            return "Standalone RFC 5905 server · free Apple ID · external proxy"
        case .vpnInterceptor:
            return "Network extension · TrollStore or paid / enterprise signing"
        }
    }

    /// Whether this mode requires the PacketTunnel extension to be present
    /// (it ships in the merged IPA; free-Apple-ID sideload tools strip it).
    var requiresFullBuild: Bool { self == .vpnInterceptor }
}

/// Deep Mode patterns — the chaos engine that keeps changing the time.
///
/// Every pattern rewrites the virtual clock on a timer; all three engine
/// modes (lockdownd pushes, NTP replies, VPN interception) serve whatever
/// the pattern produces, so the whole device follows the chaos.
enum DeepModePattern: String, Codable, CaseIterable, Identifiable {
    /// Teleports to a fresh random offset from real time every tick.
    case shuffle
    /// Small random wobble around the current virtual time.
    case jitter
    /// The clock runs backwards at the configured speed.
    case rewind
    /// The same minute repeats forever, Bill Murray style.
    case groundhog
    /// Teleports to a completely random era between 1970 and 2040.
    case timewarp
    /// Swings back and forth around real time like a pendulum.
    case pendulum

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shuffle:   return "Shuffle — random offsets"
        case .jitter:    return "Jitter — constant wobble"
        case .rewind:    return "Rewind — time runs backwards"
        case .groundhog: return "Groundhog — the same minute repeats"
        case .timewarp:  return "Time Warp — random eras"
        case .pendulum: return "Pendulum — swings around real time"
        }
    }

    var detail: String {
        switch self {
        case .shuffle:
            return "Every tick the clock jumps to a new random offset from real time, up to the magnitude."
        case .jitter:
            return "The clock wobbles by a small random amount around its current reading — never still, never far."
        case .rewind:
            return "The clock moves backwards by the magnitude on every tick, like a tape rewinding."
        case .groundhog:
            return "The clock advances inside one minute, then snaps back to its start — forever."
        case .timewarp:
            return "Every tick teleports to a random date between 1970 and 2040 — full chaos."
        case .pendulum:
            return "The offset swings sinusoidally between +magnitude and −magnitude around real time."
        }
    }

    /// Whether the magnitude picker is meaningful for this pattern.
    var usesMagnitude: Bool {
        switch self {
        case .shuffle, .jitter, .rewind, .pendulum: return true
        case .groundhog, .timewarp:                  return false
        }
    }
}

/// Magnitude choices for Deep Mode, expressed in seconds.
enum DeepMagnitude: Int, Codable, CaseIterable, Identifiable {
    case fiveMinutes = 300
    case oneHour     = 3_600
    case oneDay      = 86_400
    case oneWeek     = 604_800
    case oneYear     = 31_557_600

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .fiveMinutes: return "±5 minutes"
        case .oneHour:     return "±1 hour"
        case .oneDay:      return "±1 day"
        case .oneWeek:     return "±1 week"
        case .oneYear:     return "±1 year"
        }
    }
}

/// Tunnel endpoint presets from Settings ▸ Lockdown Mode.
enum TunnelPreset: String, Codable, CaseIterable, Identifiable {
    case stosDefault   = "stos"
    case localAlt      = "localAlt"
    case loopback      = "loopback"
    case custom        = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stosDefault: return "StosVPN / LocalDevVPN Default"
        case .localAlt:   return "LocalDevVPN Alt Subnet"
        case .loopback:   return "Loopback"
        case .custom:     return "Custom IP:Port"
        }
    }

    var host: String {
        switch self {
        case .stosDefault: return "10.7.0.1"
        case .localAlt:   return "10.7.0.2"
        case .loopback:   return "127.0.0.1"
        case .custom:     return ""
        }
    }

    var port: UInt16 { 62078 }
}

/// RemoteXPC / CoreDevice override for newer iOS versions where plain
/// lockdownd (62078) is superseded. `standard` is the classic TCP 62078 port.
enum LockdownPortMode: String, Codable, CaseIterable, Identifiable {
    case standard
    case remoteXPC

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard:  return "Standard lockdownd (TCP 62078)"
        case .remoteXPC:  return "RemoteXPC / CoreDevice (TCP 62078 over XPC)"
        }
    }

    var port: UInt16 { 62078 }
}

/// Background persistence methods (Option A / B / C).
enum KeepAliveMethod: String, Codable, CaseIterable, Identifiable {
    case silentAudio
    case location
    case hybrid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .silentAudio: return "Silent Audio"
        case .location:    return "Location Services"
        case .hybrid:      return "Hybrid (Audio + Location)"
        }
    }

    var detail: String {
        switch self {
        case .silentAudio:
            return "Inaudible zero-amplitude audio loop keeps the app runnable. Never interrupts your music."
        case .location:
            return "Low-power background location updates with 3 km accuracy."
        case .hybrid:
            return "Both silent audio and location run simultaneously for maximum persistence."
        }
    }
}

/// Which proxy app the routing snippet should be formatted for.
enum ProxyApp: String, Codable, CaseIterable, Identifiable {
    case singBox
    case singBoxMT
    case clash
    case shadowrocket
    case surge
    case stash
    case router

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singBox:       return "sing-box"
        case .singBoxMT:     return "sing-box MT"
        case .clash:         return "Clash / mihomo"
        case .shadowrocket:  return "Shadowrocket"
        case .surge:         return "Surge"
        case .stash:         return "Stash"
        case .router:        return "LAN Router / dnsmasq"
        }
    }

    var formatHint: String {
        switch self {
        case .singBox, .singBoxMT: return "JSON"
        case .clash:               return "YAML"
        default:                   return "INI-style"
        }
    }
}

/// Where the standalone NTP server should listen.
enum NTPBindAddress: String, Codable, CaseIterable, Identifiable {
    case any       = "0.0.0.0"
    case loopback  = "127.0.0.1"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .any:      return "All interfaces (0.0.0.0)"
        case .loopback: return "Loopback only (127.0.0.1)"
        }
    }

    var host: String { rawValue }
}

/// Time Rush speeds: what one real minute feels like on the virtual clock.
/// `rate` is virtual seconds per real second.
enum TimeRushSpeed: Double, Codable, CaseIterable, Identifiable {
    case frozen    = 0.0
    case half      = 0.5
    case normal    = 1.0
    case fast      = 2.0
    case turbo     = 10.0
    case ludicrous = 60.0
    case backwards = -1.0

    var id: Double { rawValue }

    init?(presetName: String) {
        switch presetName.lowercased() {
        case "frozen":    self = .frozen
        case "half":      self = .half
        case "normal":    self = .normal
        case "fast":      self = .fast
        case "turbo":     self = .turbo
        case "ludicrous": self = .ludicrous
        case "backwards": self = .backwards
        default:          return nil
        }
    }

    var title: String {
        switch self {
        case .frozen:    return "Frozen — 0×"
        case .half:      return "Slow — 0.5×"
        case .normal:    return "Normal — 1×"
        case .fast:      return "Fast — 2×"
        case .turbo:     return "Turbo — 10×"
        case .ludicrous: return "Ludicrous — 60×"
        case .backwards: return "Backwards — −1×"
        }
    }

    /// One-line description shown under the picker.
    var detail: String {
        switch self {
        case .frozen:    return "The virtual clock stands still while the world moves on."
        case .half:      return "One virtual minute per two real minutes."
        case .normal:    return "Real time — Time Rush off."
        case .fast:      return "Two virtual minutes per real minute."
        case .turbo:     return "Ten virtual minutes per real minute."
        case .ludicrous: return "One virtual hour per real minute."
        case .backwards: return "The clock runs backwards at real speed."
        }
    }
}

/// A scheduled clock event. `fireEpoch` is in VIRTUAL time — when the
/// virtual clock crosses it, iTimer snaps to `targetEpoch` and (optionally)
/// pushes the new time to the device, plays the alarm and logs the hit.
struct ScheduledEvent: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    /// When to fire, in virtual-clock seconds since 1970.
    var fireEpoch: Double
    /// Where the clock lands when it fires.
    var targetEpoch: Double
    /// Snap the clock to `targetEpoch` on fire; off means alarm only.
    var movesClock: Bool
    /// Push the new reading to the device clock over lockdownd.
    var pushesToDevice: Bool
    /// Play the alarm sound and haptic when it fires.
    var soundsAlarm: Bool
}

/// What happens when a drift event trips the alarm.
enum DriftAlarmStyle: String, Codable, CaseIterable, Identifiable {
    case off
    case haptic
    case hapticAndSound

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:            return "Off"
        case .haptic:         return "Haptic"
        case .hapticAndSound: return "Haptic + sound"
        }
    }
}

/// Theme accent choices. Every color is a system semantic color, so light
/// and dark mode keep their contrast.
enum AccentChoice: String, Codable, CaseIterable, Identifiable {
    case orange, blue, green, pink, purple, teal, red, indigo, mint

    var id: String { rawValue }

    var title: String {
        switch self {
        case .orange: return "Clock orange"
        case .blue:   return "Blue"
        case .green:  return "Green"
        case .pink:   return "Pink"
        case .purple: return "Purple"
        case .teal:   return "Teal"
        case .red:    return "Red"
        case .indigo: return "Indigo"
        case .mint:   return "Mint"
        }
    }

    var color: Color {
        switch self {
        case .orange: return .orange
        case .blue:   return .blue
        case .green:  return .green
        case .pink:   return .pink
        case .purple: return .purple
        case .teal:   return .teal
        case .red:    return .red
        case .indigo: return .indigo
        case .mint:   return .mint
        }
    }
}

/// A user-defined jump target for the Jump To menu.
struct CustomJump: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var epoch: Double
}

/// How the hero clock readout renders its digits.
enum ClockDisplayStyle: String, Codable, CaseIterable, Identifiable {
    case classic
    case bigDigits
    case compact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic:  return "Classic"
        case .bigDigits: return "Big digits"
        case .compact:  return "Compact"
        }
    }

    var detail: String {
        switch self {
        case .classic:  return "Date and time readout with the seconds bar below."
        case .bigDigits: return "Oversized digits for the hero clock, date above."
        case .compact:  return "Smaller readout so more of the page fits on screen."
        }
    }
}

enum SettingsStoreError: Error {
    case invalidPlist(String)
}

/// All user-tunable configuration, persisted through `SharedStore` so the
/// PacketTunnel extension sees the same domain list and virtual clock anchor.
@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    // MARK: Engine

    @Published var engineMode: EngineMode {
        didSet { persist(engineMode.rawValue, "itimer.engineMode") }
    }
    /// Which lockdown route pushes take: iOS 27 self-pairing (RSD) or the
    /// classic pairing file over the tunnel. Selectable per user request.
    @Published var pairingMethod: PairingMethod {
        didSet { persist(pairingMethod.rawValue, "itimer.pairingMethod") }
    }
    @Published var driftThreshold: Double {
        didSet { persist(driftThreshold, "itimer.driftThreshold") }
    }
    @Published var autoSyncOnDrift: Bool {
        didSet { persist(autoSyncOnDrift, "itimer.autoSyncOnDrift") }
    }

    // MARK: Deep Mode

    @Published var deepModeEnabled: Bool {
        didSet { persist(deepModeEnabled, "itimer.deepModeEnabled") }
    }
    @Published var deepPattern: DeepModePattern {
        didSet { persist(deepPattern.rawValue, "itimer.deepPattern") }
    }
    @Published var deepInterval: Int {
        didSet { persist(deepInterval, "itimer.deepInterval") }
    }
    @Published var deepMagnitude: DeepMagnitude {
        didSet { persist(deepMagnitude.rawValue, "itimer.deepMagnitude") }
    }

    // MARK: Lockdown / tunnel

    @Published var tunnelPreset: TunnelPreset {
        didSet { persist(tunnelPreset.rawValue, "itimer.tunnelPreset") }
    }
    @Published var customHost: String {
        didSet { persist(customHost, "itimer.customHost") }
    }
    @Published var customPort: String {
        didSet { persist(customPort, "itimer.customPort") }
    }
    @Published var lockdownPortMode: LockdownPortMode {
        didSet { persist(lockdownPortMode.rawValue, "itimer.lockdownPortMode") }
    }
    /// Self-pairing push endpoint: the phone's own remotepairingdeviced
    /// listener. 49152 is where iOS 27 serves it; tunable because the
    /// listener takes a different port when 49152 is held.
    @Published var rsEndpointHost: String {
        didSet { persist(rsEndpointHost, "itimer.rsEndpointHost") }
    }
    @Published var rsEndpointPort: UInt16 {
        didSet { persist(Int(rsEndpointPort), "itimer.rsEndpointPort") }
    }
    @Published var pushTimeZone: Bool {
        didSet { persist(pushTimeZone, "itimer.pushTimeZone") }
    }
    @Published var timeZoneID: String {
        didSet { persist(timeZoneID, "itimer.timeZoneID") }
    }

    // MARK: NTP server

    @Published var ntpPort: UInt16 {
        didSet { persist(Int(ntpPort), "itimer.ntpPort") }
    }
    @Published var ntpBind: NTPBindAddress {
        didSet { persist(ntpBind.rawValue, "itimer.ntpBind") }
    }
    @Published var ntpStratum: UInt8 {
        didSet { persist(Int(ntpStratum), "itimer.ntpStratum") }
    }

    // MARK: Interceptor

    @Published var interceptorEnabled: Bool {
        didSet { persist(interceptorEnabled, "itimer.interceptorEnabled") }
    }
    /// MTU for the PacketTunnel's synthetic interface. 1280 is the IPv6
    /// minimum; larger values reduce per-packet overhead on the hijacked
    /// NTP flows. sing-box-style TUN presets included.
    @Published var tunnelMTU: Int {
        didSet { persist(tunnelMTU, "itimer.tunnelMTU") }
    }

    // MARK: Background keep-alive

    @Published var backgroundRunEnabled: Bool {
        didSet { persist(backgroundRunEnabled, "itimer.backgroundRunEnabled") }
    }
    @Published var keepAliveMethod: KeepAliveMethod {
        didSet { persist(keepAliveMethod.rawValue, "itimer.keepAliveMethod") }
    }

    // MARK: Display & feel

    /// 24-hour clock in the big readouts.
    @Published var use24Hour: Bool {
        didSet { persist(use24Hour, "itimer.use24Hour") }
    }
    /// Haptic feedback on time-changing actions.
    @Published var hapticsEnabled: Bool {
        didSet { persist(hapticsEnabled, "itimer.hapticsEnabled") }
    }
    /// Hero clock layout variant.
    @Published var clockStyle: ClockDisplayStyle {
        didSet { persist(clockStyle.rawValue, "itimer.clockStyle") }
    }
    /// Thin seconds progress bar under the hero clock.
    @Published var showSecondsBar: Bool {
        didSet { persist(showSecondsBar, "itimer.showSecondsBar") }
    }
    /// Show the "Actual Reference Time" line under the hero clock.
    @Published var showRealClock: Bool {
        didSet { persist(showRealClock, "itimer.showRealClock") }
    }
    /// Technical readout under the hero clock: Unix epoch, hex epoch and
    /// Julian Day Number of the virtual time — the nerd line.
    @Published var showTechnicalReadout: Bool {
        didSet { persist(showTechnicalReadout, "itimer.showTechnicalReadout") }
    }
    /// App tint color, applied to every accent in both tabs.
    @Published var accentChoice: AccentChoice {
        didSet { persist(accentChoice.rawValue, "itimer.accentChoice") }
    }

    // MARK: Time Rush

    /// Time Rush master switch: the virtual clock runs at `rushSpeed`
    /// instead of real speed. Off means exactly 1×.
    @Published var timeRushEnabled: Bool {
        didSet { persist(timeRushEnabled, "itimer.timeRushEnabled") }
    }
    @Published var rushSpeed: TimeRushSpeed {
        didSet { persist(rushSpeed.rawValue, "itimer.rushSpeed") }
    }

    // MARK: Event scheduler

    @Published var schedulerEnabled: Bool {
        didSet { persist(schedulerEnabled, "itimer.schedulerEnabled") }
    }
    /// Sound when a scheduled event fires.
    @Published var schedulerSound: Bool {
        didSet { persist(schedulerSound, "itimer.schedulerSound") }
    }
    @Published var scheduledEvents: [ScheduledEvent] {
        didSet { persistEvents() }
    }

    // MARK: Alarms

    /// Alarm when the device clock drifts from the virtual one.
    @Published var driftAlarmStyle: DriftAlarmStyle {
        didSet { persist(driftAlarmStyle.rawValue, "itimer.driftAlarmStyle") }
    }
    /// Vibrate when a scheduled event fires.
    @Published var eventHaptic: Bool {
        didSet { persist(eventHaptic, "itimer.eventHaptic") }
    }

    // MARK: Custom jumps & dice

    @Published var customJumps: [CustomJump] {
        didSet { persistJumps() }
    }
    /// Dice Roll jump size, in seconds; defaults to the Deep magnitude day.
    @Published var diceMaxSeconds: Int {
        didSet { persist(diceMaxSeconds, "itimer.diceMaxSeconds") }
    }
    /// Add every custom jump to the Jump To menu automatically.
    @Published var customJumpsInMenu: Bool {
        didSet { persist(customJumpsInMenu, "itimer.customJumpsInMenu") }
    }

    // MARK: Domains

    /// NTP domains to spoof / intercept. Default list mirrors Apple & Windows.
    @Published var ntpDomains: [String] {
        didSet { persistDomains() }
    }

    /// Default set used on first launch and by “Restore Defaults”.
    nonisolated static let defaultDomains = [
        "time.apple.com",
        "time.euro.apple.com",
        "time.asia.apple.com",
        "time.windows.com",
        "pool.ntp.org",
        "time.google.com",
    ]

    // MARK: Init

    private init() {
        let d = SharedStore.defaults
        engineMode       = EngineMode(rawValue: d.string(forKey: "itimer.engineMode") ?? "") ?? .lockdownPairing
        // Self-pairing needs iOS 27; fall back to the pairing-file route on
        // older systems (also the default on 27 until the user self-pairs).
        let storedMethod = PairingMethod(rawValue: d.string(forKey: "itimer.pairingMethod") ?? "") ?? .pairingFile
        pairingMethod    = (storedMethod == .selfPair && !Self.supportsSelfPairing)
            ? .pairingFile : storedMethod
        driftThreshold   = d.object(forKey: "itimer.driftThreshold") as? Double ?? 1.5
        autoSyncOnDrift  = d.object(forKey: "itimer.autoSyncOnDrift") as? Bool ?? true
        deepModeEnabled  = d.bool(forKey: "itimer.deepModeEnabled")    // OFF by default
        deepPattern      = DeepModePattern(rawValue: d.string(forKey: "itimer.deepPattern") ?? "") ?? .shuffle
        deepInterval     = d.object(forKey: "itimer.deepInterval") as? Int ?? 10
        deepMagnitude    = DeepMagnitude(rawValue: d.integer(forKey: "itimer.deepMagnitude")) ?? .oneHour
        tunnelPreset     = TunnelPreset(rawValue: d.string(forKey: "itimer.tunnelPreset") ?? "") ?? .stosDefault
        customHost       = d.string(forKey: "itimer.customHost") ?? ""
        customPort       = d.string(forKey: "itimer.customPort") ?? "62078"
        rsEndpointHost   = d.string(forKey: "itimer.rsEndpointHost") ?? "127.0.0.1"
        let storedRSPort = d.integer(forKey: "itimer.rsEndpointPort")
        rsEndpointPort   = storedRSPort > 0 ? UInt16(storedRSPort) : 49152
        lockdownPortMode = LockdownPortMode(rawValue: d.string(forKey: "itimer.lockdownPortMode") ?? "") ?? .standard
        pushTimeZone     = (d.object(forKey: "itimer.pushTimeZone") as? Bool) ?? true
        timeZoneID       = d.string(forKey: "itimer.timeZoneID") ?? TimeZone.current.identifier
        ntpPort          = UInt16(clamping: d.integer(forKey: "itimer.ntpPort") == 0 ? 12300 : d.integer(forKey: "itimer.ntpPort"))
        ntpBind          = NTPBindAddress(rawValue: d.string(forKey: "itimer.ntpBind") ?? "") ?? .loopback
        ntpStratum       = UInt8(clamping: d.object(forKey: "itimer.ntpStratum") as? Int ?? 1)
        interceptorEnabled = d.bool(forKey: "itimer.interceptorEnabled")
        tunnelMTU        = d.object(forKey: "itimer.tunnelMTU") as? Int ?? 1400
        backgroundRunEnabled = d.bool(forKey: "itimer.backgroundRunEnabled") // OFF by default
        keepAliveMethod = KeepAliveMethod(rawValue: d.string(forKey: "itimer.keepAliveMethod") ?? "") ?? .silentAudio
        use24Hour       = (d.object(forKey: "itimer.use24Hour") as? Bool) ?? true
        hapticsEnabled  = (d.object(forKey: "itimer.hapticsEnabled") as? Bool) ?? true
        clockStyle      = ClockDisplayStyle(rawValue: d.string(forKey: "itimer.clockStyle") ?? "") ?? .classic
        showSecondsBar  = (d.object(forKey: "itimer.showSecondsBar") as? Bool) ?? true
        showRealClock   = (d.object(forKey: "itimer.showRealClock") as? Bool) ?? true
        showTechnicalReadout = (d.object(forKey: "itimer.showTechnicalReadout") as? Bool) ?? false
        accentChoice    = AccentChoice(rawValue: d.string(forKey: "itimer.accentChoice") ?? "") ?? .orange
        timeRushEnabled = d.bool(forKey: "itimer.timeRushEnabled")
        rushSpeed       = TimeRushSpeed(rawValue: d.double(forKey: "itimer.rushSpeed")) ?? .fast
        schedulerEnabled = d.bool(forKey: "itimer.schedulerEnabled")
        schedulerSound  = (d.object(forKey: "itimer.schedulerSound") as? Bool) ?? true
        if let data = d.data(forKey: "itimer.scheduledEvents"),
           let events = try? JSONDecoder().decode([ScheduledEvent].self, from: data) {
            scheduledEvents = events
        } else {
            scheduledEvents = []
        }
        driftAlarmStyle = DriftAlarmStyle(rawValue: d.string(forKey: "itimer.driftAlarmStyle") ?? "") ?? .haptic
        eventHaptic     = (d.object(forKey: "itimer.eventHaptic") as? Bool) ?? true
        if let data = d.data(forKey: "itimer.customJumps"),
           let jumps = try? JSONDecoder().decode([CustomJump].self, from: data) {
            customJumps = jumps
        } else {
            customJumps = []
        }
        diceMaxSeconds  = d.object(forKey: "itimer.diceMaxSeconds") as? Int ?? 86_400
        customJumpsInMenu = (d.object(forKey: "itimer.customJumpsInMenu") as? Bool) ?? true
        if let raw = d.stringArray(forKey: "itimer.ntpDomains"), !raw.isEmpty {
            ntpDomains = raw
        } else {
            ntpDomains = Self.defaultDomains
        }
    }

    // MARK: Derived

    /// Whether this device's iOS can run the self-pairing route (27+).
    /// Computed once; every screen reads the same gate.
    nonisolated static let supportsSelfPairing: Bool = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion >= 27
    }()

    /// Label for About / diagnostics rows ("iOS 27.0").
    nonisolated static var osVersionLabel: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "iOS \(v.majorVersion).\(v.minorVersion)"
    }

    /// The currently selected tunnel endpoint (MainActor: reads @Published state).
    var effectiveTunnelEndpoint: (host: String, port: UInt16) {
        switch tunnelPreset {
        case .custom:
            return (customHost.isEmpty ? "10.7.0.1" : customHost,
                    UInt16(customPort) ?? 62078)
        default:
            return (tunnelPreset.host, tunnelPreset.port)
        }
    }

    nonisolated static func loadDomains() -> [String] {
        SharedStore.defaults.stringArray(forKey: "itimer.ntpDomains") ?? SettingsStore.defaultDomains
    }

    // MARK: Persistence helpers

    private func persist(_ value: String, _ key: String) { SharedStore.defaults.set(value, forKey: key) }
    private func persist(_ value: Double, _ key: String) { SharedStore.defaults.set(value, forKey: key) }
    private func persist(_ value: Bool,  _ key: String) { SharedStore.defaults.set(value, forKey: key) }
    private func persist(_ value: Int,   _ key: String) { SharedStore.defaults.set(value, forKey: key) }
    private func persistEvents() {
        if let data = try? JSONEncoder().encode(scheduledEvents) {
            SharedStore.defaults.set(data, forKey: "itimer.scheduledEvents")
        }
    }
    private func persistJumps() {
        if let data = try? JSONEncoder().encode(customJumps) {
            SharedStore.defaults.set(data, forKey: "itimer.customJumps")
        }
    }
    private func persistDomains() {
        SharedStore.defaults.set(ntpDomains, forKey: "itimer.ntpDomains")
    }

    func restoreDefaultDomains() {
        ntpDomains = Self.defaultDomains
    }

    // MARK: Danger zone

    /// Resets every setting to its default. Keeps the imported pairing file
    /// (Keychain) and the virtual clock anchor; the caller decides whether to
    /// also stop engines.
    func resetAllSettings() {
        engineMode = .lockdownPairing
        pairingMethod = .pairingFile
        driftThreshold = 1.5
        autoSyncOnDrift = true
        deepModeEnabled = false
        deepPattern = .shuffle
        deepInterval = 10
        deepMagnitude = .oneHour
        tunnelPreset = .stosDefault
        customHost = ""
        customPort = "62078"
        rsEndpointHost = "127.0.0.1"
        rsEndpointPort = 49152
        lockdownPortMode = .standard
        pushTimeZone = true
        timeZoneID = TimeZone.current.identifier
        ntpPort = 12300
        ntpBind = .loopback
        ntpStratum = 1
        interceptorEnabled = false
        tunnelMTU = 1400
        backgroundRunEnabled = false
        keepAliveMethod = .silentAudio
        use24Hour = true
        hapticsEnabled = true
        clockStyle = .classic
        showSecondsBar = true
        showRealClock = true
        showTechnicalReadout = false
        accentChoice = .orange
        timeRushEnabled = false
        rushSpeed = .fast
        schedulerEnabled = false
        schedulerSound = true
        scheduledEvents = []
        driftAlarmStyle = .haptic
        eventHaptic = true
        customJumps = []
        diceMaxSeconds = 86_400
        customJumpsInMenu = true
        ntpDomains = Self.defaultDomains
        SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .info,
                                        message: "All settings reset to defaults"))
    }
}

/// Parses imported `.txt` / `.json` / `.list` domain files. Accepts one domain
/// per line, JSON arrays of strings, or JSON objects containing a
/// `"domains"` array (keys `domains`, `servers`, `hosts`, `list`).
enum DomainListParser {
    struct ParseResult {
        var domains: [String]
        var hadComments = false
    }

    static func parse(data: Data) -> ParseResult {
        var result = ParseResult(domains: [])

        // JSON branch — try array-of-strings, then object with a list key.
        if let text = String(data: data, encoding: .utf8),
           let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).first,
           trimmed == "{" || trimmed == "[" {
            if let obj = try? JSONSerialization.jsonObject(with: data) {
                var found: [String] = []
                if let arr = obj as? [String] {
                    found = arr
                } else if let dict = obj as? [String: Any] {
                    for key in ["domains", "servers", "hosts", "list", "ntp"] {
                        if let arr = dict[key] as? [String] { found = arr; break }
                        if let arr = dict[key] as? [[String: Any]] {
                            found = arr.compactMap { ($0["domain"] as? String) ?? ($0["host"] as? String) }
                            if !found.isEmpty { break }
                        }
                    }
                }
                result.domains = found.compactMap { sanitize($0) }.filter { !$0.isEmpty }
                return result
            }
        }

        // Plain-text branch: one domain per line, `#` starts a comment.
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return result
        }
        var domains: [String] = []
        for line in text.components(separatedBy: .newlines) {
            var l = line.trimmingCharacters(in: .whitespaces)
            if let hash = l.firstIndex(of: "#") {
                if l[l.startIndex] == "#" { continue }               // full-line comment
                l = String(l[..<hash]).trimmingCharacters(in: .whitespaces)
                result.hadComments = true
            }
            let domain = sanitize(l)
            if !domain.isEmpty { domains.append(domain) }
        }
        result.domains = domains
        return result
    }

    private static func sanitize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "http://", with: "")
        s = s.replacingOccurrences(of: "https://", with: "")
        if let colon = s.firstIndex(of: ":") { s = String(s[..<colon]) }
        s = s.lowercased()
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return s
    }
}
