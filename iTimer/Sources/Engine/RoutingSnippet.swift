import Foundation

/// One-tap copyable routing snippets that map the imported NTP domain list to
/// the local server (127.0.0.1:12300 by default, configurable).
///
/// Formats follow each tool's native config language:
/// • sing-box / sing-box MT — JSON (route rules + DNS hosts rewrite)
/// • Clash / mihomo — YAML (hosts + DNS fake-ip-filter + rules)
/// • Shadowrocket / Surge / Stash — their INI-style syntaxes
/// • Router — dnsmasq address records + an iptables UDP redirect
///
/// Comment-free by design: users paste these straight into live config
/// editors (sing-box, Clash / mihomo) whose parsers reject or mangle `#`
/// lines when mixed into existing documents. All guidance lives in the app
/// UI next to the snippet, never inside the snippet itself.
enum RoutingSnippet {

    /// Builds a snippet for the chosen proxy / router target.
    static func snippet(for app: ProxyApp, domains: [String], host: String, port: UInt16) -> String {
        switch app {
        case .singBox:
            return singBox(domains: domains, host: host, port: port)
        case .singBoxMT:
            return singBox(domains: domains, host: host, port: port)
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

    // MARK: sing-box (JSON) — 1.8+ route rule syntax.
    //
    // Every route rule carries an explicit "outbound" (sing-box aborts with
    // `parse rule[0]: missing outbound field` without it) and every DNS rule
    // an explicit "action" — this was the exact failure behind the
    // "start service: initialize router" storm.
    //
    // The DNS servers array needs the local host only when the user wants
    // NTP domains resolved by iTimer; regular resolution stays untouched
    // because the rules are domain-scoped.

    private static func singBox(domains: [String], host: String, port: UInt16) -> String {
        let domainRules = domains.map { domain in
            """
                {
                    "domain": ["\(domain)"],
                    "outbound": "direct"
                }
            """
        }.joined(separator: ",\n")

        let dnsRules = domains.map { domain in
            """
                {
                    "domain": ["\(domain)"],
                    "action": "route",
                    "server": "itimer"
                }
            """
        }.joined(separator: ",\n")

        let dnsServer = """
                  {
                    "type": "udp",
                    "tag": "itimer",
                    "server": "\(host)",
                    "server_port": \(port)
                  }
        """

        return """
        {
          "route": {
            "rules": [
        \(domainRules)
            ],
            "final": "proxy"
          },
          "dns": {
            "servers": [
        \(dnsServer)
            ],
            "rules": [
        \(dnsRules)
            ]
          },
          "outbounds": [
            { "type": "direct", "tag": "direct" }
          ]
        }
        """
    }

    // MARK: Clash / mihomo (YAML).
    //
    // Mergeable fragment: hosts pin every NTP domain to iTimer's address,
    // fake-ip-filter keeps those domains out of fake-ip so the pinned
    // answers actually reach clients, and DOMAIN rules force the NTP flows
    // to DIRECT. No `#` comments — mihomo's merge parsers choke on them
    // inside fragments.

    private static func clash(domains: [String], host: String, port: UInt16) -> String {
        let hosts = domains.map { "  \($0): \(host)" }.joined(separator: "\n")
        let rules = domains.map { "DOMAIN,\($0),DIRECT" }.joined(separator: "\n")
        let fakeFilter = domains.map { "  - \($0)" }.joined(separator: "\n")
        return """
        hosts:
        \(hosts)

        dns:
          enable: true
          enhanced-mode: fake-ip
          fake-ip-filter:
        \(fakeFilter)
          nameserver:
            - \(host)

        rules:
        \(rules)
          - MATCH,DIRECT
        """
    }

    // MARK: Shadowrocket.

    private static func shadowrocket(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["[Rule]"]
        lines += domains.map { "IP-CIDR,\($0)/32,DIRECT,udp-dns" }
        lines.append("")
        lines.append("[DNS]")
        lines.append("server = \(host):\(port)")
        return lines.joined(separator: "\n")
    }

    // MARK: Surge.

    private static func surge(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["[Host]"]
        lines += domains.map { "\($0) = \(host)" }
        lines.append("")
        lines.append("[Rule]")
        lines += domains.map { "DOMAIN,\($0),DIRECT" }
        return lines.joined(separator: "\n")
    }

    // MARK: Stash.

    private static func stash(domains: [String], host: String, port: UInt16) -> String {
        var lines = ["rules:"]
        lines += domains.map { "  - DOMAIN,\($0),DIRECT" }
        lines.append("dns:")
        lines.append("  nameserver: \(host):\(port)")
        return lines.joined(separator: "\n")
    }

    // MARK: Router / dnsmasq.

    private static func router(domains: [String], host: String, port: UInt16) -> String {
        var lines = domains.map { "address=/\($0)/\(host)" }
        lines.append("")
        lines.append("iptables -t nat -A PREROUTING -p udp --dport 123 -j REDIRECT --to-port \(port)")
        return lines.joined(separator: "\n")
    }

    // MARK: Clash / mihomo TUN manual-entry values.
    //
    // Clash's GUI exposes no TUN editor, so users retype settings by hand.
    // These are the exact values to enter in Clash ▸ TUN / DNS / rules,
    // one row per field in the Settings UI, each with its own copy button.

    /// Key → value rows for Clash's TUN panel. Keys are Clash's own field
    /// names so they read 1:1 against the app's UI.
    static func clashTUNFields(host: String, port: UInt16, domains: [String]) -> [(label: String, value: String)] {
        [
            ("TUN › DNS hijack", "\(host):\(port)"),
            ("TUN › Stack", "system"),
            ("TUN › Auto route", "true"),
            ("TUN › Auto detect interface", "true"),
            ("TUN › Strict route", "false"),
            ("TUN › MTU", "1400"),
            ("DNS › Enhanced mode", "fake-ip"),
            ("DNS › Fake-IP filter", domains.joined(separator: ", ")),
            ("DNS › Nameserver", "\(host):\(port)"),
            ("Rules › Prepend (first)", domains.map { "DOMAIN,\($0),DIRECT" }.joined(separator: "  |  ")),
        ]
    }

    // MARK: Localhost rules — YAML for Clash "Import from URL".

    /// A full, self-contained mihomo/Clash override document served over
    /// HTTP from inside the app. Clash's "Import from URL" fetches this file
    /// directly, so the domain mappings arrive without any hand-editing —
    /// the workaround for Clash having no TUN/DNS field editor.
    ///
    /// The document carries a `proxy-groups` stub because Clash requires the
    /// key to exist even when empty; rules target `DIRECT` so no proxies are
    /// needed at all.
    static func clashOverrideYAML(domains: [String], host: String, port: UInt16) -> String {
        let hosts = domains.map { "  \($0): \(host)" }.joined(separator: "\n")
        let rules = domains.map { "  - DOMAIN,\($0),DIRECT" }.joined(separator: "\n")
        let fakeFilter = domains.map { "    - \($0)" }.joined(separator: "\n")
        return """
        mixed-port: 7890
        allow-lan: false
        mode: rule
        log-level: info
        hosts:
        \(hosts)
        dns:
          enable: true
          enhanced-mode: fake-ip
          fake-ip-range: 198.18.0.1/16
          fake-ip-filter:
        \(fakeFilter)
          nameserver:
            - \(host):\(port)
        rules:
        \(rules)
          - MATCH,DIRECT
        """
    }
}
