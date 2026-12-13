import Foundation

/// Single source of truth for cross-process persistence.
///
/// The main app and the PacketTunnel extension both read/write through this
/// type. When the `group.com.itimer.shared` App Group is available (signing
/// that grants the entitlement — TrollStore / paid / enterprise) the shared
/// `UserDefaults` suite is used; otherwise it falls back to
/// `UserDefaults.standard` so the app keeps working under free-Apple-ID
/// sideloading, where the extension is stripped and no group is provisioned.
enum SharedStore {
    static let appGroupID = "group.com.itimer.shared"

    /// `true` when the App Group container is actually reachable.
    static let isAppGroupAvailable: Bool = {
        guard UserDefaults(suiteName: appGroupID) != nil else { return false }
        return true
    }()

    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    // MARK: Keys

    private enum Key {
        static let targetEpoch      = "itimer.targetEpoch"          // Double, seconds since 1970
        static let anchorUptime     = "itimer.anchorUptime"         // Double, systemUptime at anchor
        static let timeOverrideOn   = "itimer.timeOverrideOn"       // Bool
        static let freezeTimeOn     = "itimer.freezeTimeOn"         // Bool
        static let syncLogJSON      = "itimer.syncLog"              // [Data]
        static let spoofedNTPRequests = "itimer.ntp.requests"       // Int
    }

    // MARK: Freeze time
    //
    // When frozen, the virtual clock does NOT advance: every reader (spoofed
    // readout, NTP replies, lockdownd pushes, packet-tunnel answers) reports
    // the anchor epoch exactly as it was set, for all three engine modes.

    static func setFreezeTimeEnabled(_ on: Bool) {
        defaults.set(on, forKey: Key.freezeTimeOn)
    }

    static func isFreezeTimeEnabled() -> Bool {
        defaults.bool(forKey: Key.freezeTimeOn)
    }

    // MARK: Virtual clock anchor

    /// The persisted anchor that survives app restarts, suspension and the
    /// sandbox being recycled: the wall-clock instant that maps to a given
    /// `systemUptime` reading. The virtual clock is always reconstructed as
    /// `targetEpoch + (systemUptime - anchorUptime)`.
    static func saveAnchor(targetEpoch: Double, anchorUptime: Double) {
        let d = defaults
        d.set(targetEpoch, forKey: Key.targetEpoch)
        d.set(anchorUptime, forKey: Key.anchorUptime)
    }

    static func loadAnchor() -> (targetEpoch: Double, anchorUptime: Double)? {
        let d = defaults
        guard d.object(forKey: Key.targetEpoch) != nil,
              d.object(forKey: Key.anchorUptime) != nil else { return nil }
        return (d.double(forKey: Key.targetEpoch), d.double(forKey: Key.anchorUptime))
    }

    static func setTimeOverrideEnabled(_ on: Bool) {
        defaults.set(on, forKey: Key.timeOverrideOn)
    }

    static func isTimeOverrideEnabled() -> Bool {
        defaults.bool(forKey: Key.timeOverrideOn)
    }

    // MARK: NTP statistics

    static func bumpNTPRequestCount() {
        let d = defaults
        d.set(d.integer(forKey: Key.spoofedNTPRequests) + 1, forKey: Key.spoofedNTPRequests)
        NotificationCenter.default.post(name: .ntpRequestCountDidChange, object: nil)
    }

    static func ntpRequestCount() -> Int {
        defaults.integer(forKey: Key.spoofedNTPRequests)
    }

    // MARK: Sync log (ring buffer, newest first, capped at 40 entries)

    private static let logCap = 40

    static func appendSyncLog(_ entry: SyncLogEntry) {
        var items = loadSyncLog()
        // Coalesce repeats: an identical message+outcome+channel logged
        // back-to-back (the drift failure storm, repeated resets) bumps a
        // repeat count instead of consuming a slot — the log stays readable
        // and the storm's size stays visible as "×N".
        if let first = items.first,
           first.channel == entry.channel,
           first.outcome == entry.outcome,
           first.message == entry.message {
            items[0] = first.bumpedRepeat()
            if items.count > logCap { items.removeLast(items.count - logCap) }
            if let data = try? JSONEncoder().encode(items) {
                defaults.set(data, forKey: Key.syncLogJSON)
            }
            NotificationCenter.default.post(name: .syncLogDidChange, object: nil)
            return
        }
        items.insert(entry, at: 0)
        if items.count > logCap { items.removeLast(items.count - logCap) }
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Key.syncLogJSON)
        }
        NotificationCenter.default.post(name: .syncLogDidChange, object: nil)
    }

    static func loadSyncLog() -> [SyncLogEntry] {
        guard let data = defaults.data(forKey: Key.syncLogJSON),
              let items = try? JSONDecoder().decode([SyncLogEntry].self, from: data) else { return [] }
        return items
    }

    static func clearSyncLog() {
        defaults.removeObject(forKey: Key.syncLogJSON)
        NotificationCenter.default.post(name: .syncLogDidChange, object: nil)
    }
}

extension Notification.Name {
    static let syncLogDidChange      = Notification.Name("itimer.syncLogDidChange")
    static let ntpRequestCountDidChange = Notification.Name("itimer.ntpRequestCountDidChange")
}

/// One line of the “recent NTP / lockdown sync log” shown in the Home footer.
struct SyncLogEntry: Codable, Identifiable, Equatable {
    enum Channel: String, Codable { case lockdown, ntp, drift, system, keepalive }
    enum Outcome: String, Codable { case success, failure, info }

    var id: UUID = UUID()
    var date: Date
    var channel: Channel
    var outcome: Outcome
    var message: String
    /// How many times this entry repeated back-to-back (1 = seen once).
    /// Identical consecutive entries bump this instead of adding a row.
    var repeatCount: Int = 1

    /// Same content, one more repeat, fresh timestamp.
    func bumpedRepeat() -> SyncLogEntry {
        var copy = self
        copy.repeatCount += 1
        copy.date = Date()
        return copy
    }

    /// "message" or "message ×N" for the log list.
    var displayMessage: String {
        repeatCount > 1 ? "\(message) ×\(repeatCount)" : message
    }
}
