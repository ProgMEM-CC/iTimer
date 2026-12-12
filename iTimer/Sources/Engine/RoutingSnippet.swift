import Foundation

/// One-tap copyable routing snippets that map the imported NTP domain list to
/// the local server (127.0.0.1:12300 by default, configurable).
///
/// Formats follow each tool's native config language:
/// • sing-box / sing-box MT — JSON (route rules + DNS hosts rewrite)
/// • Clash / mihomo — YAML (hosts + DNS fake-ip-filter + rules)
/// • Shadowrocket / Surge / Stash — their INI-style syntaxes
/// • Router — dnsmasq address records + an iptables UDP redirect
enum RoutingSnippet {

    /// Builds a snippet for the chosen proxy / router target.
    static func snippet(for app: ProxyApp, domains: [String], host: String, port: UInt16) -> String {
        switch app {
        case .singBox:
            return singBox(domains: domains, host: host, port: port, mt: false)
        case .singBoxMT:
            return singBox(domains: domains, host: host, port: port, mt: true)
        case .clash:
            return clash(domains: domains, host: host, port: port)
        case .shadowrocket:
            return shadowrocket(domains: domains, host: host, port: port)
        case .surge:
            return surge(domains: domains, host: host, port: port)
        case .stash:
            return stash(domains: domains, host: host, port: port)
        case .router:
            return router(domains: domains, host: host, port: port)
        }
    }

    // MARK: sing-box (JSON) — 1.8+ route rule + DNS action syntax.
    //
    // The MT (multi-transport) variant pins the DNS server to the direct
    // outbound with an explicit UDP transport entry, so NTP resolution stays
    // off any proxied path; the regular variant shares the same body.

    private static func singBox(domains: [String], host: String, port: UInt16, mt: Bool) -> String {
        let domainRules = domains.map { domain in
            """
                {
                    "domain": ["\(domain)"]
                }
            """
        }.joined(separator: ",\n")

        let header = mt
            ? "# iTimer — sing-box (multi-transport) configuration\n"
              + "# Merge into config.json. NTP domains resolve to \(host); their\n"
              + "# UDP/123 flows are answered by iTimer's RFC 5905 server on \(host):\(port).\n"
            : "# iTimer — sing-box configuration\n"
              + "# Merge into config.json. NTP domains resolve to \(host); their\n"
              + "# UDP/123 flows are answered by iTimer's RFC 5905 server on \(host):\(port).\n"

        let dnsServer = """
                  {
                    "type": "udp",
                    "server": "\(host)",
                    "server_port": \(port),
                    "detour": "direct"
                  }
        """

        return """
        \(header){
          "route": {
            "rules": [
        \(domainRules)
            ],
            "final": "proxy"
          },
          "dns": {
            "servers": [
        \(dnsServer)
            ]
          },
          "outbounds": [
            { "type": "direct", "tag": "direct" },
            { "type": "block", "tag": "block" }
          ]
        }
        """
    }

    // MARK: Clash / mihomo (YAML).

    private static func clash(domains: [String], host: String, port: UInt16) -> String {
        let hosts = domains.map { "  \($0): \(host)" }.joined(separator: "\n")
        let rules = domains.map { "DOMAIN,\($0),DIRECT" }.joined(separator: "\n")
        let fakeFilter = domains.map { "  - \($0)" }.joined(separator: "\n")
        return """
        # iTimer — Clash / mihomo configuration
        # Merge into config.yaml. NTP domains resolve to \(host) and their
        # UDP/123 flows are answered by iTimer's RFC 5905 server on \(host):\(port).

        # 1. Static host mappings — the hijack itself.
        hosts:
        \(hosts)

        # 2. Keep NTP hosts out of fake-ip so clients see the real address above.
        dns:
          enable: true
          enhanced-mode: fake-ip
          fake-ip-filter:
        \(fakeFilter)
          nameserver:
            - \(host)

        # 3. Never proxy NTP traffic — pin it to DIRECT so it reaches iTimer.
        rules:
        \(rules)
          - MATCH,DIRECT
        """
    }

    // MARK: Shadowrocket.

    private static func shadowrocket(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["# iTimer — Shadowrocket config",
                     "# Add under [Rule] or import as a rule set."]
        lines += domains.map { "IP-CIDR,\($0)/32,DIRECT,udp-dns" }
        lines.append("")
        lines.append("# Or, in Shadowrocket ▸ DNS, add: \(host):\(port) as the DNS/NTP upstream")
        return lines.joined(separator: "\n")
    }

    // MARK: Surge.

    private static func surge(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["# iTimer — Surge configuration",
                     "[Host]",
                     "* = server:\(host):\(port)"]
        lines += domains.map { "\($0) = \(host)" }
        lines.append("")
        lines.append("[Rule]")
        lines.append("DOMAIN-SET,\(domains.map { $0.uppercased() }.joined(separator: ",")),DIRECT")
        return lines.joined(separator: "\n")
    }

    // MARK: Stash.

    private static func stash(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["# iTimer — Stash override",
                     "rules:"]
        lines += domains.map { "  - DOMAIN,\($0),DIRECT" }
        lines.append("dns:")
        lines.append("  nameserver: \(host):\(port)")
        lines.append("ntpd-override:")
        lines += domains.map { "  - domain: \($0)\n    target: \(host):\(port)" }
        return lines.joined(separator: "\n")
    }

    // MARK: Router / dnsmasq.

    private static func router(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["# iTimer — router / dnsmasq",
                     "# Point NTP at iTimer's server"]
        lines += domains.map { "address=/\($0)/\(host)" }
        lines.append("")
        lines.append("# iptables UDP redirect for NTP")
        lines.append("iptables -t nat -A PREROUTING -p udp --dport 123 -j REDIRECT --to-port \(port)")
        return lines.joined(separator: "\n")
    }
}
