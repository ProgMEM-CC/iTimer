import Foundation
import Network
import UIKit
import UserNotifications

/// Raises the Local Network permission prompt, which self-pairing needs
/// granted: briefly advertises and browses a throwaway Bonjour service
/// (SideInstaller's pattern; the probe type must be listed in
/// NSBonjourServices or the browse reads as "denied").
@MainActor
final class LocalNetworkAuthorization {
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Bool, Never>?

    func request(timeout: TimeInterval = 30) async -> Bool {
        // Already decided? The probe resolves instantly when granted, so a
        // prior grant makes this cheap; a prior denial reports PolicyDenied at
        // once and we return false without re-prompting (iOS only prompts once).
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            self.continuation = cont

            let params = NWParameters.tcp
            params.includePeerToPeer = true

            let listener = try? NWListener(using: params)
            listener?.service = NWListener.Service(name: "iTimerProbe",
                                                  type: "_itimer-probe._tcp")
            listener?.newConnectionHandler = { $0.cancel() }
            listener?.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    Task { @MainActor in self?.finish(false) }
                }
            }
            self.listener = listener
            listener?.start(queue: .main)

            let browser = NWBrowser(for: .bonjour(type: "_itimer-probe._tcp", domain: nil),
                                    using: params)
            browser.stateUpdateHandler = { _ in
                // A denial eventually shows as a `.waiting` state, but NWError
                // exposes no reliable denial code across SDKs; the timeout
                // below resolves the "never granted" case instead.
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                if !results.isEmpty {
                    Task { @MainActor in self?.finish(true) }
                }
            }
            self.browser = browser
            browser.start(queue: .main)

            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                Task { @MainActor in self?.finish(false) }
            }
        }
    }

    private func finish(_ granted: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        cont.resume(returning: granted)
    }
}

/// Drives the iOS 27 self-pairing flow ("Pair This iPhone", SideInstaller
/// style). One run at a time:
///
/// 1. `startPairing()` checks Local Network permission, then asks the FFI to
///    prepare the host identity (reusing the stored RP record's Ed25519 key
///    and the persisted altIRK so a re-pair keeps prior records working).
/// 2. Swift publishes `_remotepairing-pairable-host._tcp` via NetService and
///    listens on an ephemeral BSD socket — the phone connects to us over
///    Wi-Fi, so no VPN/tunnel is involved at pairing time.
/// 3. The user opens Settings ▸ Privacy & Security ▸ Developer Mode on the
///    phone (NOT "General ▸ Developer"), scrolls to the bottom, and taps the
///    host named "iTimer"; the PIN we surface (in the sheet and as a
///    notification so it survives being backgrounded behind Settings) is
///    entered there. The "Pair with…" entry only appears while iTimer keeps
///    advertising, so the run must survive the app going to the background:
///    a UIKit background task (`beginBackgroundTask`) holds the process alive
///    for the whole flight (side-by-side with the optional audio/location
///    keep-alive), and closing the PIN sheet does NOT cancel the run —
///    SideInstaller's flow keeps pairing even with the app backgrounded.
/// 4. The blocking SRP pair-setup runs on the accepted fd (detached); the
///    updated RP record is stored via `PairingStore.storeRPFile`, ready for
///    clock pushes over the RSD tunnel.
@MainActor
final class SelfPairingController: ObservableObject {
    static let shared = SelfPairingController()

    // MARK: Published state for the UI

    @Published private(set) var isRunning = false
    /// The 6-digit setup PIN once the phone reaches the PIN stage.
    @Published private(set) var pin: String?
    @Published private(set) var statusText = ""

    // MARK: Run state

    private var netService: NetService?
    private var listenerFD: Int32 = -1
    private var cancelled = false
    private static let altIRKKey = "selfPairingHostAltIRK"
    /// UIKit background task keeping the advertisement + listener alive
    /// while the user is inside system Settings. 0 = none active.
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    /// Any operation in flight, which disables the Pair button.
    var isBusy: Bool { isRunning }

