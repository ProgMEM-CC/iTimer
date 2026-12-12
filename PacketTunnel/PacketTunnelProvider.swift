import Foundation
import NetworkExtension
import OSLog

/// PacketTunnel network extension (embedded in the merged iTimer build;
/// runs when the signing grants the network-extension entitlement).
///
/// Design: the tunnel claims ONLY the synthetic 198.18.0.0/24 benchmark range
/// (`includeAllNetworks` was dropped from recent SDKs — and it would have cut
/// the device off from the internet when the tunnel has no upstream anyway).
/// DNS settings advertise the tunnel's own resolver and `matchDomains` limits
/// hijacking to the configured NTP domain list. The result:
///
///   • DNS A queries for e.g. `time.apple.com` are answered locally with
///     198.18.0.100, so NTP clients connect to iTimer;
///   • UDP port 123 traffic to that address is answered in-extension with a
///     valid RFC 5905 packet carrying the virtual clock;
///   • everything else (regular browsing, messaging) is untouched — the
///     device keeps full connectivity because the default route stays on the
///     physical interface.
///
/// The virtual-clock anchor and domain list are shared with the main app via
/// the App Group `group.com.itimer.shared` (TunnelSharedState), with
/// `UserDefaults.standard` fallback.
class PacketTunnelProvider: NEPacketTunnelProvider {

    private let log = Logger(subsystem: "com.itimer", category: "packet-tunnel")

    // Virtual clock state (refreshed from the App Group).
    private var targetEpoch: Double = Date().timeIntervalSince1970
    private var anchorUptime: Double = 0
    private var freezeEnabled: Bool = false
    private var domains: [String] = []

    // The overridable method keeps its completion-handler form on every SDK
    // generation (the async variant is a compiler adaptation for *calls* and
    // cannot be overridden). Xcode 26+ SDKs import NSDictionary<NSString *, id>
    // as [String: NSObject] and mark the handler @Sendable; with
    // SWIFT_VERSION=5.0 the [String: Any] form no longer matches, so this
    // override follows the current SDK's declaration verbatim — that is the
    // form the iOS 26.5 SDK declares and what CI builds against.
    override func startTunnel(options: [String: NSObject]? = nil,
                              completionHandler: @escaping @Sendable (Error?) -> Void) {
        Task {
            do {
                try await startTunnelCommon()
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    /// Shared bring-up for both SDK generations: claims only the synthetic
    /// capture range, installs DNS settings and starts the packet loop.
    private func startTunnelCommon() async throws {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.1")
        // MTU is user-configurable (Settings ▸ VPN Interceptor); 1280 is the
        // IPv6 minimum, 1400 the default, larger = less per-packet overhead
        // on the hijacked NTP flows — mirror the TUN presets sing-box offers.
        // NEPacketTunnelNetworkSettings.mtu is an NSNumber (not Int).
        settings.mtu = NSNumber(value: TunnelSharedState.loadMTU())
        // Only the synthetic capture range is routed into the provider, so
        // just the flows it actually handles (hijacked DNS + NTP to
        // 198.18.0.100) enter the tunnel — the default route remains on the
        // physical interface and ordinary connectivity is preserved.
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"],
                                  subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: TunnelSharedState.captureSubnet,
                        subnetMask: "255.255.255.0"),
        ]
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4

        // DNS: advertise our synthetic resolver and match ONLY the NTP
        // domain list — an empty matchDomains entry would hijack every
        // lookup, so the list is used verbatim.
        let dns = NEDNSSettings(servers: TunnelSharedState.dnsServers)
        dns.matchDomains = TunnelSharedState.loadDomains()
        settings.dnsSettings = dns

        reloadSharedState()

        do {
            try await setTunnelNetworkSettings(settings)
        } catch {
            log.error("tunnel settings failed: \(error.localizedDescription)")
            throw error
        }
        log.info("packet tunnel up — capturing \(self.domains.count) NTP domains")
        readPacketsLoop()
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        log.info("packet tunnel stopping: \(reason.rawValue)")
        completionHandler()
    }

    // MARK: Shared state

    private func reloadSharedState() {
        if let anchor = TunnelSharedState.loadAnchor() {
            targetEpoch = anchor.targetEpoch
            anchorUptime = anchor.anchorUptime
        } else {
            anchorUptime = ProcessInfo.processInfo.systemUptime
        }
        freezeEnabled = TunnelSharedState.isFreezeTimeEnabled()
        domains = TunnelSharedState.loadDomains()
    }

    /// The virtual clock as served to NTP clients. Re-reads the shared state
    /// on every call so live changes in the app (new anchor, freeze toggle)
    /// propagate into the extension without a tunnel restart.
    ///
    /// When freeze is enabled the served instant is exactly the anchor epoch,
    /// constant — the spoofed time never advances in this mode either.
    private var virtualNow: Date {
        reloadSharedState()
        if freezeEnabled {
            return Date(timeIntervalSince1970: targetEpoch)
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        return Date(timeIntervalSince1970: targetEpoch + (uptime - anchorUptime))
    }

    // MARK: Packet loop

    private func readPacketsLoop() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            self.handlePackets(packets, protocols: protocols)
            self.readPacketsLoop()
        }
    }

