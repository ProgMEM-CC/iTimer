import Foundation

/// Self-contained App Group reader for the PacketTunnel extension process.
///
/// Mirrors the key layout of `SharedStore` in the app target but has zero
/// dependencies on UIKit-linked sources, so the extension target stays small.
/// When the `group.com.itimer.shared` App Group is unavailable this falls
/// back to `UserDefaults.standard` — in practice the extension only runs
/// when the signing granted the App Group entitlement.
enum TunnelSharedState {
    static let appGroupID = "group.com.itimer.shared"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    /// `(targetEpoch, anchorUptime)` anchor pair; nil when never written.
    static func loadAnchor() -> (targetEpoch: Double, anchorUptime: Double)? {
        let d = defaults
        guard d.object(forKey: "itimer.targetEpoch") != nil,
              d.object(forKey: "itimer.anchorUptime") != nil else { return nil }
        return (d.double(forKey: "itimer.targetEpoch"), d.double(forKey: "itimer.anchorUptime"))
    }

    /// Freeze flag: when true, the tunnel answers NTP queries with the anchor
    /// epoch exactly as set — the served time never advances.
    static func isFreezeTimeEnabled() -> Bool {
        defaults.bool(forKey: "itimer.freezeTimeOn")
    }

    /// NTP domains whose DNS queries should be hijacked.
    static func loadDomains() -> [String] {
        defaults.stringArray(forKey: "itimer.ntpDomains") ?? [
            "time.apple.com", "time.euro.apple.com", "time.asia.apple.com",
            "time.windows.com", "pool.ntp.org", "time.google.com",
        ]
    }

    /// TUN link MTU (Settings ▸ VPN Interceptor). Default 1400; 1280 is the
    /// IPv6 minimum, sing-box/Clash presets typically sit between the two.
    static func loadMTU() -> Int {
        let stored = defaults.integer(forKey: "itimer.tunnelMTU")
        return (1280...9000).contains(stored) ? stored : 1400
    }

    /// Synthetic IPv4 range used to capture NTP traffic inside the tunnel.
    /// 198.18.0.0/15 is the RFC 2544 benchmark range — never routable on the
    /// real internet, so hijacked answers cannot leak traffic anywhere.
    static let captureSubnet = "198.18.0.0"
    static let capturePrefix: Int = 24

    /// The synthetic address NTP domains resolve to.
    static let ntpCaptureAddress: UInt32 = 0xC6_12_00_64   // 198.18.0.100

    /// Virtual DNS resolver addresses advertised to clients.
    static let dnsServers = ["198.18.0.1", "198.18.0.2"]
}