    /// Starts a full self-pairing run; resolves with a result message for the
    /// import alert, or throws.
    func startPairing() async throws -> String {
        guard !isRunning else { throw SelfPairingError.busy }
        isRunning = true
        cancelled = false
        pin = nil
        defer { endRun() }

        // 0. Hold the process alive for the whole flight: the user must leave
        //    iTimer to open system Settings, and the Bonjour advertisement +
        //    TCP listener die with the process on suspension. The background
        //    task buys the run the time it needs (30 s – 3 min depending on
        //    system pressure; the optional silent-audio keep-alive extends it
        //    when enabled).
        beginBackgroundHold()
        defer { endBackgroundHold() }

        // 1. Local Network permission — Bonjour and the inbound connection
        //    both need it.
        statusText = "Requesting Local Network…"
        guard await LocalNetworkAuthorization().request() else {
            throw SelfPairingError.localNetworkDenied
        }
        guard !cancelled else { throw CancellationError() }

        // 2. Prepare the host identity (reuses the stored RP record + altIRK).
        statusText = "Preparing pairing host…"
        let pairing = PairingStore.shared
        var handle: UnsafeMutablePointer<ITPairableHost>?
        var serviceId: UnsafeMutablePointer<CChar>?
        var txtPtr: UnsafeMutablePointer<UInt8>?
        var txtLen = 0
        var altIRK = [UInt8](repeating: 0, count: 16)
        let storedIRK = UserDefaults.standard.data(forKey: Self.altIRKKey)

        // The stored IRK must outlive the FFI call; copy to a non-optional
        // local and take its buffer only on the non-nil path.
        let irkArg: [UInt8]? = storedIRK.map { [UInt8]($0) }
        var prepErr: UnsafeMutablePointer<ITFFIError>?
        if let irk = irkArg {
            irk.withUnsafeBufferPointer { irkBuf in
                "iTimer".withCString { name in
                    prepErr = it_pair_host_prepare(name, pairing.rpFileHandle,
                                                   irkBuf.baseAddress,
                                                   &handle, &serviceId, &txtPtr, &txtLen, &altIRK)
                }
            }
        } else {
            "iTimer".withCString { name in
                prepErr = it_pair_host_prepare(name, pairing.rpFileHandle, nil,
                                               &handle, &serviceId, &txtPtr, &txtLen, &altIRK)
            }
        }
        try Self.throwIfError(prepErr)
        guard let host = handle else { throw SelfPairingError.ffi("host prepare returned no handle") }
        defer { it_pair_host_free(host) }
        defer { it_string_free(serviceId) }
        defer { if let txtPtr { it_data_free(txtPtr, txtLen) } }

        // Persist the altIRK the run used (stored or freshly generated) so a
        // previously paired phone recognizes this host next time.
        if storedIRK == nil {
            UserDefaults.standard.set(Data(altIRK), forKey: Self.altIRKKey)
        }

        let serviceName = serviceId.map { String(cString: $0) } ?? "iTimer"
        let txt = Self.parseTXT(Data(bytes: txtPtr ?? UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
                                     count: txtLen))
        // 3. Listen + advertise.
        let port = try startListener()
        advertise(serviceID: serviceName, port: port, txt: txt)
        statusText = "Advertising — open Settings ▸ Privacy & Security ▸ Developer Mode"

        // 4. Wait for the phone's connection (it dials us over Wi-Fi), then
        //    run the SRP pair-setup on its fd.
        let clientFD = try await waitForConnection()
        statusText = "Pairing — enter the PIN in Settings"
        let deviceName = try await acceptOn(fd: clientFD, host: host)

        statusText = "Paired: \(deviceName)"
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                        message: "Self-pairing complete — \(deviceName) (iOS 27 RemotePairing)"))
        return "Paired with \(deviceName). Clock pushes now go through the RSD tunnel — no computer pairing file needed."
    }

    /// Stops an in-flight run (explicit Cancel only — closing the PIN sheet
    /// no longer cancels; see the class doc).
    func cancel() {
        guard isRunning else { return }
        cancelled = true
        if listenerFD >= 0 {
            // Wakes the blocking accept() with an invalid-fd error path.
            shutdown(listenerFD, Int32(SHUT_RDWR))
        }
        pin = nil
        statusText = "Cancelled"
    }

    // MARK: Background hold

    /// Requests a UIKit background task so the run survives the app being
    /// sent to the background while the user opens system Settings. Without
    /// this, iOS suspends the app within seconds and the Bonjour host
    /// disappears from Developer Mode — the "nothing shows up to pair with"
    /// bug. Expiration is logged; the optional audio/location keep-alive can
    /// extend the window.
    private func beginBackgroundHold() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "self-pairing") { [weak self] in
            Task { @MainActor in
                self?.handleBackgroundExpiration()
            }
        }
        SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .info,
                                        message: "Self-pairing background hold started — advertisement stays up while you open Settings"))
    }

    private func handleBackgroundExpiration() {
        SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .failure,
                                        message: "Self-pairing background hold expired — iOS suspended the app. Re-open iTimer and tap Pair again."))
        endBackgroundHold()
    }

    private func endBackgroundHold() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    // MARK: Errors

    enum SelfPairingError: LocalizedError {
        case busy
        case localNetworkDenied
        case ffi(String)

        var errorDescription: String? {
            switch self {
            case .busy:
                return "Pairing is already in progress."
            case .localNetworkDenied:
                return "Local Network permission is off. Enable it in Settings › iTimer › Local Network, then try again."
            case .ffi(let message):
                return message
            }
        }
    }

    // MARK: Internals

    private func endRun() {
        isRunning = false
        stopAdvertising()
    }

    private func stopAdvertising() {
        netService?.stop()
        netService = nil
        if listenerFD >= 0 {
            close(listenerFD)
            listenerFD = -1
        }
    }

    /// Plain BSD TCP listener on an ephemeral port; the FFI needs a real fd,
    /// and NWListener never exposes its sockets.
    private func startListener() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SelfPairingError.ffi("socket() failed: errno \(errno)") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY   // reachable from the phone over Wi-Fi
        addr.sin_port = 0                    // ephemeral
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(fd, 1) == 0 else {
            let e = errno
            close(fd)
            throw SelfPairingError.ffi("listen setup failed: errno \(e)")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            getsockname(fd, UnsafeMutableRawPointer($0).assumingMemoryBound(to: sockaddr.self), &len)
        }
        listenerFD = fd
        return UInt16(bigEndian: bound.sin_port)
    }

    /// Blocks (async) until the phone connects; returns the accepted fd.
    private func waitForConnection() async throws -> Int32 {
        let fd = listenerFD
        guard fd >= 0 else { throw SelfPairingError.ffi("listener closed") }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var clientAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = accept(fd, withUnsafeMutablePointer(to: &clientAddr) {
                    UnsafeMutableRawPointer($0).assumingMemoryBound(to: sockaddr.self)
                }, &len)
                DispatchQueue.main.async {
                    guard let self else {
                        if clientFD >= 0 { close(clientFD) }
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if clientFD < 0 {
                        cont.resume(throwing: SelfPairingError.ffi(
                            self.cancelled ? "cancelled" : "accept() failed: errno \(errno)"))
                        return
                    }
                    cont.resume(returning: clientFD)
                }
            }
        }
    }

    /// Runs the blocking SRP pair-setup on the phone's fd. The PIN callback
    /// hops to the main actor to update the sheet + fire a notification.
    private func acceptOn(fd: Int32, host: UnsafeMutablePointer<ITPairableHost>) async throws -> String {
        // Retained for the C callback's context pointer; released on every
        // completion path below (single release matching the retain).
        let ctx = Unmanaged.passRetained(self).toOpaque()

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var peer = ITPairedDevice(name: nil, model: nil, udid: nil)
                var newFile: UnsafeMutablePointer<ITRpPairingFile>?
                let rc = it_pair_host_accept_fd(host, fd,
                                                { pinC, ctx in
                    let pin = pinC.map { String(cString: $0) } ?? ""
                    let me = Unmanaged<SelfPairingController>.fromOpaque(ctx!).takeUnretainedValue()
                    DispatchQueue.main.async {
                        me.pin = pin
                        me.showPINNotification(pin)
                    }
                }, ctx, &peer, &newFile)

                DispatchQueue.main.async {
                    // The FFI dups the fd; the original stays ours — close it
                    // on every path once accept has returned.
                    defer { close(fd) }
                    defer {
                        it_string_free(peer.name)
                        it_string_free(peer.model)
                        it_string_free(peer.udid)
                        Unmanaged<SelfPairingController>.fromOpaque(ctx).release()
                    }
                    if let rc {
                        if newFile != nil { it_rp_file_free(newFile) }
                        let message = Self.message(of: rc)
                        it_error_free(rc)
                        cont.resume(throwing: SelfPairingError.ffi(message))
                        return
                    }
                    guard let newFile else {
                        cont.resume(throwing: SelfPairingError.ffi("pairing returned no file"))
                        return
                    }
                    do {
                        let name = peer.name.map { String(cString: $0) } ?? "This iPhone"
                        try PairingStore.shared.storeRPFile(handle: newFile, deviceName: name)
                        cont.resume(returning: name)
                    } catch {
                        it_rp_file_free(newFile)
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// Parses the XML-plist TXT blob into a Bonjour TXT dictionary.
    private static func parseTXT(_ data: Data) -> [String: Data] {
        guard let dict = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: String] else {
            return [:]
        }
        return dict.reduce(into: [:]) { acc, pair in
            acc[pair.key] = Data(pair.value.utf8)
        }
    }

    private func advertise(serviceID: String, port: UInt16, txt: [String: Data]) {
        let service = NetService(domain: "", type: "_remotepairing-pairable-host._tcp.",
                                 name: serviceID, port: Int32(port))
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        service.publish()
        netService = service
    }

    /// A notification with the PIN so it stays readable while Settings is in
    /// front. Not fatal when notifications are off — the in-app sheet shows
    /// the PIN too.
    private func showPINNotification(_ pin: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "iTimer pairing PIN"
            content.body = "Enter \(pin) in Settings › Privacy & Security › Developer Mode."
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "selfpairing-pin",
                                             content: content, trigger: nil))
        }
    }

    private static func throwIfError(_ err: UnsafeMutablePointer<ITFFIError>?) throws {
        guard let err else { return }
        let message = Self.message(of: err)
        it_error_free(err)
        throw SelfPairingError.ffi(message)
    }

    private static func message(of err: UnsafeMutablePointer<ITFFIError>) -> String {
        let code = err.pointee.code
        let msg = err.pointee.message.map { String(cString: $0) } ?? ""
        return msg.isEmpty ? "FFI error code \(code)" : msg
    }
}
