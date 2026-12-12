import Foundation
import Network
import UIKit

/// Live monitor of local network interfaces.
///
/// Walks `getifaddrs` looking for `utun*` interfaces and `10.7.0.x` addresses,
/// which is how StosVPN / LocalDevVPN tunnels expose themselves on iOS. The
/// TunnelMonitor also refreshes on `SCNCReachability`-style system notifications
/// (via NWPathMonitor) so the “Local Tunnel Active” badge is live.
@MainActor
final class TunnelMonitor: ObservableObject {
    static let shared = TunnelMonitor()

    // MARK: Published state

    /// `true` when a utun interface with a 10.7.0.x address exists.
    @Published private(set) var tunnelActive = false
    /// All utun interface names found, e.g. ["utun3", "utun4"].
    @Published private(set) var tunnelInterfaces: [String] = []
    /// The 10.7.0.x address discovered on the tunnel, if any.
    @Published private(set) var tunnelAddress: String?
    @Published private(set) var lastScan: Date?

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

    nonisolated static func scanInterfaces() -> (interfaces: [String], address: String?, active: Bool) {
        var ifNames: [String] = []
        var tunnelAddr: String?
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return ([], nil, false)
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            guard let sa = p.pointee.ifa_addr else { continue }
            let name = String(cString: p.pointee.ifa_name)

            if sa.pointee.sa_family == UInt8(AF_INET) {
                var addr = sockaddr_in()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    if ip.hasPrefix("10.7.0.") {
                        tunnelAddr = tunnelAddr ?? ip
                        if name.hasPrefix("utun") && !ifNames.contains(name) {
                            ifNames.append(name)
                        }
                    }
                }
            }
            if sa.pointee.sa_family == UInt8(AF_INET6) {
                if name.hasPrefix("utun") && !ifNames.contains(name) {
                    // IPv6 utun interfaces (AWDL etc.) still indicate a tunnel
                    // device; count them only if we later find a 10.7.0.x addr.
                }
            }
        }
        return (ifNames, tunnelAddr, tunnelAddr != nil)
    }

    func scan() {
        let result = Self.scanInterfaces()
        tunnelInterfaces = result.interfaces
        tunnelAddress = result.address
        tunnelActive = result.active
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
