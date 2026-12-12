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
    case shadowrocket, surge, stash, router

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shadowrocket: return "Shadowrocket"
        case .surge:        return "Surge"
        case .stash:        return "Stash"
        case .router:       return "LAN Router / dnsmasq"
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

    // MARK: Background keep-alive

    @Published var backgroundRunEnabled: Bool {
        didSet { persist(backgroundRunEnabled, "itimer.backgroundRunEnabled") }
    }
    @Published var keepAliveMethod: KeepAliveMethod {
        didSet { persist(keepAliveMethod.rawValue, "itimer.keepAliveMethod") }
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
        tunnelPreset     = TunnelPreset(rawValue: d.string(forKey: "itimer.tunnelPreset") ?? "") ?? .stosDefault
        customHost       = d.string(forKey: "itimer.customHost") ?? ""
        customPort       = d.string(forKey: "itimer.customPort") ?? "62078"
        lockdownPortMode = LockdownPortMode(rawValue: d.string(forKey: "itimer.lockdownPortMode") ?? "") ?? .standard
        pushTimeZone     = (d.object(forKey: "itimer.pushTimeZone") as? Bool) ?? true
        timeZoneID       = d.string(forKey: "itimer.timeZoneID") ?? TimeZone.current.identifier
        ntpPort          = UInt16(clamping: d.integer(forKey: "itimer.ntpPort") == 0 ? 12300 : d.integer(forKey: "itimer.ntpPort"))
        ntpBind          = NTPBindAddress(rawValue: d.string(forKey: "itimer.ntpBind") ?? "") ?? .loopback
        ntpStratum       = UInt8(clamping: d.object(forKey: "itimer.ntpStratum") as? Int ?? 1)
        interceptorEnabled = d.bool(forKey: "itimer.interceptorEnabled")
        backgroundRunEnabled = d.bool(forKey: "itimer.backgroundRunEnabled") // OFF by default
        keepAliveMethod = KeepAliveMethod(rawValue: d.string(forKey: "itimer.keepAliveMethod") ?? "") ?? .silentAudio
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
