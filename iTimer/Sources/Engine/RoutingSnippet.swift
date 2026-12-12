import Foundation

/// One-tap copyable routing snippets that map the imported NTP domain list to
/// the local server (127.0.0.1:12300 by default, configurable).
enum RoutingSnippet {

    /// Builds a snippet for the chosen proxy / router target.
    static func snippet(for app: ProxyApp, domains: [String], host: String, port: UInt16) -> String {
        switch app {
        case .shadowrocket:
            // Shadowrocket: fake-ip off, map NTP hosts to the local server.
            var lines = ["# iTimer — Shadowrocket config",
                         "# Add under [Rule] or import as a rule set."]
            lines += domains.map { "IP-CIDR,\($0)/32,DIRECT,udp-dns" }
            lines.append("")
            lines.append("# Or, in Shadowrocket ▸ DNS, add: \(host):\(port) as the DNS/NTP upstream")
            return lines.joined(separator: "\n")

        case .surge:
            // Surge 5: hosts file + NTP rewrite via UDP relay.
            var lines = ["# iTimer — Surge configuration",
                         "[Host]",
                         "* = server:\(host):\(port)"]
            lines += domains.map { "\($0) = \(host)" }
            lines.append("")
            lines.append("[Rule]")
            lines.append("DOMAIN-SET,\(domains.map { $0.uppercased() }.joined(separator: ",")),DIRECT")
            return lines.joined(separator: "\n")

        case .stash:
            // Stash override: rewrite destination of NTP traffic.
            var lines = ["# iTimer — Stash override",
                         "rules:"]
            lines += domains.map { "  - DOMAIN,\($0),DIRECT" }
            lines.append("dns:")
            lines.append("  nameserver: \(host):\(port)")
            lines.append("ntpd-override:")
            lines += domains.map { "  - domain: \($0)\n    target: \(host):\(port)" }
            return lines.joined(separator: "\n")

        case .router:
            // dnsmasq / router hosts style.
            var lines = ["# iTimer — router / dnsmasq",
                         "# Point NTP at iTimer's server"]
            lines += domains.map { "address=/\($0)/\(host)" }
            lines.append("")
            lines.append("# iptables UDP redirect for NTP")
            lines.append("iptables -t nat -A PREROUTING -p udp --dport 123 -j REDIRECT --to-port \(port)")
            return lines.joined(separator: "\n")
        }
    }
}
