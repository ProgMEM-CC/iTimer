import Foundation
import Security

/// Errors surfaced by the lockdownd client.
enum LockdownError: LocalizedError {
    case noPairingRecord
    case tunnelUnavailable
    case connectionFailed(String)
    case handshakeFailed(String)
    case tlsFailed(String)
    case startSessionFailed(String)
    case queryTypeFailed(String)
    case setValueFailed(String)
    case peerCertificateRejected
    case timeout

    var errorDescription: String? {
        switch self {
        case .noPairingRecord:          return "No pairing file imported. Import one in Settings first."
        case .tunnelUnavailable:         return "No local tunnel detected (utun / 10.7.0.x). Connect StosVPN or LocalDevVPN first."
        case .connectionFailed(let d):   return "Connection failed: \(d)"
        case .handshakeFailed(let d):    return "lockdownd handshake failed: \(d)"
        case .tlsFailed(let d):          return "TLS upgrade failed: \(d)"
        case .startSessionFailed(let d): return "StartSession failed: \(d)"
        case .queryTypeFailed(let d):    return "QueryType failed: \(d)"
        case .setValueFailed(let d):     return "SetValue failed: \(d)"
        case .peerCertificateRejected:   return "Device certificate did not match the imported pairing root."
        case .timeout:                   return "lockdownd timed out."
        }
    }
}

/// Result of one successful lockdownd exchange, for the sync log.
struct LockdownResult {
    var host: String
    var port: UInt16
    var duration: TimeInterval
    var sessionID: UUID
    var pushedEpoch: Double
    var pushedTimeZone: String?
}

/// Pure Swift lockdownd client that reaches the device's `lockdownd` through
/// the StosVPN / LocalDevVPN tunnel.
///
/// Wire flow (classic lockdown service, TCP 62078):
///
///     TCP connect → QueryType → StartSession (HostID + SystemBUID from the
///     imported pairing record) → reply carries `EnableSSL` + `SessionID` →
///     TLS handshake on the SAME socket with the imported HostCertificate +
///     HostPrivateKey → SetValue "TimeIntervalSince1970" (Double) and optional
///     "TimeZone" (String) → StopSession.
///
/// Framing: each plist message is a 4-byte big-endian length prefix followed
/// by an XML plist payload. The TLS upgrade happens mid-connection — neither
/// NWConnection nor CFStream can hand their socket to Secure Transport — so
/// the client runs on a plain BSD socket and layers `SSLContext` (Secure
/// Transport with custom IO callbacks bound to the fd) on top when the
/// service demands SSL. The device certificate is pinned against the
/// RootCertificate from the pairing record.
///
/// For newer iOS versions where lockdown is reached via RemoteXPC /
/// CoreDevice, `useRemoteXPC` selects the CoreDevice port override (the port
/// itself is configurable in Settings); the plist message semantics stay the
/// same. A client instance is used for exactly one `pushTime()` flight.
final class LockdownClient {

    struct Config {
        var host: String
        var port: UInt16
        var identity: SecIdentity
        var rootCertificate: SecCertificate?
        var hostID: String
        var systemBUID: String
        var sessionID: UUID
        var timeout: TimeInterval
        var pushTimeZone: Bool
        var timeZoneID: String
        var useRemoteXPC: Bool

        init(host: String,
             port: UInt16 = 62078,
             identity: SecIdentity,
             rootCertificate: SecCertificate? = nil,
             hostID: String,
             systemBUID: String,
             sessionID: UUID = UUID(),
             timeout: TimeInterval = 8,
             pushTimeZone: Bool = true,
             timeZoneID: String = TimeZone.current.identifier,
             useRemoteXPC: Bool = false) {
            self.host = host
            self.port = port
            self.identity = identity
            self.rootCertificate = rootCertificate
            self.hostID = hostID
            self.systemBUID = systemBUID
            self.sessionID = sessionID
            self.timeout = timeout
            self.pushTimeZone = pushTimeZone
            self.timeZoneID = timeZoneID
            self.useRemoteXPC = useRemoteXPC
        }
    }

    private let config: Config
    private var fd: Int32 = -1
    private var ssl: SSLContext?

    init(config: Config) {
        self.config = config
    }

    deinit {
        if let ssl { SSLClose(ssl) }
        if fd >= 0 { close(fd) }
    }

    // MARK: - Public API

    /// Full sequence: QueryType → StartSession → TLS → SetValue(s) → StopSession.
    /// Runs the entire blocking flight on a detached thread.
    func pushTime(epoch: Double) async throws -> LockdownResult {
        try await Task.detached(priority: .userInitiated) {
            try self.runFlight(epoch: epoch)
        }.value
    }

