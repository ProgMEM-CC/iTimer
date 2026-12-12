import Foundation
import Combine
import UIKit

/// The live-advancing (or frozen) virtual clock.
///
/// Core design: the offset between the custom date/time and `systemUptime` is
/// captured once as an anchor pair `(targetEpoch, anchorUptime)` and persisted.
/// The virtual clock is then always reconstructed as
///
///     virtualNow = targetEpoch + (systemUptime - anchorUptime)
///
/// `systemUptime` keeps ticking while the app is backgrounded or the screen is
/// locked, so the virtual clock advances smoothly across backgrounding with no
/// accumulation error and no dependency on wall-clock time (which iOS's `timed`
/// daemon may snap back at any moment). A `DispatchSourceTimer` drives
/// per-second publishes for the UI; `TimelineView` additionally re-renders
/// text under the user's finger. Drift detection compares the *real* system
/// wall clock against the virtual one so `LockdownSyncEngine` can push a
/// correction over lockdownd when iOS snaps back.
///
/// Freeze mode: when `freezeEnabled` is ON the virtual clock stops advancing
/// entirely — every reader (`currentVirtualNow`, NTP replies, lockdownd pushes,
/// packet-tunnel answers) reports the set date/time exactly, unchanged, for
/// all three engine modes. Turning freeze OFF re-anchors the clock at the
/// frozen instant so it resumes advancing from there.
///
/// Deep Mode: an optional chaos engine that keeps re-anchoring the clock to
/// changing random values while enabled. Each tick of the deep timer applies
/// the configured pattern (shuffle / jitter / rewind / groundhog / timewarp /
/// pendulum); because every engine mode simply reads `currentVirtualNow`,
/// the chaos propagates to lockdownd pushes, NTP replies and VPN
/// interception with no further wiring. The deep timer pauses while freeze
/// is on (freeze wins — the pinned instant is the point) and restores
/// afterwards.
@MainActor
final class TimeManager: ObservableObject {
    static let shared = TimeManager()

    // MARK: Published state

    /// Master toggle: when ON, the rest of the app behaves as if "now" were the
    /// spoofed time (readouts, NTP replies, lockdownd pushes).
    @Published private(set) var overrideEnabled: Bool

    /// Freeze mode: when ON the spoofed clock does not advance from the set
    /// date — it stays pinned there in every engine mode until unfrozen.
    @Published private(set) var freezeEnabled: Bool

    /// Deep Mode: when ON the chaos engine keeps changing the virtual clock.
    @Published private(set) var deepModeEnabled: Bool

    /// The custom time, live-advancing. Drives the Home readout.
    @Published private(set) var virtualNow: Date

    /// Current drift = real wall clock − virtual clock, in seconds.
    /// Positive → the device clock is *ahead* of iTimer's custom time.
    @Published private(set) var systemDrift: Double = 0

    /// Set for one runloop turn whenever drift crossed the threshold.
    @Published private(set) var lastDriftEvent: DriftEvent?

    struct DriftEvent: Identifiable {
        let id = UUID()
        let detectedAt: Date
        let amount: Double
        let corrected: Bool
    }

    // MARK: Anchor state

    private(set) var targetEpoch: Double
    private(set) var anchorUptime: Double
    private var timer: DispatchSourceTimer?

    /// Observation of the real wall clock (for drift math only).
    private var wallTimer: DispatchSourceTimer?

    // MARK: Deep Mode state

    /// The chaos-engine timer; nil while Deep Mode is off.
    private var deepTimer: DispatchSourceTimer?
    /// Anchor of the pendulum swing (real time when Deep Mode started).
    private var pendulumStart: Date?
    /// The minute that Groundhog mode currently loops.
    private var groundhogMinuteStart: Date?

    // MARK: Init

    private init() {
        let anchor = SharedStore.loadAnchor()
        targetEpoch = anchor?.targetEpoch ?? Date().timeIntervalSince1970
        anchorUptime = anchor?.anchorUptime ?? ProcessInfo.processInfo.systemUptime
        overrideEnabled = SharedStore.isTimeOverrideEnabled()
        let frozen = SharedStore.isFreezeTimeEnabled()
        freezeEnabled = frozen
        box = AnchorBox(epoch: targetEpoch, uptime: anchorUptime, frozen: frozen)
        if anchor == nil {
            SharedStore.saveAnchor(targetEpoch: targetEpoch, anchorUptime: anchorUptime)
        }
        virtualNow = Self.computeVirtualNow(targetEpoch: targetEpoch, anchorUptime: anchorUptime,
                                            frozen: frozen)
        let settings = SettingsStore.shared
        deepModeEnabled = settings.deepModeEnabled
        if deepModeEnabled, overrideEnabled, !frozen {
            startDeepTimer()
        }
        startTimers()
    }

