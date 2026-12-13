import Foundation
import UIKit

/// Orchestrates lockdownd time pushes: manual “Sync Clock Now” taps and
/// automatic re-sync whenever drift exceeds the configured threshold.
///
/// Serialization: at most one flight is in the air at any moment; repeated
/// drift events arriving while a flight is running are coalesced into one
/// queued push that runs immediately after the current flight finishes.
@MainActor
final class LockdownSyncEngine: ObservableObject {
    static let shared = LockdownSyncEngine()

    // MARK: Published state

    @Published private(set) var isSyncing = false
    @Published private(set) var lastResult: ResultSummary?
    @Published private(set) var lastDriftSnapshot: Double = 0

    struct ResultSummary: Equatable {
        var date: Date
        var success: Bool
        var message: String
        var duration: TimeInterval
    }

    private var inFlight = false
    private var pendingDrift: Double?
    private var pollTimer: DispatchSourceTimer?
    private var wasConfigured = false

    // MARK: Failure backoff
    //
    // When a push fails — RSD connection reset, tunnel down, lockdownd
    // refusing — hammering the endpoint once per second only floods the log
    // and burns the battery. Consecutive failures push automatic (drift and
    // queued) pushes onto an exponential schedule: 2, 4, 8 … capped at 60 s.
    // Manual pushes (Sync Clock Now, Test Push, picker applies) always run
    // immediately, and a manual success clears the backoff entirely.

    @Published private(set) var consecutivePushFailures = 0
    @Published private(set) var lastFailureAt: Date?
    @Published private(set) var lastFailureMessage: String?

    /// Automatic pushes wait this long after the last failure (0 = now):
    /// 2, 4, 8, 16 … capped at 60 s.
    private var autoPushBackoffSeconds: TimeInterval {
        guard consecutivePushFailures > 0 else { return 0 }
        let cap: TimeInterval = 60
        return min(TimeInterval(2 << min(consecutivePushFailures - 1, 5)), cap)
    }

    /// Whether an automatic push may run right now.
    private var backoffActive: Bool {
        guard let last = lastFailureAt else { return false }
        return Date().timeIntervalSince(last) < autoPushBackoffSeconds
    }

    /// Seconds until automatic pushes resume (0 = now). For the status row.
    func nextBackoffRemaining() -> TimeInterval {
        guard let last = lastFailureAt else { return 0 }
        return max(0, autoPushBackoffSeconds - Date().timeIntervalSince(last))
    }

    private func recordPushFailure(_ message: String) {
        consecutivePushFailures += 1
        lastFailureAt = Date()
        lastFailureMessage = message
    }