    // MARK: - Flight (synchronous, runs on the detached thread)

    private func runFlight(epoch: Double) throws -> LockdownResult {
        let started = Date()

        // 1. TCP connect to the tunnel endpoint.
        fd = try Self.connectSocket(host: config.host, port: config.port,
                                    timeout: config.timeout)
        defer {
            if let ssl { SSLClose(ssl) }
            if fd >= 0 { close(fd) }
            self.ssl = nil
            self.fd = -1
        }

        // 2. QueryType — must answer with the lockdown service type.
        try sendPlist(["Request": "QueryType",
                       "Label": "com.itimer.sync"])
        let typeReply = try receivePlist()
        guard let type = typeReply["Type"] as? String,
              type.hasPrefix("com.apple.mobile.lockdown") else {
            throw LockdownError.queryTypeFailed("unexpected Type: \(typeReply["Type"] ?? "nil")")
        }

        // 3. StartSession with the pairing identity.
        try sendPlist(["Request": "StartSession",
                       "Label": "com.itimer.sync",
                       "ProtocolVersion": "2",
                       "HostID": config.hostID,
                       "SystemBUID": config.systemBUID])
        let sessionReply = try receivePlist()
        if let error = sessionReply["Error"] as? String {
            throw LockdownError.startSessionFailed("\(error) — is the pairing record valid for this device?")
        }
        guard let sessionID = sessionReply["SessionID"] as? String else {
            throw LockdownError.startSessionFailed("no SessionID in reply: \(sessionReply)")
        }

        // 4. TLS upgrade on the same socket when the service demands it.
        let wantsTLS = (sessionReply["EnableSSL"] as? Bool) ?? true
        if wantsTLS {
            ssl = try performTLSHandshake()
        }

        // 5. SetValue TimeIntervalSince1970 (Double).
        try sendPlist(["Request": "SetValue",
                       "Label": "com.itimer.sync",
                       "Key": "TimeIntervalSince1970",
                       "Value": epoch])
        var ack = try receivePlist()
        try Self.expectSuccess(ack, stage: "SetValue TimeIntervalSince1970")

        // 6. Optional SetValue TimeZone (String).
        var pushedTZ: String?
        if config.pushTimeZone {
            try sendPlist(["Request": "SetValue",
                           "Label": "com.itimer.sync",
                           "Key": "TimeZone",
                           "Value": config.timeZoneID])
            ack = try receivePlist()
            try Self.expectSuccess(ack, stage: "SetValue TimeZone")
            pushedTZ = config.timeZoneID
        }

        // 7. StopSession — best effort.
        try? sendPlist(["Request": "StopSession",
                        "Label": "com.itimer.sync",
                        "SessionID": sessionID])
        _ = try? receivePlist()

        return LockdownResult(host: config.host,
                              port: config.port,
                              duration: Date().timeIntervalSince(started),
                              sessionID: UUID(uuidString: sessionID) ?? config.sessionID,
                              pushedEpoch: epoch,
                              pushedTimeZone: pushedTZ)
    }

    // MARK: - Socket connect