    deinit {
        timer?.cancel()
        wallTimer?.cancel()
        deepTimer?.cancel()
    }

    // MARK: Virtual clock math
    //
    // The anchor pair is mirrored into a lock-protected snapshot so the
    // virtual clock can be read from any execution context (NTP reply path,
    // packet-tunnel bridging, sync engine) without hopping to the main actor.

    /// Lock-protected copy of the anchor + freeze flag, readable from any
    /// thread. `@unchecked Sendable` is sound: every access holds `lock`.
    private final class AnchorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var epoch: Double
        private var uptime: Double
        private var frozen: Bool

        init(epoch: Double, uptime: Double, frozen: Bool) {
            self.epoch = epoch
            self.uptime = uptime
            self.frozen = frozen
        }

        func get() -> (epoch: Double, uptime: Double, frozen: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (epoch, uptime, frozen)
        }

        func set(epoch: Double, uptime: Double) {
            lock.lock()
            defer { lock.unlock() }
            self.epoch = epoch
            self.uptime = uptime
        }

        func setFrozen(_ frozen: Bool) {
            lock.lock()
            defer { lock.unlock() }
            self.frozen = frozen
        }
    }

    private let box: AnchorBox

    nonisolated static func computeVirtualNow(targetEpoch: Double, anchorUptime: Double) -> Date {
        let uptime = ProcessInfo.processInfo.systemUptime
        return Date(timeIntervalSince1970: targetEpoch + (uptime - anchorUptime))
    }

    /// Frozen variant: the clock reads exactly `targetEpoch`, always.
    nonisolated static func computeVirtualNow(targetEpoch: Double,
                                              anchorUptime: Double,
                                              frozen: Bool) -> Date {
        if frozen {
            return Date(timeIntervalSince1970: targetEpoch)
        }
        return computeVirtualNow(targetEpoch: targetEpoch, anchorUptime: anchorUptime)
    }

    /// Thread-safe copy of the current anchor.
    nonisolated var anchorSnapshot: (targetEpoch: Double, anchorUptime: Double) {
        let s = box.get()
        return (s.epoch, s.uptime)
    }

    /// Thread-safe freeze flag, mirrored from the MainActor property.
    nonisolated var isFrozen: Bool {
        box.get().frozen
    }

    /// The live virtual clock, callable from any thread. Frozen → constant.
    nonisolated var currentVirtualNow: Date {
        let s = box.get()
        return Self.computeVirtualNow(targetEpoch: s.epoch, anchorUptime: s.uptime, frozen: s.frozen)
    }

    /// Offset between virtual clock and real wall clock (seconds).
    /// `virtualNow - realNow`; positive means the spoofed time is in the future.
    nonisolated var currentOffsetFromReal: TimeInterval {
        currentVirtualNow.timeIntervalSince(Date())
    }

    private func publishAnchorSnapshot() {
        box.set(epoch: targetEpoch, uptime: anchorUptime)
    }

    private func publishFreezeSnapshot() {
        box.setFrozen(freezeEnabled)
    }

    // MARK: Master toggle

    func setOverrideEnabled(_ on: Bool) {
        overrideEnabled = on
        SharedStore.setTimeOverrideEnabled(on)
        let message = on
            ? "Time override active"
            : "Time override disabled — showing real time"
        SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                message: message))
    }

    // MARK: Setting the custom time

    /// Anchor the virtual clock so that it reads `date` at this exact moment.
    /// While frozen this also moves the frozen point — the clock then reads
    /// `date` continuously, unchanged, until freeze is turned off.
    func setCustomTime(_ date: Date) {
        targetEpoch = date.timeIntervalSince1970
        anchorUptime = ProcessInfo.processInfo.systemUptime
        SharedStore.saveAnchor(targetEpoch: targetEpoch, anchorUptime: anchorUptime)
        publishAnchorSnapshot()
        virtualNow = Self.computeVirtualNow(targetEpoch: targetEpoch, anchorUptime: anchorUptime,
                                            frozen: freezeEnabled)
        systemDrift = 0
    }

    // MARK: Freeze mode

    /// Freeze / unfreeze the virtual clock.
    ///
    /// ON  → the clock pins at the current virtual reading and stops
    ///        advancing; every engine mode serves that constant instant.
    /// OFF → re-anchors at the frozen instant and resumes normal advancing.
    func setFreezeEnabled(_ on: Bool) {
        guard freezeEnabled != on else { return }
        freezeEnabled = on
        SharedStore.setFreezeTimeEnabled(on)
        publishFreezeSnapshot()
        let frozenDate = Date(timeIntervalSince1970: targetEpoch)
        if on {
            virtualNow = frozenDate
            SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                   message: "Time frozen at \(Self.readoutString(frozenDate)) — clock will not advance"))
        } else {
            // Resume advancing from the frozen instant.
            setCustomTime(frozenDate)
            SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                   message: "Time unfrozen — clock resumes advancing"))
        }
    }

    /// Quick-shift buttons: move the virtual clock by `delta` seconds from its
    /// current reading, or reset to the real current time.
    func shiftVirtualTime(by delta: TimeInterval) {
        setCustomTime(currentVirtualNow.addingTimeInterval(delta))
    }

    func resetToRealTime() {
        setCustomTime(Date())
        SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                message: "Custom time reset to current time"))
    }

    // MARK: Timers

    private func startTimers() {
        let q = DispatchQueue(label: "com.itimer.clock", qos: .userInteractive)

        // Per-second tick for the readout and drift evaluation.
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.tick()
            }
        }
        t.resume()
        timer = t

        // Wall-clock observer, 1 Hz — only used for drift math, never for
        // advancing the virtual clock.
        let w = DispatchSource.makeTimerSource(queue: q)
        w.schedule(deadline: .now(), repeating: .seconds(1))
        w.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.evaluateDrift()
            }
        }
        w.resume()
        wallTimer = w
    }

    private func tick() {
        virtualNow = currentVirtualNow
    }

    // MARK: Formatting helper

    nonisolated private static func readoutString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: Deep Mode (chaos engine)

    /// Turns Deep Mode on/off. When turning on, the master override is forced
    /// on (chaos needs the spoofed clock to matter) and the timer starts
    /// unless freeze holds the clock. When turning off, the clock keeps its
    /// current reading and simply stops being re-rolled.
    func setDeepModeEnabled(_ on: Bool) {
        guard deepModeEnabled != on else { return }
        deepModeEnabled = on
        SettingsStore.shared.deepModeEnabled = on
        if on {
            if !overrideEnabled {
                setOverrideEnabled(true)
            }
            SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                   message: "Deep Mode enabled — pattern: \(SettingsStore.shared.deepPattern.title)"))
            if !freezeEnabled {
                startDeepTimer()
            }
        } else {
            stopDeepTimer()
            SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                   message: "Deep Mode disabled — clock keeps its current reading"))
        }
    }

    /// One chaos step, exposed so the URL scheme and the "roll now" button can
    /// trigger it on demand.
    func deepStepNow() {
        guard deepModeEnabled else { return }
        applyDeepPattern(SettingsStore.shared.deepPattern,
                         magnitude: SettingsStore.shared.deepMagnitude)
    }

    /// Settings ▸ Deep Mode: pattern / interval changed while running —
    /// restart the timer with the new schedule without rolling the clock.
    func noteDeepSettingsChanged() {
        guard deepModeEnabled, !freezeEnabled else { return }
        startDeepTimer()
    }

    private func startDeepTimer() {
        stopDeepTimer()
        let interval = max(1, SettingsStore.shared.deepInterval)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.itimer.deep"))
        t.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.applyDeepPattern(SettingsStore.shared.deepPattern,
                                      magnitude: SettingsStore.shared.deepMagnitude)
            }
        }
        t.resume()
        deepTimer = t
    }

    private func stopDeepTimer() {
        deepTimer?.cancel()
        deepTimer = nil
        pendulumStart = nil
        groundhogMinuteStart = nil
    }

    /// Applies one step of the given pattern. Every branch re-anchors through
    /// `setCustomTime`, which is exactly what the pickers do — so all engines
    /// follow automatically.
    private func applyDeepPattern(_ pattern: DeepModePattern, magnitude: DeepMagnitude) {
        let mag = TimeInterval(magnitude.rawValue)
        let real = Date()
        let current = currentVirtualNow

        switch pattern {
        case .shuffle:
            // Fresh random offset from REAL time, uniformly in ±mag.
            let offset = mag * Double.random(in: -1...1)
            setCustomTime(real.addingTimeInterval(offset))
            logDeep("shuffled to \(offsetStringForLog(offset)) from real time")

        case .jitter:
            // Small random wobble around the CURRENT reading (±5% of mag).
            let wobble = max(1.0, mag * 0.05) * Double.random(in: -1...1)
            setCustomTime(current.addingTimeInterval(wobble))
            logDeep("jittered \(String(format: "%+.1f", wobble)) s")

        case .rewind:
            // Move backwards by mag each tick.
            setCustomTime(current.addingTimeInterval(-mag))
            logDeep("rewound \(magnitude.title)")

        case .groundhog:
            // The clock advances on its own inside its minute; the deep timer
            // only snaps it back at the boundary, so the same 60 seconds
            // repeat forever.
            if groundhogMinuteStart == nil {
                groundhogMinuteStart = current
            }
            guard let minuteStart = groundhogMinuteStart else { return }
            if current.timeIntervalSince(minuteStart) >= 60 {
                setCustomTime(minuteStart)
                logDeep("groundhog snapped the minute back")
            }

        case .timewarp:
            // Random era between 1970-01-01 and 2040-01-01.
            let lo = 0.0
            let hi = 2_208_945_600.0   // 2040-01-01
            let era = lo + Double.random(in: 0...(hi - lo))
            setCustomTime(Date(timeIntervalSince1970: era))
            let f = DateFormatter()
            f.dateFormat = "MMM d, yyyy"
            logDeep("warped to \(f.string(from: Date(timeIntervalSince1970: era)))")

        case .pendulum:
            // Sinusoidal swing of ±mag around real time; the period is
            // 4 × tick interval (full swing there and back).
            if pendulumStart == nil { pendulumStart = real }
            guard let start = pendulumStart else { return }
            let interval = max(1, SettingsStore.shared.deepInterval)
            let elapsed = start.timeIntervalSince(real)
            let phase = elapsed / TimeInterval(4 * interval)
            let offset = mag * sin(2.0 * Double.pi * phase)
            setCustomTime(real.addingTimeInterval(offset))
            logDeep("pendulum at \(String(format: "%+.0f", offset)) s")
        }
    }

    private func logDeep(_ detail: String) {
        SharedStore.appendSyncLog(SyncLogEntry(date: Date(), channel: .system, outcome: .info,
                                                message: "Deep · \(detail)"))
    }

    private func offsetStringForLog(_ offset: TimeInterval) -> String {
        let sign = offset >= 0 ? "+" : "−"
        let absOffset = abs(offset)
        let days = Int(absOffset) / 86_400
        let hours = (Int(absOffset) % 86_400) / 3_600
        if days > 0 { return "\(sign)\(days)d \(hours)h" }
        return "\(sign)\(hours)h \(Int(absOffset) % 3_600 / 60)m"
    }

    // MARK: Drift detection

    /// Called 1 Hz. Computes how far the *device's* clock deviates from
    /// iTimer's expected virtual reading and flags threshold crossings so
    /// `LockdownSyncEngine` can push a correction.
    private func evaluateDrift() {
        virtualNow = currentVirtualNow
        guard overrideEnabled else {
            systemDrift = 0
            return
        }
        let real = Date().timeIntervalSince1970
        let drift = virtualNow.timeIntervalSince1970 - real
        systemDrift = drift

        let threshold = SettingsStore.shared.driftThreshold
        let autoSync = SettingsStore.shared.autoSyncOnDrift

        // Fire when |drift| exceeds the threshold; the sync engine observes
        // `lastDriftEvent` and performs the lockdownd SetValue push.
        if abs(drift) > threshold {
            lastDriftEvent = DriftEvent(detectedAt: Date(),
                                        amount: drift,
                                        corrected: false)
            if autoSync {
                LockdownSyncEngine.shared.handleDriftEvent(drift: drift)
            }
        }
    }
}