    private func handlePackets(_ packets: [Data], protocols: [NSNumber]) {
        for (packet, proto) in zip(packets, protocols) {
            guard proto.intValue == AF_INET else { continue }   // IPv4 only
            self.handleIPv4Packet(packet)
        }
    }

    /// Parses one IPv4 packet; answers NTP/DNS locally when it belongs to us.
    private func handleIPv4Packet(_ packet: Data) {
        guard packet.count >= 28 else { return }
        let bytes = [UInt8](packet)
        guard bytes[0] & 0xF0 == 0x40 else { return }
        let ihl = Int(bytes[0] & 0x0F) * 4
        guard packet.count >= ihl + 8 else { return }

        let srcIP = (bytes[12], bytes[13], bytes[14], bytes[15])
        let dstIP = (bytes[16], bytes[17], bytes[18], bytes[19])

        guard bytes[9] == 17 else { return }                    // UDP only
        let srcPort = (UInt16(bytes[ihl]) << 8) | UInt16(bytes[ihl + 1])
        let dstPort = (UInt16(bytes[ihl + 2]) << 8) | UInt16(bytes[ihl + 3])
        let payloadStart = ihl + 8
        guard packet.count > payloadStart else { return }
        let payload = packet.subdata(in: payloadStart..<packet.count)

        switch dstPort {
        case 123 where isCaptureAddress(dstIP):
            // NTP request → answer with the virtual clock.
            guard payload.count >= 48 else { return }
            let response = NTPCore.buildResponse(request: payload,
                                                 virtualNow: virtualNow,
                                                 stratum: 1)
            writeUDP(response, source: dstIP, dest: srcIP,
                     srcPort: dstPort, dstPort: srcPort)
            log.debug("answered NTP query from \(self.ipString(srcIP)):\(srcPort)")
        case 53 where isCaptureAddress(dstIP):
            // DNS query → hijack NTP domains to the capture address.
            if let reply = DNSSpoofer.answer(request: payload,
                                            domains: domains,
                                            address: TunnelSharedState.ntpCaptureAddress) {
                writeUDP(reply, source: dstIP, dest: srcIP,
                         srcPort: dstPort, dstPort: srcPort)
            }
        default:
            break
        }
    }

    private func isCaptureAddress(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        ip.0 == 198 && ip.1 == 18
    }

    private func ipString(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> String {
        "\(ip.0).\(ip.1).\(ip.2).\(ip.3)"
    }

    // MARK: Packet writing

    private func writeUDP(_ payload: Data,
                          source: (UInt8, UInt8, UInt8, UInt8),
                          dest: (UInt8, UInt8, UInt8, UInt8),
                          srcPort: UInt16, dstPort: UInt16) {
        let packet = PacketBuilder.ipv4UDP(payload, source: source, dest: dest,
                                           srcPort: srcPort, dstPort: dstPort)
        packetFlow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)])
    }
}

// MARK: - RFC 5905 packet builder (extension-local, no app dependencies)

enum NTPCore {
    static func buildResponse(request: Data, virtualNow: Date, stratum: UInt8) -> Data {
        var out = Data(capacity: 48)
        let req = [UInt8](request)
        let reqVN = (req[0] & 0x38) >> 3
        let vn: UInt8 = reqVN == 0 ? 4 : reqVN
        out.append((0 << 6) | (vn << 3) | 4)      // LI=0, VN, Mode=4 (server)
        out.append(stratum)
        out.append(6)                              // Poll exponent
        out.append(0xEC)                            // Precision
        appendShort(&out, 0.001)
        appendShort(&out, 0.001)
        out.append(contentsOf: [0x4C, 0x4F, 0x43, 0x4C])   // Reference ID "LOCL"
        appendTimestamp(&out, virtualNow)           // Reference
        out.append(request[40..<48])               // Originate (echo)
        appendTimestamp(&out, virtualNow)           // Receive
        appendTimestamp(&out, virtualNow)           // Transmit
        return out
    }

    private static func appendTimestamp(_ out: inout Data, _ date: Date) {
        let ts = ntpTimestamp(from: date)
        withUnsafeBytes(of: ts.bigEndian) { out.append(contentsOf: $0) }
    }

    static func ntpTimestamp(from date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970 + 2_208_988_800.0
        let intPart = UInt64(seconds < 0 ? 0 : seconds)
        let frac = UInt64((seconds - Double(intPart)) * Double(UInt32.max))
        return (intPart << 32) | frac
    }

    private static func appendShort(_ out: inout Data, _ seconds: Double) {
        let intPart = UInt16(seconds)
        let frac = UInt16((seconds - Double(intPart)) * Double(UInt16.max))
        withUnsafeBytes(of: intPart.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: frac.bigEndian) { out.append(contentsOf: $0) }
    }
}

// MARK: - DNS A-record hijacker

