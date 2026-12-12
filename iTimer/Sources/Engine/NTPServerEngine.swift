import Foundation
import Network

/// A compliant RFC 5905 NTPv4 server on a configurable unprivileged UDP port
/// (default 12300), serving iTimer's virtual clock.
///
/// Packet layout (48-byte header):
///
///     0                   1                   2                   3
///     0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
///    +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
///    |LI | VN  |Mode|          Stratum         |     Poll    |  Precision   |
///    +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
///    |                         Root Delay                            |
///    |                         Root Dispersion                        |
///    |                         Reference ID                          |
///    |                         Reference Timestamp                   |
///    |                         Originate Timestamp                   |
///    |                         Receive Timestamp                      |
///    |                         Transmit Timestamp                    |
///
/// Replies use LI=0, VN=4, Mode=4 (server), Stratum=1 (configurable),
/// Reference ID "LOCL" and 64-bit NTP-epoch fixed-point timestamps built from
/// the virtual clock, so clients see the spoofed time seamlessly. The Originate
/// Timestamp is echoed from the request so clients can compute round-trip delay.
@MainActor
final class NTPServerEngine: ObservableObject {
    static let shared = NTPServerEngine()

    // MARK: Published state

    @Published private(set) var isRunning = false
    @Published private(set) var boundPort: UInt16 = 0
    @Published private(set) var bindHost: String = ""
    @Published private(set) var requestCount = 0
    @Published private(set) var lastRequestAt: Date?
    @Published private(set) var lastError: String?

    private var listener: NWListener?
    // Constant Sendable queue used for all socket IO; `nonisolated` so
    // `handle`/`receiveLoop` can touch it from any execution context.
    private nonisolated let socketQueue = DispatchQueue(label: "com.itimer.ntp", qos: .userInitiated)

    private init() {
        // Restore persisted counter so the readout survives restarts.
        requestCount = SharedStore.ntpRequestCount()
    }

    deinit {
        listener?.cancel()
    }

    // MARK: Lifecycle

    func start(port: UInt16 = 12300, bind host: String = NTPBindAddress.loopback.host) {
        stop()
        guard port > 0 else {
            lastError = "Invalid port \(port)."
            return
        }

        let params = NWParameters.udp
        // Bind to the configured address (all interfaces or loopback only).
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(rawValue: 12300)!)
        // Allow the port to be reused across quick restarts.
        params.allowLocalEndpointReuse = true

        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            let newSocketQueue = socketQueue
            l.newConnectionHandler = { [weak self] connection in
                self?.socketQueue.async {
                    self?.handle(connection: connection)
                }
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.boundPort = port
                        self.bindHost = host
                        self.lastError = nil
                        SharedStore.appendSyncLog(.init(date: Date(), channel: .ntp, outcome: .success,
                                                        message: "NTP server listening on \(host):\(port)"))
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = error.localizedDescription
                        SharedStore.appendSyncLog(.init(date: Date(), channel: .ntp, outcome: .failure,
                                                        message: "NTP server failed: \(error.localizedDescription)"))
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            l.start(queue: newSocketQueue)
            listener = l
        } catch {
            lastError = error.localizedDescription
            SharedStore.appendSyncLog(.init(date: Date(), channel: .ntp, outcome: .failure,
                                            message: "NTP server start failed: \(error.localizedDescription)"))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if isRunning {
            isRunning = false
            SharedStore.appendSyncLog(.init(date: Date(), channel: .ntp, outcome: .info,
                                            message: "NTP server stopped"))
        }
    }

    func restartIfNeeded(settings: SettingsStore) {
        // Called when settings change while the server should be running.
        guard settings.engineMode == .ntpServer else { return }
        start(port: settings.ntpPort, bind: settings.ntpBind.host)
    }

    // MARK: Request handling
    //
    // Socket IO runs on `socketQueue`; the only MainActor state is the published
    // counter/error, touched via explicit Task { @MainActor } hops.

    private nonisolated func handle(connection: NWConnection) {
        connection.start(queue: socketQueue)
        receiveLoop(connection: connection)
    }

