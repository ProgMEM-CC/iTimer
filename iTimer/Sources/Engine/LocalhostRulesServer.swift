import Foundation
import Network

/// Hosts the Clash / mihomo override document on the loopback interface so
/// Clash's own "Import from URL" can pull iTimer's rules directly — the
/// phone's Clash GUI has no TUN/DNS field editor, and hand-retyping a whole
/// domain list is error-prone. Clash fetches
/// `http://127.0.0.1:9280/itimer-rules.yaml` and applies the mappings.
///
/// The listener binds 127.0.0.1 only (never the LAN — the file is for this
/// phone's Clash, and a loopback bind avoids the local-network privacy
/// prompt entirely). One connection at a time is plenty: Clash fetches once
/// per import.
@MainActor
final class LocalhostRulesServer: ObservableObject {
    static let shared = LocalhostRulesServer()

    /// Fixed, memorable port — Clash needs a stable URL to import from.
    static let port: UInt16 = 9280
    static let path = "/itimer-rules.yaml"
    static var url: String { "http://127.0.0.1:\(port)\(path)" }

    @Published private(set) var isRunning = false

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.itimer.localhostrules")

    private init() {}

    /// Starts serving if not already up. Idempotent — safe to call from
    /// NTP mode entry, app foreground, or the Localhost Rules toggle.
    func start() {
        guard !isRunning else { return }
        do {
            let params = NWParameters.tcp
            // Loopback-only: the document is for THIS phone's Clash.
            if let loopback = IPv4Address("127.0.0.1"),
               let port = NWEndpoint.Port(rawValue: Self.port) {
                params.requiredLocalEndpoint =
                    NWEndpoint.hostPort(host: .ipv4(loopback), port: port)
            }
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                // NW delivers on the server queue; hop to the main actor
                // where the shared-state reads live.
                Task { @MainActor in
                    self?.handle(conn)
                }
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self?.isRunning = true
                    case .failed, .cancelled:
                        self?.isRunning = false
                    default:
                        break
                    }
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            // Port in use (a previous launch's socket lingering) — report
            // but do not crash; Clash may still reach the old listener.
            SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .failure,
                                            message: "Localhost rules server failed to start: \(error.localizedDescription)"))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    // MARK: HTTP serving

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(conn, accumulated: Data())
    }

    private func receiveRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            // End of headers is all an HTTP/1.0-style GET needs; read once.
            if isComplete || buf.range(of: Data("\r\n\r\n".utf8)) != nil || buf.count > 16_384 {
                Task { @MainActor in
                    self.respond(conn, requestHead: String(data: buf.prefix(4_096), encoding: .utf8) ?? "")
                }
            } else {
                self.receiveRequest(conn, accumulated: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, requestHead: String) {
        let settings = SettingsStore.shared
        let yaml = RoutingSnippet.clashOverrideYAML(domains: settings.ntpDomains,
                                                    host: settings.ntpBind.host,
                                                    port: settings.ntpPort)
        let body = Data(yaml.utf8)
        let pathOK = requestHead.split(whereSeparator: \.isNewline).first.map {
            $0.contains(Self.path) || $0.contains("/") && $0.contains("GET")
        } ?? true
        let head = """
        HTTP/1.1 200 OK
        Content-Type: text/yaml; charset=utf-8
        Content-Length: \(body.count)
        Connection: close

        """
        var payload = Data(head.utf8)
        if pathOK { payload.append(body) }
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
