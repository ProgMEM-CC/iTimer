import SwiftUI
import UIKit

/// Home ▸ Clock & Time Configuration.
///
/// Layout mirrors Apple's Settings ▸ General ▸ Date & Time, extended with a
/// prominent master toggle, a freeze switch and a live three-line clock
/// readout. All clock text uses tabular figures; the seconds tick through
/// TimelineView. The Date & Time pickers apply live while the user turns the
/// wheel or taps the calendar — exactly like iOS Settings.
struct HomeView: View {
    @EnvironmentObject private var time: TimeManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var tunnel: TunnelMonitor
    @EnvironmentObject private var pairing: PairingStore
    @EnvironmentObject private var ntp: NTPServerEngine
    @EnvironmentObject private var syncEngine: LockdownSyncEngine

    @State private var showDatePicker = false
    @State private var showTimePicker = false
    @State private var pickedDate: Date = Date()
    @State private var showingJumpMenu = false

    var body: some View {
        Form {
            masterToggleSection
            clockReadoutSection
            setDateTimeSection
            funSection
            quickShiftSection
            statusFooterSection
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Clock & Time")
        .confirmationDialog("Jump To", isPresented: $showingJumpMenu, titleVisibility: .visible) {
            ForEach(Self.jumpTargets) { target in
                Button(target.title) {
                    jumpTo(target)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Land the clock on a moment in history — or a dice roll from now.")
        }
    }

    /// Jump targets: famous moments + the dice. Epochs verified constants.
    private static let jumpTargets: [JumpTarget] = [
        JumpTarget(title: "Moon Landing — Jul 20, 1969", epoch: -14_181_000),      // 20 Jul 1969 20:17 UTC
        JumpTarget(title: "Y2K — Jan 1, 2000", epoch: 946_684_800),                 // 01 Jan 2000 00:00 UTC
        JumpTarget(title: "iPhone Reveal — Jan 9, 2007", epoch: 1_168_556_400),    // 09 Jan 2007 17:00 UTC (approx.)
        JumpTarget(title: "Unix Epoch — Jan 1, 1970", epoch: 0),
        JumpTarget(title: "Back to the Future Day — Oct 21, 2015", epoch: 1_445_408_000), // 21 Oct 2015 07:00 UTC (approx.)
        JumpTarget(title: "Next New Year — Jan 1, 2027", epoch: 1_800_028_800),
    ]

    private struct JumpTarget: Identifiable {
        let title: String
        let epoch: Double
        var id: String { title }
    }

    private func jumpTo(_ target: JumpTarget) {
        time.setOverrideEnabled(true)
        time.setCustomTime(Date(timeIntervalSince1970: target.epoch))
        pushIfLockdown(reason: "jump")
        haptic(.medium)
    }

    /// The dice: one random jump within ±magnitude from real time.
    private func rollDice() {
        let max = TimeInterval(settings.deepMagnitude.rawValue)
        time.setOverrideEnabled(true)
        time.shiftVirtualTime(by: Double.random(in: -max...max))
        pushIfLockdown(reason: "dice roll")
        haptic(.rigid)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    /// In Lockdown mode, push the current virtual clock to the device.
    private func pushIfLockdown(reason: String) {
        guard settings.engineMode == .lockdownPairing else { return }
        Task {
            await syncEngine.push(epoch: time.currentVirtualNow.timeIntervalSince1970,
                                  reason: reason)
        }
    }

    // MARK: Master toggle

    private var masterToggleSection: some View {
        Section {
            VStack(alignment: .leading, spacing: DesignSystem.grid20) {
                Toggle(isOn: overrideBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable Custom Time")
                            .font(.headline)
                        Text(overrideStatusText)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.large)
                .tint(DesignSystem.accent)
                .accessibilityLabel(overrideEnabled ? "Time override active" : "Enable custom time")

                if overrideEnabled {
                    Divider()
                    // Live offset summary, ticking with the virtual clock.
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let offset = time.currentOffsetFromReal
                        HStack(spacing: DesignSystem.grid8) {
                            Text("Active offset: \(offsetString(offset))")
                            Spacer()
                            if time.deepModeEnabled {
                                StatusBadge(text: "Deep Mode", kind: .warning)
                            }
                        }
                        .font(DesignSystem.subReadout)
                        .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var overrideStatusText: String {
        if time.deepModeEnabled {
            return time.freezeEnabled
                ? "Time Override Active · Frozen · Deep queued"
                : "Time Override Active · Deep Mode chaos running"
        }
        return time.freezeEnabled
            ? "Time Override Active · Frozen"
            : (overrideEnabled ? "Time Override Active" : "Device clock unchanged")
    }

    private var overrideEnabled: Bool { time.overrideEnabled }

    private var overrideBinding: Binding<Bool> {
        Binding(get: { overrideEnabled }, set: { time.setOverrideEnabled($0) })
    }

    // MARK: Live readouts

    private var clockReadoutSection: some View {
        Section {
            VStack(alignment: .leading, spacing: DesignSystem.grid16) {
                // Spoofed time — the hero readout, ticks second-by-second
                // (or holds perfectly still in freeze mode).
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let v = time.currentVirtualNow
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        HStack(spacing: DesignSystem.grid8) {
                            MicroLabel(text: "SPOOFED TIME")
                            if isFrozen {
                                StatusBadge(text: "Frozen", kind: .warning)
                            }
                        }
                        Text(Self.readoutFormatter().string(from: v))
                            .font(DesignSystem.clockReadout)
                            .foregroundColor(overrideEnabled ? DesignSystem.accent : .secondary)
                    }
                }

                Divider()

                // Actual reference time (real system clock).
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let real = Date()
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        MicroLabel(text: "ACTUAL REFERENCE TIME")
                        Text(Self.readoutFormatter().string(from: real))
                            .font(DesignSystem.subReadout)
                    }
                }

                Divider()

                // Active offset = virtual − real.
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let offset = time.currentOffsetFromReal
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        MicroLabel(text: "ACTIVE OFFSET")
                        Text(offsetString(offset))
                            .font(DesignSystem.subReadout)
                            .foregroundColor(abs(offset) < 1 ? Color.secondary : DesignSystem.accent)
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            SectionHeader(title: "Live Clock")
        } footer: {
            SectionFooter(text: isFrozen
                ? "Freeze is on — the spoofed clock holds exactly at the set date in every engine mode (lockdownd pushes, NTP replies, VPN interception)."
                : "The spoofed clock advances smoothly from its starting point using systemUptime, so it stays accurate across backgrounding. Turn on Freeze Time below to pin it at the set date.")
        }
    }

    private var isFrozen: Bool { time.freezeEnabled }

    // MARK: Set Date & Time (iOS Settings style, live-updating)

    private var setDateTimeSection: some View {
        Section {
            // Date row → expands the inline graphical calendar.
            // Disabled while the override is off, like iOS grays this page
            // out when "Set Automatically" is on.
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    if showTimePicker { showTimePicker = false }
                    pickedDate = time.overrideEnabled ? time.currentVirtualNow : Date()
                    showDatePicker.toggle()
                }
            } label: {
                HStack {
                    Text("Date")
                        .foregroundColor(.primary)
                    Spacer()
                    Text(pickedDate.formatted(date: .abbreviated, time: .omitted))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(Color(uiColor: .tertiaryLabel))
                        .rotationEffect(.degrees(showDatePicker ? 90 : 0))
                }
            }
            .disabled(!overrideEnabled)
            .accessibilityLabel("Set date")

            if showDatePicker {
                DatePicker(
                    "Set Date & Time",
                    selection: pickerDateBinding,
                    displayedComponents: [.date]
                )
                .datePickerStyle(.graphical)
                .tint(DesignSystem.accent)
                .transition(.opacity)
            }

            // Time row → expands the native wheel picker.
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    if showDatePicker { showDatePicker = false }
                    pickedDate = time.overrideEnabled ? time.currentVirtualNow : Date()
                    showTimePicker.toggle()
                }
            } label: {
                HStack {
                    Text("Time")
                        .foregroundColor(.primary)
                    Spacer()
                    Text(pickedDate.formatted(date: .omitted, time: .shortened))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(Color(uiColor: .tertiaryLabel))
                        .rotationEffect(.degrees(showTimePicker ? 90 : 0))
                }
            }
            .disabled(!overrideEnabled)
            .accessibilityLabel("Set time")

            if showTimePicker {
                // Native wheel picker, hours + minutes, exactly like
                // Settings ▸ General ▸ Date & Time.
                DatePicker(
                    "Time",
                    selection: pickerDateBinding,
                    displayedComponents: [.hourAndMinute]
                )
                .datePickerStyle(.wheel)
                .labelsHidden()
                .frame(maxHeight: 216)
                .transition(.opacity)
            }

            // Freeze: the spoofed clock stays pinned at the set date and does
            // not advance — honored by all three engine modes.
            Toggle(isOn: freezeBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Freeze Time")
                        .font(.body)
                    Text(isFrozen
                         ? "Clock is pinned — it will not advance from the set date"
                         : "Prevent time from advancing from the set date")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .tint(DesignSystem.accent)
            .disabled(!overrideEnabled)

            // Apply button — commits the picked date/time and, in Lockdown
            // mode, pushes it to the device clock via lockdownd.
            Button {
                time.setCustomTime(pickedDate)
                if settings.engineMode == .lockdownPairing {
                    Task { await syncEngine.push(epoch: time.currentVirtualNow.timeIntervalSince1970,
                                                 reason: isFrozen ? "freeze apply" : "apply from picker") }
                }
                applyHaptic()
            } label: {
                Text("Apply Custom Date & Time")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignSystem.accent)
            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            .disabled(!overrideEnabled)
            .opacity(!overrideEnabled ? 0.45 : 1)
        } header: {
            SectionHeader(title: "Set Date & Time")
        } footer: {
            SectionFooter(text: "The clock updates live as you turn the wheel or tap the calendar — exactly like iOS Settings. In Lockdown mode, Apply also pushes the time to the device clock. Freeze Time pins the clock at the set date in all three engine modes.")
        }
    }

    /// Live picker binding: every wheel tick / calendar tap re-anchors the
    /// virtual clock immediately, so the readouts follow in real time.
    private var pickerDateBinding: Binding<Date> {
        Binding(get: { pickedDate },
                set: { newDate in
                    pickedDate = newDate
                    guard time.overrideEnabled else { return }
                    time.setCustomTime(newDate)
                })
    }

    private var freezeBinding: Binding<Bool> {
        Binding(get: { time.freezeEnabled },
                set: { on in
                    time.setFreezeEnabled(on)
                    if on, settings.engineMode == .lockdownPairing {
                        Task { await syncEngine.push(epoch: time.currentVirtualNow.timeIntervalSince1970,
                                                     reason: "freeze") }
                    }
                })
    }

    // MARK: Fun & games

    private var funSection: some View {
        Section {
            HStack(spacing: DesignSystem.grid8) {
                Button {
                    showingJumpMenu = true
                } label: {
                    Label("Jump To…", systemImage: "film")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .tint(DesignSystem.accent)
                .disabled(!overrideEnabled)

                Button {
                    rollDice()
                } label: {
                    Label("Dice Roll", systemImage: "dice")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .tint(Color.purple)
                .disabled(!overrideEnabled)
            }
            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))

            Toggle(isOn: deepBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Deep Mode")
                        .font(.body)
                    Text(time.deepModeEnabled
                         ? "Chaos active · \(settings.deepPattern.title) · every \(deepIntervalShort)"
                         : "Keep re-rolling the clock to random values")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .tint(Color.purple)
            .disabled(!overrideEnabled)
            .opacity(!overrideEnabled ? 0.55 : 1)
        } header: {
            SectionHeader(title: "Fun & Games")
        } footer: {
            SectionFooter(text: time.deepModeEnabled
                ? "Deep Mode is on — the clock re-rolls every \(deepIntervalShort) and every engine follows it. Configure patterns, magnitude and interval in Settings."
                : "Jump To lands the clock on famous moments; Dice Roll jumps a random ±\(settings.deepMagnitude.title) from now. Deep Mode keeps re-rolling the clock automatically — patterns and interval live in Settings.")
        }
    }

    private var deepBinding: Binding<Bool> {
        Binding(get: { time.deepModeEnabled },
                set: { time.setDeepModeEnabled($0) })
    }

    private var deepIntervalShort: String {
        let s = settings.deepInterval
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return String(format: "%.1f h", Double(s) / 3600)
    }

    // MARK: Quick-shift controls

    private var quickShiftSection: some View {
        Section {
            VStack(spacing: DesignSystem.grid4) {
                HStack(spacing: DesignSystem.grid8) {
                    quickShiftButton("−1 Day", delta: -86_400)
                    quickShiftButton("−1 Hour", delta: -3_600)
                    quickShiftButton("+1 Hour", delta: 3_600)
                    quickShiftButton("+1 Day", delta: 86_400)
                }
                Button {
                    time.resetToRealTime()
                } label: {
                    Text("Reset to Current Time")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(DesignSystem.accent)
                .disabled(!overrideEnabled)
                .opacity(!overrideEnabled ? 0.45 : 1)
            }
            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
        } header: {
            SectionHeader(title: "Quick Shift")
        } footer: {
            SectionFooter(text: isFrozen
                ? "Shifts move the frozen point — the clock stays pinned at the new value. In Lockdown mode the new frozen time is pushed to the device."
                : "Shifts apply immediately; in Lockdown mode they also push the new time to the device clock via lockdownd.")
        }
    }

    private func quickShiftButton(_ title: String, delta: TimeInterval) -> some View {
        Button {
            time.shiftVirtualTime(by: delta)
            if settings.engineMode == .lockdownPairing {
                Task { await syncEngine.push(epoch: time.currentVirtualNow.timeIntervalSince1970,
                                             reason: isFrozen ? "freeze shift" : "quick shift") }
            }
            applyHaptic()
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
        .tint(DesignSystem.accent)
        .disabled(!overrideEnabled)
        .opacity(!overrideEnabled ? 0.45 : 1)
    }

    // MARK: Status footer

    private var statusFooterSection: some View {
        Section {
            // Engine mode
            LabeledRow(label: "Routing engine", value: settings.engineMode.title)

            // Tunnel status
            HStack {
                Text("Local tunnel")
                Spacer()
                if tunnel.tunnelActive {
                    StatusBadge(text: tunnelName, kind: .positive)
                } else if tunnel.anyTunnelActive {
                    StatusBadge(text: "Tunnel (\(tunnel.tunnelDetails.first?.address ?? "utun"))", kind: .neutral)
                } else {
                    StatusBadge(text: "Not Detected", kind: .neutral)
                }
            }

            // Deep Mode status
            HStack {
                Text("Deep Mode")
                Spacer()
                if time.deepModeEnabled {
                    StatusBadge(text: settings.deepPattern.title, kind: .warning)
                } else {
                    StatusBadge(text: "Off", kind: .neutral)
                }
            }

            // Pairing status
            HStack {
                Text("Pairing file")
                Spacer()
                if pairing.record != nil {
                    StatusBadge(text: "Imported", kind: .positive)
                } else {
                    StatusBadge(text: "None", kind: .neutral)
                }
            }

            // Background persistence status
            HStack {
                Text("Background keep-alive")
                Spacer()
                if settings.backgroundRunEnabled {
                    StatusBadge(text: backgroundStatusText, kind: .positive)
                } else {
                    StatusBadge(text: "Off", kind: .neutral)
                }
            }

            // NTP server (only meaningful in NTP mode)
            if settings.engineMode == .ntpServer {
                HStack {
                    Text("NTP server")
                    Spacer()
                    StatusBadge(text: ntp.isRunning ? "\(ntp.bindHost):\(ntp.boundPort)" : "Stopped",
                                kind: ntp.isRunning ? .positive : .neutral)
                }
            }

            // Recent sync log
            VStack(alignment: .leading, spacing: DesignSystem.grid8) {
                MicroLabel(text: "RECENT NTP / LOCKDOWN SYNC LOG")
                    .padding(.top, 4)
                SyncLogList()
                    .frame(maxHeight: 132)
            }
            .padding(.vertical, 4)
        } header: {
            SectionHeader(title: "Status")
        }
    }

    private var tunnelName: String {
        if let addr = tunnel.tunnelAddress {
            return "Connected \(addr)"
        }
        return "Connected"
    }

    private var backgroundStatusText: String {
        switch settings.keepAliveMethod {
        case .silentAudio: return "Silent Audio"
        case .location:    return "Location"
        case .hybrid:      return "Audio + Location"
        }
    }

    // MARK: Helpers

    /// Formatter rebuilt on access so the 24-hour preference applies live.
    private static func readoutFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = SettingsStore.shared.use24Hour ? "MMM d, yyyy  HH:mm:ss" : "MMM d, yyyy  h:mm:ss a"
        return f
    }

    private func offsetString(_ offset: TimeInterval) -> String {
        let sign = offset >= 0 ? "+" : "−"
        let absOffset = abs(offset)
        let days = Int(absOffset) / 86_400
        let hours = (Int(absOffset) % 86_400) / 3_600
        let minutes = (Int(absOffset) % 3_600) / 60
        let seconds = Int(absOffset) % 60
        if days > 0 {
            return "\(sign)\(days)d \(hours)h \(minutes)m"
        }
        if hours > 0 {
            return "\(sign)\(hours)h \(minutes)m \(seconds)s"
        }
        return "\(sign)\(minutes)m \(seconds)s"
    }

    private func applyHaptic() {
        haptic(.light)
    }

    /// All haptics route through here so the Settings preference is honored.
    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard settings.hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

/// A simple label-value row used in the status section.
struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .monospacedDigit()
        }
    }
}

/// Scrollable list of the latest sync log entries.
struct SyncLogList: View {
    @State private var entries: [SyncLogEntry] = []

    var body: some View {
        Group {
            if entries.isEmpty {
                Text("No sync activity yet.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        ForEach(entries) { entry in
                            SyncLogRow(entry: entry)
                        }
                    }
                }
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .syncLogDidChange)) { _ in
            reload()
        }
    }

    private func reload() {
        entries = SharedStore.loadSyncLog().prefix(8).map { $0 }
    }
}

struct SyncLogRow: View {
    let entry: SyncLogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundColor(iconColor)
                .frame(width: 14)
            Text(entry.message)
                .font(.caption)
                .foregroundColor(.primary.opacity(0.8))
                .lineLimit(2)
            Spacer(minLength: 4)
            Text(Self.timeFormatter.string(from: entry.date))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
        }
    }

    private var icon: String {
        switch entry.channel {
        case .lockdown: return "lock.laptopiphone"
        case .ntp:      return "network"
        case .drift:    return "clock.badge.exclamationmark"
        case .system:   return "gearshape"
        case .keepalive: return "waveform"
        }
    }

    private var iconColor: Color {
        switch entry.outcome {
        case .success: return DesignSystem.success
        case .failure: return DesignSystem.error
        case .info:    return .secondary
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