    private nonisolated func receiveLoop(connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                // Routine ICMP/port-unreachable noise is not worth surfacing.
                let desc = error.localizedDescription
                Task { @MainActor in
                    if !desc.contains("Connection refused") {
                        self.lastError = desc
                    }
                }
                connection.cancel()
                return
            }
            guard let data, data.count >= 48 else {
                connection.cancel()   // not an NTP request
                return
            }
            // Capture virtual-clock state on the main actor, then build and
            // send the reply off-main.
            Task { @MainActor in
                self.requestCount += 1
                SharedStore.bumpNTPRequestCount()
                self.lastRequestAt = Date()

                let settings = SettingsStore.shared
                let timeManager = TimeManager.shared
                let virtualNow = timeManager.currentVirtualNow
                let stratum = settings.ntpStratum
                self.socketQueue.async {
                    let packet = Self.buildResponse(request: data,
                                                    virtualNow: virtualNow,
                                                    stratum: stratum)
                    connection.send(content: packet, completion: .contentProcessed { _ in
                        // Keep the connection open for further requests.
                    })
                    self.receiveLoop(connection: connection)
                }
            }
        }
    }

    // MARK: RFC 5905 packet building

    /// Pure function so the packet builder is trivially testable.
    nonisolated static func buildResponse(request: Data,
                                          virtualNow: Date,
                                          stratum: UInt8) -> Data {
        var out = Data(capacity: 48)
        let req = [UInt8](request)

        // LI = 0 (no warning), VN echoed (default 4), Mode = 4 (server).
        let reqVN = (req[0] & 0x38) >> 3                    // client version
        let vn = reqVN == 0 ? 4 : reqVN
        let li: UInt8 = 0
        let firstByte: UInt8 = (li << 6) | (vn << 3) | 4
        out.append(firstByte)
        out.append(stratum & 0xFF)                          // Stratum
        out.append(6)                                      // Poll (2^6 s)
        out.append(0xEC)                                    // Precision (~ -20)

        // Root Delay / Root Dispersion: 1 ms each, NTP short format.
        appendShort(&out, 1.0 / 1000.0)
        appendShort(&out, 1.0 / 1000.0)

        // Reference ID "LOCL" for a local reference clock.
        out.append(contentsOf: [0x4C, 0x4F, 0x43, 0x4C])

        // Reference Timestamp = now (the clock is its own reference).
        appendTimestamp(&out, virtualNow)

        // Originate Timestamp = the client's Transmit Timestamp (bytes 40..43).
        out.append(request[40..<48])

        // Receive Timestamp = virtual now as the datagram arrived.
        appendTimestamp(&out, virtualNow)

        // Transmit Timestamp = virtual now.
        appendTimestamp(&out, virtualNow)

        assert(out.count == 48)
        return out
    }

    /// NTP 64-bit fixed-point timestamp: 32-bit seconds since 1900 + 32-bit
    /// fractional seconds, big-endian.
    nonisolated static func ntpTimestamp(from date: Date) -> UInt64 {
        // NTP epoch (1900-01-01) vs Unix epoch (1970-01-01): 70 years.
        let ntpEpochOffset = 2_208_988_800.0
        let seconds = date.timeIntervalSince1970 + ntpEpochOffset
        let intPart = UInt64(seconds < 0 ? 0 : seconds)
        let fracPart = UInt64((seconds - Double(intPart)) * Double(UInt32.max))
        return (intPart << 32) | fracPart
    }

    private nonisolated static func appendTimestamp(_ out: inout Data, _ date: Date) {
        let ts = ntpTimestamp(from: date)
        withUnsafeBytes(of: ts.bigEndian) { out.append(contentsOf: $0) }
    }

    private nonisolated static func appendShort(_ out: inout Data, _ seconds: Double) {
        // NTP short format: 16-bit seconds + 16-bit fraction.
        let intPart = UInt16(seconds)
        let frac = UInt16((seconds - Double(intPart)) * Double(UInt16.max))
        withUnsafeBytes(of: intPart.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: frac.bigEndian) { out.append(contentsOf: $0) }
    }
}
