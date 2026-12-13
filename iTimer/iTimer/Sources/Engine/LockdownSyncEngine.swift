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
            self.enqueuePush(reason: "drift \(String(format: "%+.2f", drift)) s", epoch: nil)
        }
    }

    // MARK: Public entry points

    /// Manual “Sync Clock Now”.
    func syncNow() async {
        await enqueuePush(reason: "manual", epoch: nil).value
    }

    /// Push a specific epoch (used by quick-shift buttons when the engine is
    /// in lockdown mode so the device clock follows immediately).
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

    private func enqueuePush(reason: String, epoch: Double?) -> Task<Void, Never> {
        if inFlight {
            // Coalesce: queue one follow-up push.
            pendingDrift = epoch ?? TimeManager.shared.currentVirtualNow.timeIntervalSince1970
            return Task { }
        }
        inFlight = true
        isSyncing = true
        return Task { [weak self] in
            guard let self else { return }
            await self.performPush(reason: reason, explicitEpoch: epoch)
            // Drain any push queued while the flight was running.
            while let pending = self.pendingDrift {
                self.pendingDrift = nil
                await self.performPush(reason: "queued drift", explicitEpoch: pending)
            }
            self.inFlight = false
            self.isSyncing = false
        }
    }

    private func performPush(reason: String, explicitEpoch: Double?) async {
        let settings = SettingsStore.shared
        let timeManager = TimeManager.shared

        // Guard: engine must be in lockdown mode for lockdownd pushes.
        guard settings.engineMode == .lockdownPairing else { return }

        // Route 1: iOS 27 self-pairing record — push over the RSD TLS-PSK
        // tunnel the phone itself serves. Needs no VPN and no classic pair
        // record; the phone's remote-pairing listener does the verifying.
        if PairingStore.shared.rpRecord != nil {
            await pushOverRSD(reason: reason, explicitEpoch: explicitEpoch)
            return
        }

        guard let record = PairingStore.shared.record else {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Sync skipped — no pairing file imported"))
            return
        }

        let tunnel = TunnelMonitor.shared
        if !tunnel.tunnelActive && settings.tunnelPreset != .loopback {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Sync skipped — tunnel not detected (utun / 10.7.0.x)"))
            return
        }

        guard let identity = PairingStore.identity(hostCertificatePEM: record.hostCertificatePEM,
                                                   hostPrivateKeyPEM: record.hostPrivateKeyPEM) else {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Sync skipped — host identity in pairing file unreadable"))
            return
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
        } catch {
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: error.localizedDescription,
                                       duration: 0)
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "\(reason): \(error.localizedDescription)"))
        }
    }

    /// Route 2 of the lockdown engine: the phone's own `remotepairingdeviced`
    /// listener (49152 unless the phone moved it), pair-verified with the
    /// self-pairing record, carrying the same SetValue as the classic
    /// client. Blocking FFI call — runs detached.
    private func pushOverRSD(reason: String, explicitEpoch: Double?) async {
        let settings = SettingsStore.shared
        let epoch = explicitEpoch ?? TimeManager.shared.currentVirtualNow.timeIntervalSince1970
        guard let file = PairingStore.shared.rpFileHandle else {
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Sync skipped — self-pairing record unreadable"))
            return
        }
        defer { it_rp_file_free(file) }

        let host = settings.rsEndpointHost
        let port = settings.rsEndpointPort
        let tz: String? = settings.pushTimeZone ? settings.timeZoneID : nil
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
            lastResult = ResultSummary(date: Date(), success: false,
                                       message: message, duration: duration)
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "\(reason): RSD push failed — \(message)"))
        } else {
            lastResult = ResultSummary(date: Date(), success: true,
                                       message: "RSD tunnel SetValue OK",
                                       duration: duration)
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                            message: "Pushed \(Self.epochString(epoch)) over the RSD tunnel (\(reason), \(String(format: "%.2f", duration)) s)"))
        }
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
                    // this is the ordinary drift correction.
                    await self.push(epoch: tm.currentVirtualNow.timeIntervalSince1970,
                                    reason: tm.isFrozen ? "freeze hold" : "drift")
                }
              }
        }
        t.resume()
        pollTimer = t
    }
}