    private func recordPushSuccess() {
        if consecutivePushFailures > 0 {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .info,
                                            message: "Pushes healthy again after \(consecutivePushFailures) failure(s) — backoff cleared"))
        }
        consecutivePushFailures = 0
        lastFailureAt = nil
        lastFailureMessage = nil
    }

    private init() {
        // Observe drift events from TimeManager.
        startPolling()
    }

    deinit {
        pollTimer?.cancel()
    }

    // MARK: Drift handling

    nonisolated func handleDriftEvent(drift: Double) {
        Task { @MainActor in
            self.enqueuePush(reason: "drift \(String(format: "%+.2f", drift)) s",
                             epoch: nil, drift: true)
        }
    }

    // MARK: Public entry points

    /// Manual “Sync Clock Now”. Bypasses the failure backoff — the user
    /// explicitly asked for a push right now.
    func syncNow() async {
        await enqueuePush(reason: "manual", epoch: nil).value
    }

    /// Diagnostic flight for the Test Push button: runs one real push but
    /// writes nothing to the sync log — the result (with the actionable
    /// hint on failure) lands in `lastResult`, which the UI shows right
    /// under the button.
    func testPush() async {
        _ = await enqueuePush(reason: "test push", epoch: nil, silent: true).value
    }

    /// Push a specific epoch (used by quick-shift buttons when the engine is
    /// in lockdown mode so the device clock follows immediately). Manual
    /// intent — bypasses the backoff.
    func push(epoch: Double, reason: String) async {
        await enqueuePush(reason: reason, epoch: epoch).value
    }

    /// Engine settings changed — log the new mode.
    func noteConfigurationChanged() {
        let settings = SettingsStore.shared
        let mode = settings.engineMode.title
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .info,
                                        message: "Routing engine set to \(mode)"))
    }

    // MARK: Internals

    /// One push flight. `drift` pushes are automatic (subject to failure
    /// backoff); everything else — manual, picker apply, quick shift, test —
    /// runs immediately regardless of the backoff.
    private func enqueuePush(reason: String, epoch: Double?, drift: Bool = false,
                             silent: Bool = false) -> Task<Bool, Never> {
        if drift && backoffActive {
            // Backed off after failures — drop this automatic push instead of
            // spamming the endpoint; the next drift tick retries when the
            // window reopens.
            return Task { false }
        }
        if inFlight {
            if drift {
                // Coalesce: queue one follow-up push.
                pendingDrift = epoch ?? TimeManager.shared.currentVirtualNow.timeIntervalSince1970
            }
            return Task { false }
        }
        inFlight = true
        isSyncing = true
        return Task { [weak self] in
            guard let self else { return false }
            let ok = await self.performPush(reason: reason, explicitEpoch: epoch, silent: silent)
            // Drain any push queued while the flight was running.
            while let pending = self.pendingDrift {
                self.pendingDrift = nil
                if !self.backoffActive {
                    _ = await self.performPush(reason: "queued drift",
                                               explicitEpoch: pending, silent: silent)
                }
            }
            self.inFlight = false
            self.isSyncing = false
            return ok
        }
    }

    @discardableResult
    private func performPush(reason: String, explicitEpoch: Double?, silent: Bool = false) async -> Bool {
        let settings = SettingsStore.shared

        // Guard: engine must be in lockdown mode for lockdownd pushes.
        guard settings.engineMode == .lockdownPairing else { return false }

        var ok = false
        // Route 1: Self Pair (iOS 27 RemotePairing). Only taken when the user
        // explicitly chose it in Settings AND an RP record exists; on iOS 27
        // the pairing-file route below stays fully usable as well.
        if settings.pairingMethod == .selfPair {
            guard PairingStore.shared.rpRecord != nil else {
                SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                                message: "Sync skipped — Pairing Method is Self Pair but this iPhone is not self-paired yet"))
                return false
            }
            ok = await pushOverRSD(reason: reason, explicitEpoch: explicitEpoch, silent: silent)
        } else if let record = PairingStore.shared.record {
            // Route 2: Pairing File — classic lockdownd over the VPN tunnel.
            ok = await pushClassic(record: record, reason: reason,
                                   explicitEpoch: explicitEpoch, silent: silent)
        } else if PairingStore.shared.rpRecord != nil {
            // No classic record, but an imported RP pairing file exists —
            // it can only push over the RSD route.
            ok = await pushOverRSD(reason: reason, explicitEpoch: explicitEpoch, silent: silent)
        } else {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Sync skipped — no pairing file imported"))
            return false
        }

        if ok {
            recordPushSuccess()
        } else {
            recordPushFailure(lastResult?.message ?? "push failed")
        }
        return ok
    }

    /// The classic Route 2 body: lockdownd SetValue over StosVPN /
    /// LocalDevVPN with the imported computer pairing record.
    @discardableResult
    private func pushClassic(record: PairingRecord, reason: String,
                             explicitEpoch: Double?, silent: Bool = false) async -> Bool {
        let settings = SettingsStore.shared
        let timeManager = TimeManager.shared

        let tunnel = TunnelMonitor.shared
        if !tunnel.tunnelActive && settings.tunnelPreset != .loopback {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: "Tunnel not detected (utun / 10.7.0.x) — connect StosVPN or LocalDevVPN first",
                                       duration: 0)
            if !silent {
                SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                                message: "Sync skipped — tunnel not detected (utun / 10.7.0.x)"))
            }
            return false
        }

        guard let identity = PairingStore.identity(hostCertificatePEM: record.hostCertificatePEM,
                                                   hostPrivateKeyPEM: record.hostPrivateKeyPEM) else {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: "Host identity in the pairing file is unreadable — re-export the record",
                                       duration: 0)
            if !silent {
                SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                                message: "Sync skipped — host identity in pairing file unreadable"))
            }
            return false
        }

        let endpoint = settings.effectiveTunnelEndpoint
        let epoch = explicitEpoch ?? timeManager.currentVirtualNow.timeIntervalSince1970
        let rootCert = PairingStore.certificate(fromPEM: record.rootCertificatePEM)

        let config = LockdownClient.Config(
            host: endpoint.host,
            port: settings.lockdownPortMode.port,
            identity: identity,
            rootCertificate: rootCert,
            hostID: record.hostID,
            systemBUID: record.systemBUID,
            timeout: 8,
            pushTimeZone: settings.pushTimeZone,
            timeZoneID: settings.timeZoneID,
            useRemoteXPC: settings.lockdownPortMode == .remoteXPC)

        let client = LockdownClient(config: config)
        do {
            let result = try await client.pushTime(epoch: epoch)
            lastResult = ResultSummary(date: Date(), success: true,
                                       message: "lockdownd SetValue OK",
                                       duration: result.duration)
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                            message: "Pushed \(Self.epochString(epoch)) to lockdownd via \(result.host):\(result.port) (\(reason), \(String(format: "%.2f", result.duration)) s)"))
            return true
        } catch {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: error.localizedDescription,
                                       duration: 0)
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "\(reason): \(error.localizedDescription)"))
            return false
        }
    }

    /// Route 1 of the lockdown engine: the phone's own `remotepairingdeviced`
    /// listener (49152 unless the phone moved it), pair-verified with the
    /// self-pairing record, carrying the same SetValue as the classic
    /// client. Blocking FFI call — runs detached.
    ///
    /// A connection reset (the listener tearing the socket down mid-pair-
    /// verify, e.g. right after pairing or when the phone rotates its
    /// listener state) is retried exactly once on a fresh connection before
    /// being reported — a single RST was the most common transient in the
    /// failure storm, and a fresh dial usually clears it.
    @discardableResult
    private func pushOverRSD(reason: String, explicitEpoch: Double?,
                             silent: Bool = false) async -> Bool {
        let settings = SettingsStore.shared
        let epoch = explicitEpoch ?? TimeManager.shared.currentVirtualNow.timeIntervalSince1970
        guard let file = PairingStore.shared.rpFileHandle else {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: "Self-pairing record unreadable — pair again or re-import the file",
                                       duration: 0)
            if !silent {
                SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                                message: "Sync skipped — self-pairing record unreadable"))
            }
            return false
        }
        defer { it_rp_file_free(file) }

        let host = settings.rsEndpointHost
        let port = settings.rsEndpointPort
        let tz: String? = settings.pushTimeZone ? settings.timeZoneID : nil

        func flight() async -> (message: String?, duration: TimeInterval) {
            let started = Date()
            let err: UnsafeMutablePointer<ITFFIError>? = await Task.detached(priority: .userInitiated) {
                host.withCString { hostC in
                    if let tz {
                        tz.withCString { tzC in
                            it_push_time(hostC, port, file, epoch, tzC)
                        }
                    } else {
                        it_push_time(hostC, port, file, epoch, nil)
                    }
                }
            }.value
            let duration = Date().timeIntervalSince(started)
            if let err {
                let message = err.pointee.message.map { String(cString: $0) } ?? "code \(err.pointee.code)"
                it_error_free(err)
                return (message, duration)
            }
            return (nil, duration)
        }

        var attempt = await flight()
        if attempt.message?.contains("ConnectionReset") == true {
            // One fresh-connection retry for resets — the listener drops the
            // first probe often enough that an immediate redial is worth it.
            attempt = await flight()
        }

        if let message = attempt.message {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: Self.rsdFailureHint(message, host: host, port: port),
                                       duration: attempt.duration)
            let logged = "\(reason): RSD push failed — \(message)"
            if !silent {
                SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                                message: logged))
            }
            return false
        }
        lastResult = ResultSummary(date: Date(), success: true,
                                   message: "RSD tunnel SetValue OK",
                                   duration: attempt.duration)
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                        message: "Pushed \(Self.epochString(epoch)) over the RSD tunnel (\(reason), \(String(format: "%.2f", attempt.duration)) s)"))
        return true
    }

    /// Turns a raw RSD error into a diagnosis the user can act on. The
    /// "Connection reset by peer" storm read as an opaque socket error;
    /// this says what to actually check.
    nonisolated private static func rsdFailureHint(_ message: String,
                                                   host: String,
                                                   port: UInt16) -> String {
        if message.contains("ConnectionReset") || message.contains("Connection reset") {
            return "RSD connection reset — the phone refused the pair-verify. "
                + "Re-pair (Settings › Pair This iPhone), confirm the RSD port "
                + "(\(port)) matches the phone's listener, and keep Wi-Fi on."
        }
        if message.contains("connect") {
            return "RSD listener unreachable at \(host):\(port) — check the endpoint below."
        }
        return "RSD push failed — \(message)"
    }

    nonisolated private static func epochString(_ epoch: Double) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: Polling loop (auto-sync safety net)

    /// Even without explicit drift events, evaluate drift 1 Hz and queue a
    /// push when the threshold is crossed (e.g. after the app returns from
    /// background, or when `timed` snaps the clock back).
    private func startPolling() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.itimer.drift"))
        t.schedule(deadline: .now() + 2, repeating: .seconds(2))
        t.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let settings = SettingsStore.shared
                let tm = TimeManager.shared
                guard settings.autoSyncOnDrift, settings.engineMode == .lockdownPairing,
                      tm.overrideEnabled else { return }
                let drift = tm.currentOffsetFromReal
                self.lastDriftSnapshot = drift
                if abs(drift) > settings.driftThreshold {
                    // In freeze mode the frozen epoch is pushed again and again,
                    // holding the device clock pinned at the set date; otherwise
                    // this is the ordinary drift correction. Automatic intent:
                    // subject to the failure backoff.
                    _ = await self.enqueuePush(reason: tm.isFrozen ? "freeze hold" : "drift",
                                              epoch: tm.currentVirtualNow.timeIntervalSince1970,
                                              drift: true)
                }
              }
        }
        t.resume()
        pollTimer = t
    }
}
