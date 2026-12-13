import Foundation
import Combine

/// The three sync engines, exactly as offered in Settings ▸ Routing & Sync Engine.
enum EngineMode: String, Codable, CaseIterable, Identifiable {
    case lockdownPairing = "lockdown"
    case ntpServer       = "ntp"
    case vpnInterceptor = "interceptor"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lockdownPairing: return "Lockdown Pairing File"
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
        if let raw = d.stringArray(forKey: "itimer.ntpDomains"), !raw.isEmpty {
            ntpDomains = raw
        } else {
            ntpDomains = Self.defaultDomains
        }
    }

    // MARK: Derived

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
