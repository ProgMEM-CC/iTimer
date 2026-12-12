import Foundation
import Network
import UIKit

/// Live monitor of local network interfaces.
///
/// Walks `getifaddrs` looking for `utun*` interfaces. The 10.7.0.x subnets are
/// how StosVPN / LocalDevVPN expose their lockdown forwarder, so those earn the
/// "lockdown tunnel" badge; any OTHER utun with an IPv4 address (sing-box,
/// Clash/mihomo, Surge, WireGuard, Tailscale all create utun devices with
/// their own subnets) is reported as a generic active tunnel with its
/// address and link MTU — the "sing box MT too" visibility. The TunnelMonitor
/// also refreshes on network path changes (via NWPathMonitor) so the badges
/// are live.
@MainActor
final class TunnelMonitor: ObservableObject {
    static let shared = TunnelMonitor()

    // MARK: Published state

    /// `true` when a utun interface with a 10.7.0.x address exists.
    @Published private(set) var tunnelActive = false
    /// All utun interface names found, e.g. ["utun3", "utun4"].
    @Published private(set) var tunnelInterfaces: [String] = []
    /// The 10.7.0.x address discovered on the lockdown tunnel, if any.
    @Published private(set) var tunnelAddress: String?
    /// `true` when ANY utun carries an IPv4 address (sing-box, Clash, etc.).
    @Published private(set) var anyTunnelActive = false
    /// Every discovered utun with its IPv4 address and link MTU.
    @Published private(set) var tunnelDetails: [TunnelInfo] = []
    @Published private(set) var lastScan: Date?

    /// One discovered tunnel interface.
    struct TunnelInfo: Identifiable, Equatable {
        let id: String          // interface name, e.g. "utun4"
        let address: String     // first IPv4 address on the interface
        let mtu: Int            // link MTU from the interface flags
        let isLockdown: Bool    // 10.7.0.x — StosVPN / LocalDevVPN
    }

    private var pathMonitor: NWPathMonitor?
    private var scanTimer: DispatchSourceTimer?

    private init() {
        scan()
        startMonitoring()
    }

    deinit {
        pathMonitor?.cancel()
        scanTimer?.cancel()
    }

    // MARK: Scanning

    nonisolated static func scanInterfaces() -> (lockdown: [TunnelInfo], all: [TunnelInfo]) {
        var byName: [String: (address: String, mtu: Int)] = [:]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return ([], [])
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            guard let sa = p.pointee.ifa_addr else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("utun") else { continue }
            // On Darwin `ifa_data` points at `struct if_data`; `ifi_mtu` is
            // the link MTU (what sing-box / Clash configure as their TUN MTU).
            let mtu = p.pointee.ifa_data.map { Int($0.withMemoryRebound(to: if_data.self, capacity: 1) {
                $0.pointee.ifi_mtu
            }) } ?? 0

            if sa.pointee.sa_family == UInt8(AF_INET) {
                var addr = sockaddr_in()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    if byName[name] == nil {
                        byName[name] = (ip, mtu)
                    }
                }
            }
        }

        let all = byName.map { name, info in
            TunnelInfo(id: name, address: info.address, mtu: info.mtu,
                       isLockdown: info.address.hasPrefix("10.7.0."))
        }.sorted { $0.id < $1.id }
        let lockdown = all.filter { $0.isLockdown }
        return (lockdown, all)
    }

    func scan() {
        let result = Self.scanInterfaces()
        tunnelInterfaces = result.all.map { $0.id }
        tunnelAddress = result.lockdown.first?.address
        tunnelActive = !result.lockdown.isEmpty
        anyTunnelActive = !result.all.isEmpty
        tunnelDetails = result.all
        lastScan = Date()
    }

    // MARK: Continuous monitoring

    private func startMonitoring() {
        // Network path changes (Wi-Fi ↔ cellular, VPN coming up) trigger a rescan.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.scan()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.itimer.tunnelmon"))
        pathMonitor = monitor

        // Periodic safety rescan every 5 s while the app is foregrounded.
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.itimer.tunnelscan"))
        t.schedule(deadline: .now() + 5, repeating: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard UIApplication.shared.applicationState == .active else { return }
                self.scan()
            }
        }
        t.resume()
        scanTimer = t
    }
}