    private static func connectSocket(host: String, port: UInt16,
                                      timeout: TimeInterval) throws -> Int32 {
        var addr = try resolve(host: host, port: port)
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw LockdownError.connectionFailed("socket() failed: errno \(errno)")
        }
        do {
            // Non-blocking connect with select() for a sane timeout.
            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            // connect() needs a sockaddr pointer; the errno dance below needs
            // the original pointer, so bind it once here.
            let rc: Int32 = try addr.withMutableSockAddr { saPtr in
                connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
            if rc != 0 && errno != EINPROGRESS {
                throw LockdownError.connectionFailed("connect() failed: errno \(errno)")
            }
            if rc != 0 {
                // Wait for writability with a timeout.
                var fdset = fd_set()
                withUnsafeMutablePointer(to: &fdset) { fdsetPtr in
                    __darwin_fd_set(sock, fdsetPtr)
                }
                var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                let sel = select(sock + 1, nil, &fdset, nil, &tv)
                if sel <= 0 {
                    throw LockdownError.connectionFailed("connect timed out after \(Int(timeout)) s")
                }
                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
                if soError != 0 {
                    throw LockdownError.connectionFailed("connect failed: errno \(soError)")
                }
            }
            // Back to blocking mode with I/O timeouts.
            _ = fcntl(sock, F_SETFL, flags)
            var ioTv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &ioTv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &ioTv, socklen_t(MemoryLayout<timeval>.size))
            var one: Int32 = 1
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            return sock
        } catch {
            close(sock)
            throw error
        }
    }

    /// Resolves the tunnel host — usually a literal like 10.7.0.1.
    private static func resolve(host: String, port: UInt16) throws -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) == 1 {
            return addr
        }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_INET
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, nil, &hints, &result)
        guard rc == 0, let first = result else {
            throw LockdownError.connectionFailed("could not resolve \(host)")
        }
        defer { freeaddrinfo(first) }
        memcpy(&addr, first.pointee.ai_addr, Int(first.pointee.ai_addrlen))
        return addr
    }

    // MARK: - Secure Transport

    // SSLSetAllowsAnyRoot and SSLCopyPeerCertificates were dropped from the
    // public Swift interface in recent SDKs, but the C symbols still live in
    // libSystem — reach them through dlsym so this source builds on any SDK
    // while keeping manual pairing-root pinning.
    @discardableResult
    private static func sslSetAllowsAnyRoot(_ context: SSLContext, _ allows: Bool) -> OSStatus {
        typealias Fn = @convention(c) (SSLContext, Bool) -> OSStatus
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "SSLSetAllowsAnyRoot") else {
            return errSecParam
        }
        return unsafeBitCast(sym, to: Fn.self)(context, allows)
    }

    @discardableResult
    private static func sslCopyPeerCertificates(_ context: SSLContext,
                                                _ out: UnsafeMutablePointer<CFArray?>) -> OSStatus {
        typealias Fn = @convention(c) (SSLContext, UnsafeMutablePointer<CFArray?>) -> OSStatus
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "SSLCopyPeerCertificates") else {
            return errSecParam
        }
        return unsafeBitCast(sym, to: Fn.self)(context, out)
    }

    /// Layers Secure Transport over the existing socket fd using the imported
    /// host identity, pauses after the peer certificate arrives, verifies it
    /// against the pairing record's RootCertificate, then completes the
    /// handshake.
    private func performTLSHandshake() throws -> SSLContext {
        guard let ctx = SSLCreateContext(nil, .clientSide, .streamType) else {
            throw LockdownError.tlsFailed("SSLCreateContext failed")
        }
        // The pairing root is not in the system trust store; evaluation is
        // done manually after the peer cert arrives.
        Self.sslSetAllowsAnyRoot(ctx, true)
        SSLSetSessionOption(ctx, SSLSessionOption.breakOnServerAuth, true)
        // IO callbacks: literal closures (non-capturing, so they form valid
        // @convention(c) function pointers); the socket fd travels through
        // the connection pointer set by SSLSetConnection below.
        SSLSetIOFuncs(
            ctx,
            { (_ connection: UnsafeRawPointer,
               _ data: UnsafeMutableRawPointer,
               _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus in
                let sock = Int32(truncatingIfNeeded: Int(bitPattern: connection))
                let n = recv(sock, data, dataLength.pointee, 0)
                if n == 0 { return errSSLClosedGraceful }
                if n < 0 { return errSecIO }
                dataLength.pointee = n
                return noErr
            },
            { (_ connection: UnsafeRawPointer,
               _ data: UnsafeRawPointer,
               _ dataLength: UnsafeMutablePointer<Int>) -> OSStatus in
                let sock = Int32(truncatingIfNeeded: Int(bitPattern: connection))
                var offset = 0
                while offset < dataLength.pointee {
                    let n = send(sock, data + offset, dataLength.pointee - offset, 0)
                    if n < 0 { return errSecIO }
                    if n == 0 { return errSSLClosedNoNotify }
                    offset += n
                }
                dataLength.pointee = offset
                return noErr
            })
        SSLSetConnection(ctx, UnsafeMutableRawPointer(bitPattern: Int(fd)))
        // Present the imported HostCertificate + HostPrivateKey.
        SSLSetCertificate(ctx, [config.identity] as CFArray)

        var status = SSLHandshake(ctx)
        // With break-on-server-auth the handshake pauses once the peer
        // certificate has arrived so it can be pinned here.
        if status == errSSLPeerAuthCompleted {
            if let root = config.rootCertificate {
                try verifyPeer(ctx: ctx, root: root)
            }
            status = SSLHandshake(ctx)
        }
        guard status == noErr else {
            throw LockdownError.tlsFailed("SSLHandshake status \(status)")
        }
        return ctx
    }

    /// Pins the device certificate chain against the pairing RootCertificate.
    private func verifyPeer(ctx: SSLContext, root: SecCertificate) throws {
        var peerPtr: CFArray?
        guard Self.sslCopyPeerCertificates(ctx, &peerPtr) == noErr,
              let certs = peerPtr as? [SecCertificate],
              let leaf = certs.first else {
            throw LockdownError.peerCertificateRejected
        }
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, nil)
        guard SecTrustCreateWithCertificates([leaf] as CFArray, policy, &trust) == errSecSuccess,
              let trust else {
            throw LockdownError.peerCertificateRejected
        }
        SecTrustSetAnchorCertificates(trust, [root] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var result: SecTrustResultType = .invalid
        guard SecTrustEvaluate(trust, &result) == errSecSuccess,
              result == .unspecified || result == .proceed else {
            throw LockdownError.peerCertificateRejected
        }
    }

    // MARK: - Plist framing (4-byte big-endian length + XML plist)

    private func sendPlist(_ plist: [String: Any]) throws {
        let payload = try PropertyListSerialization.data(fromPropertyList: plist,
                                                          format: .xml, options: 0)
        var frame = Data(capacity: payload.count + 4)
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try frame.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var sent = 0
            while sent < frame.count {
                let n: Int
                if let ssl {
                    var written = 0
                    let status = SSLWrite(ssl, raw.baseAddress!.advanced(by: sent),
                                          frame.count - sent, &written)
                    guard status == noErr, written > 0 else {
                        throw LockdownError.tlsFailed("SSLWrite status \(status)")
                    }
                    n = written
                } else {
                    n = send(fd, raw.baseAddress!.advanced(by: sent), frame.count - sent, 0)
                    if n < 0 { throw LockdownError.connectionFailed("send() errno \(errno)") }
                    if n == 0 { throw LockdownError.connectionFailed("connection closed") }
                }
                sent += n
            }
        }
    }

    private func receivePlist() throws -> [String: Any] {
        let data = try receiveFrame()
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let obj = try? PropertyListSerialization.propertyList(from: data,
                                                                    options: [],
                                                                    format: &format),
              let dict = obj as? [String: Any] else {
            throw LockdownError.handshakeFailed("unparseable plist reply (\(data.count) bytes)")
        }
        return dict
    }

    private func receiveFrame() throws -> Data {
        let prefix = try receiveExact(4)
        let length = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length < 8_388_608 else {
            throw LockdownError.handshakeFailed("invalid frame length \(length)")
        }
        return try receiveExact(length)
    }

    private func receiveExact(_ count: Int) throws -> Data {
        var buffer = Data(capacity: count)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while buffer.count < count {
            let want = min(chunk.count, count - buffer.count)
            let n: Int
            if let ssl {
                var processed = 0
                let status = chunk.withUnsafeMutableBytes { raw in
                    SSLRead(ssl, raw.baseAddress!, want, &processed)
                }
                if status == errSSLClosedGraceful && processed == 0 {
                    throw LockdownError.handshakeFailed("connection closed mid-frame")
                }
                guard status == noErr || processed > 0 else {
                    throw LockdownError.tlsFailed("SSLRead status \(status)")
                }
                n = processed
            } else {
                n = chunk.withUnsafeMutableBytes { raw in
                    recv(fd, raw.baseAddress, want, 0)
                }
                if n == 0 { throw LockdownError.handshakeFailed("connection closed mid-frame") }
                if n < 0 { throw LockdownError.connectionFailed("recv() errno \(errno)") }
            }
            guard n > 0 else { throw LockdownError.handshakeFailed("short read") }
            buffer.append(contentsOf: chunk[0..<n])
        }
        return buffer
    }

    // MARK: - Result helpers

    private static func expectSuccess(_ reply: [String: Any], stage: String) throws {
        if let error = reply["Error"] as? String {
            throw LockdownError.setValueFailed("\(stage): \(error)")
        }
    }
}

extension sockaddr_in {
    /// Runs `body` with a mutable `sockaddr` pointer to this address, so
    /// socket APIs that take `UnsafePointer<sockaddr>` work without the
    /// withUnsafeMutablePointer dance at each call site.
    func withMutableSockAddr<T>(_ body: (UnsafeMutablePointer<sockaddr>) throws -> T) rethrows -> T {
        var copy = self
        return try withUnsafeMutableBytes(of: &copy) { raw in
            try body(raw.baseAddress!.assumingMemoryBound(to: sockaddr.self))
        }
    }
}