enum DNSSpoofer {
    /// Answers a DNS A query when its QNAME matches the domain list; returns
    /// nil when the query is not ours to handle.
    static func answer(request: Data, domains: [String], address: UInt32) -> Data? {
        guard let query = parseQuery(request) else { return nil }
        let name = query.name.lowercased()
        let matched = domains.contains { name == $0.lowercased() }
        if !matched { return nil }
        guard query.qtype == 1 else {
            // Not an A query: reply NXDOMAIN-style empty answer for our names.
            return negativeResponse(request: request)
        }
        return buildAResponse(request: request, address: address)
    }

    private struct ParsedQuery {
        var name: String
        var qtype: UInt16
    }

    private static func parseQuery(_ payload: Data) -> ParsedQuery? {
        guard payload.count >= 12 else { return nil }
        let bytes = [UInt8](payload)
        guard (bytes[2] & 0x80) == 0 else { return nil }   // QR must be 0 (query)
        let qdcount = (Int(bytes[4]) << 8) | Int(bytes[5])
        guard qdcount >= 1 else { return nil }
        var offset = 12
        var labels: [String] = []
        while offset < bytes.count {
            let len = Int(bytes[offset])
            if len == 0 { offset += 1; break }
            guard len <= 63, offset + 1 + len <= bytes.count else { return nil }
            labels.append(String(decoding: bytes[(offset + 1)...(offset + len)], as: UTF8.self))
            offset += 1 + len
        }
        guard offset + 4 <= bytes.count else { return nil }
        let qtype = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        return ParsedQuery(name: labels.joined(separator: "."), qtype: qtype)
    }

    private static func buildAResponse(request: Data, address: UInt32) -> Data {
        let req = [UInt8](request)
        var out = Data()
        out.append(contentsOf: req[0..<2])                    // transaction ID
        out.append(contentsOf: [0x84, 0x00])                  // QR=1, AA=1, RD echoed
        out.append(contentsOf: req[4..<6])                    // QDCOUNT = 1
        out.append(contentsOf: [0x00, 0x01])                  // ANCOUNT = 1
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00])      // NSCOUNT, ARCOUNT
        out.append(contentsOf: req[12...])                   // question verbatim
        out.append(contentsOf: [0xC0, 0x0C])                  // name pointer
        out.append(contentsOf: [0x00, 0x01])                  // TYPE = A
        out.append(contentsOf: [0x00, 0x01])                  // CLASS = IN
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x3C])      // TTL 60 s
        out.append(contentsOf: [0x00, 0x04])                  // RDLENGTH 4
        appendAddress(&out, address)
        return out
    }

    private static func negativeResponse(request: Data) -> Data {
        let req = [UInt8](request)
        var out = Data()
        out.append(contentsOf: req[0..<2])
        out.append(contentsOf: [0x84, 0x03])                  // QR=1, AA=1, NXDOMAIN
        out.append(contentsOf: req[4..<6])                    // QDCOUNT
        out.append(contentsOf: [0x00, 0x00])                  // ANCOUNT = 0
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00])      // NSCOUNT, ARCOUNT
        out.append(contentsOf: req[12...])
        return out
    }

    private static func appendAddress(_ out: inout Data, _ address: UInt32) {
        out.append(UInt8((address >> 24) & 0xFF))
        out.append(UInt8((address >> 16) & 0xFF))
        out.append(UInt8((address >> 8) & 0xFF))
        out.append(UInt8(address & 0xFF))
    }
}

// MARK: - IPv4/UDP packet builder with header checksums

enum PacketBuilder {
    static func ipv4UDP(_ payload: Data,
                        source: (UInt8, UInt8, UInt8, UInt8),
                        dest: (UInt8, UInt8, UInt8, UInt8),
                        srcPort: UInt16, dstPort: UInt16) -> Data {
        var packet = Data(capacity: 28 + payload.count)
        let totalLength = UInt16(28 + payload.count)

        // IPv4 header.
        packet.append(0x45)
        packet.append(0x00)
        withUnsafeBytes(of: totalLength.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0x00, 0x00])               // ID
        packet.append(contentsOf: [0x40, 0x00])               // DF
        packet.append(64)                                      // TTL
        packet.append(17)                                      // protocol UDP
        packet.append(contentsOf: [0x00, 0x00])               // checksum placeholder
        packet.append(contentsOf: [source.0, source.1, source.2, source.3])
        packet.append(contentsOf: [dest.0, dest.1, dest.2, dest.3])

        // UDP header (checksum 0 — legal for IPv4).
        withUnsafeBytes(of: srcPort.bigEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: dstPort.bigEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(payload.count + 8).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0x00, 0x00])

        packet.append(payload)

        // IPv4 header checksum.
        let header = [UInt8](packet.prefix(20))
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < 20 {
            sum += (UInt32(header[i]) << 8) | UInt32(header[i + 1])
            i += 2
        }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        let checksum = UInt16(~sum)
        packet[10] = UInt8(checksum >> 8)
        packet[11] = UInt8(checksum & 0xFF)

        return packet
    }
}
