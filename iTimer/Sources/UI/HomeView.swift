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
    /// Full-screen sync-log console (Home footer button opens it).
    @State private var showingLogConsole = false

    var body: some View {
        Form {
            masterToggleSection
            clockReadoutSection
            setDateTimeSection
            timeRushSection
            schedulerSection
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
            if settings.customJumpsInMenu {
                ForEach(settings.customJumps) { jump in
                    Button(jump.title) {
                        jumpTo(JumpTarget(title: jump.title, epoch: jump.epoch))
                    }
                }
            }
            Button("Any Point in History") {
                jumpTo(Self.historyTargets.randomElement() ?? Self.jumpTargets[0])
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Land the clock on a moment in history — or a dice roll from now.")
        }
        .sheet(isPresented: $showingLogConsole) {
            LogConsoleSheet()
        }
        .sheet(isPresented: $showingJumpEditor) {
            CustomJumpEditorSheet()
                .environmentObject(settings)
        }
        .sheet(isPresented: $showingEventEditor) {
            ScheduledEventEditorSheet()
                .environmentObject(settings)
                .environmentObject(time)
        }
    }

    @State private var showingJumpEditor = false
    @State private var showingEventEditor = false

    /// Jump targets: famous moments + the dice. Epochs computed and verified
    /// against the documented UTC instants (scripts/audit_features.py).
    private static let jumpTargets: [JumpTarget] = [
        JumpTarget(title: "Moon Landing — Jul 20, 1969", epoch: -14_182_940),     // 1969-07-20 20:17:40 UTC
        JumpTarget(title: "Y2K — Jan 1, 2000", epoch: 946_684_800),               // 2000-01-01 00:00:00 UTC
        JumpTarget(title: "iPhone Reveal — Jan 9, 2007", epoch: 1_168_362_000),    // 2007-01-09 17:00 UTC (keynote)
        JumpTarget(title: "Unix Epoch — Jan 1, 1970", epoch: 0),
        JumpTarget(title: "Back to the Future Day — Oct 21, 2015", epoch: 1_445_470_140), // 2015-10-21 23:29 UTC (DeLorean arrival)
        JumpTarget(title: "Next New Year — Jan 1, 2027", epoch: 1_798_761_600),
    ]

    /// Historical moments for "Any Point in History" — a random verified one
    /// per tap. Each epoch is the documented UTC instant, computed and checked
    /// by scripts/audit_features.py.
    private static let historyTargets: [JumpTarget] = [
        JumpTarget(title: "Fall of the Berlin Wall — Nov 9, 1989", epoch: 626_640_780),      // 1989-11-09 18:53 UTC (wall opening)
        JumpTarget(title: "Woodstock Opens — Aug 15, 1969", epoch: -11_941_200),            // 1969-08-15 ~19:00
        JumpTarget(title: "First Website Goes Live — Aug 6, 1991", epoch: 681_490_800),       // 1991-08-06 15:00 UTC (info.cern.ch)
        JumpTarget(title: "Wright Brothers' First Flight — Dec 17, 1903", epoch: -2_084_084_700), // 1903-12-17 15:35 UTC (10:35 EST)
        JumpTarget(title: "Titanic Sinks — Apr 15, 1912", epoch: -1_821_303_600),             // 1912-04-15 02:20 UTC (foundering)
        JumpTarget(title: "VE Day — May 8, 1945", epoch: -777_880_800),                    // 1945-05-08 18:00 UTC (19:00 BST)
        JumpTarget(title: "Armstrong's Step (UTC) — Jul 21, 1969", epoch: -14_159_040),       // 1969-07-21 02:56
        JumpTarget(title: "Live Aid — Jul 13, 1985", epoch: 490_100_400),                    // 1985-07-13 11:00 UTC (12:00 BST)
        JumpTarget(title: "Macintosh Debut — Jan 24, 1984", epoch: 443_815_200),              // 1984-01-24 18:00 UTC (10:00 PST)
        JumpTarget(title: "Roswell Incident — Jul 8, 1947", epoch: -709_552_800),             // 1947-07-08 14:00 UTC (press release)
    ]

    private struct JumpTarget: Identifiable {
        let title: String
        let epoch: Double
        var id: String { title }
    }

    private func jumpTo(_ target: JumpTarget) {
        time.setOverrideEnabled(true)
        time.pauseDeepModeIfRunning(reason: "jump")
        time.setCustomTime(Date(timeIntervalSince1970: target.epoch))
        pushIfLockdown(reason: "jump")
        haptic(.medium)
    }

    /// The dice: one random jump within ±diceMaxSeconds from the current
    /// reading. Size configurable in Settings (Home ▸ Fun & Games footer).
    /// Manual intent — pauses the chaos engine first so the roll sticks.
    private func rollDice() {
        let max = TimeInterval(settings.diceMaxSeconds)
        time.setOverrideEnabled(true)
        time.pauseDeepModeIfRunning(reason: "dice roll")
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
                // (or holds perfectly still in freeze mode). Style follows
                // Settings ▸ Display (classic / big digits / compact).
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let v = time.currentVirtualNow
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        HStack(spacing: DesignSystem.grid8) {
                            MicroLabel(text: "SPOOFED TIME")
                            if isFrozen {
                                StatusBadge(text: "Frozen", kind: .warning)
                            }
                            if isRushing {
                                StatusBadge(text: "Rush \(settings.rushSpeed.title)", kind: .warning)
                            }
                            if time.deepModePaused {
                                StatusBadge(text: "Deep paused", kind: .neutral)
                            }
                        }
                        if settings.clockStyle == .bigDigits {
                            // Date above, then oversized digits.
                            Text(Self.dateLineFormatter().string(from: v))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Text(Self.readoutFormatter().string(from: v))
                                .font(DesignSystem.heroClockReadout)
                                .foregroundColor(overrideEnabled ? DesignSystem.accent : .secondary)
                        } else {
                            Text(Self.readoutFormatter().string(from: v))
                                .font(settings.clockStyle == .compact
                                      ? DesignSystem.compactClockReadout
                                      : DesignSystem.clockReadout)
                                .foregroundColor(overrideEnabled ? DesignSystem.accent : .secondary)
                        }
                        if settings.showSecondsBar {
                            SecondsBar(progress: Double(
                                Calendar.current.component(.second, from: v)) / 60.0)
                                .padding(.top, 2)
                        }
                    }
                }

                Divider()

                // Actual reference time (real system clock).
                if settings.showRealClock {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let real = Date()
                        VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                            MicroLabel(text: "ACTUAL REFERENCE TIME")
                            Text(Self.readoutFormatter().string(from: real))
                                .font(DesignSystem.subReadout)
                        }
                    }

                    Divider()
                }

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

                // Technical readout: epoch / hex / Julian Day — the nerd line,
                // opt-in from Settings ▸ Display & Feel.
                if settings.showTechnicalReadout {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let v = time.currentVirtualNow
                        VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                            MicroLabel(text: "TECHNICAL")
                            Text(Self.technicalLine(for: v))
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Divider()
                }

                // Drift sparkline: how far the device clock has been from
                // the virtual one over the last two minutes, one point per
                // second. Flat at zero = the phone is following iTimer.
                if overrideEnabled {
                    DriftSparkline(samples: time.driftHistory,
                                   threshold: settings.driftThreshold)
                        .padding(.vertical, 2)
                    Divider()
                }

                Divider()

                // Time Travel card: the offset translated into fun units and
                // the date on the other side of the warp.
                TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                    TimeTravelCard(offset: time.currentOffsetFromReal,
                                   virtualDate: time.currentVirtualNow,
                                   realDate: Date())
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

    private var isRushing: Bool { settings.timeRushEnabled && settings.rushSpeed != .normal }

    /// Date-only line for the Big digits hero clock.
    private static func dateLineFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }

    /// The nerd line: Unix epoch, hexadecimal epoch, and Julian Day Number
    /// of the virtual time, one line, copy-selectable.
    nonisolated private static func technicalLine(for date: Date) -> String {
        let epoch = date.timeIntervalSince1970
        let wholeSeconds = Int64(epoch.rounded(.down))
        let fracMs = Int((epoch - epoch.rounded(.down)) * 1000)
        let hex = String(UInt64(bitPattern: wholeSeconds), radix: 16, uppercase: false)
        // Julian Day Number of the epoch's calendar day: the classic
        // integer astronomers use (JDN 2440588 = 1970-01-01).
        let daysSince1970 = Int(floor(epoch / 86_400))
        let jdn = 2_440_588 + daysSince1970
        return "epoch \(wholeSeconds).\(String(format: "%03d", fracMs))  hex 0x\(hex)  JDN \(jdn)"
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
                time.pauseDeepModeIfRunning(reason: "apply")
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
    /// Manual intent — pauses the chaos engine so the picked time sticks.
    private var pickerDateBinding: Binding<Date> {
        Binding(get: { pickedDate },
                set: { newDate in
                    pickedDate = newDate
                    guard time.overrideEnabled else { return }
                    time.pauseDeepModeIfRunning(reason: "picker")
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

    // MARK: Time Rush

    private var timeRushSection: some View {
        Section {
            Toggle(isOn: rushBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Time Rush")
                        .font(.body)
                    Text(rushSubtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .tint(DesignSystem.accent)
            .disabled(!overrideEnabled)
            .opacity(!overrideEnabled ? 0.55 : 1)

            if settings.timeRushEnabled {
                Picker("Speed", selection: rushSpeedBinding) {
                    ForEach(TimeRushSpeed.allCases) { s in
                        Text(s.title).tag(s)
                    }
                }
                .tint(DesignSystem.accent)
                Text(settings.rushSpeed.detail)
                    .font(.footnote)
                    .foregroundColor(.secondary)

                // Live "one real minute = X" translation.
                let rate = settings.rushSpeed.rawValue
                if rate != 1 {
                    HStack {
                        Text("One real minute")
                        Spacer()
                        Text(rushMinuteText(rate))
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        } header: {
            SectionHeader(title: "Time Rush")
        } footer: {
            SectionFooter(text: settings.timeRushEnabled
                ? "The virtual clock runs at \(settings.rushSpeed.title) — readouts, NTP replies and lockdownd pushes all follow. Freeze still wins: pinned means pinned."
                : "Run the clock faster, slower, frozen or backwards. One real minute becomes a chosen amount of virtual time.")
        }
    }

    private var rushSubtitle: String {
        guard settings.timeRushEnabled else { return "Run the clock at a custom speed" }
        guard settings.rushSpeed != .normal else { return "On at 1× — pick another speed to feel it" }
        return "Clock running at \(settings.rushSpeed.title)"
    }

    private var rushBinding: Binding<Bool> {
        Binding(get: { settings.timeRushEnabled },
                set: { on in
                    settings.timeRushEnabled = on
                    time.setTimeRushEnabled(on)
                })
    }

    private var rushSpeedBinding: Binding<TimeRushSpeed> {
        Binding(get: { settings.rushSpeed },
                set: { s in
                    settings.rushSpeed = s
                    time.noteRushSpeedChanged()
                })
    }

    /// What one real minute becomes at the given rate.
    private func rushMinuteText(_ rate: Double) -> String {
        let virtualSeconds = 60.0 * rate
        switch virtualSeconds {
        case ..<0:  return "runs \(Int(-virtualSeconds / 60)) min backwards"
        case 0:     return "stands still"
        case ..<60: return String(format: "%.0f s of virtual time", virtualSeconds)
        case ..<3600: return String(format: "%.1f min of virtual time", virtualSeconds / 60)
        default:    return String(format: "%.1f h of virtual time", virtualSeconds / 3600)
        }
    }

    // MARK: Event scheduler

    private var schedulerSection: some View {
        Section {
            Toggle(isOn: schedulerBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Event Scheduler")
                        .font(.body)
                    Text(schedulerSubtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .tint(DesignSystem.accent)

            if settings.schedulerEnabled {
                ForEach(settings.scheduledEvents) { event in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.title)
                            Text(Self.eventLine(event))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Menu {
                            Button("Fire Now") {
                                time.setOverrideEnabled(true)
                                time.setCustomTime(Date(timeIntervalSince1970: event.fireEpoch))
                            }
                            Button(role: .destructive) {
                                settings.scheduledEvents.removeAll { $0.id == event.id }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    settings.scheduledEvents.remove(atOffsets: offsets)
                }

                Button {
                    showingEventEditor = true
                } label: {
                    Label("Add Scheduled Event", systemImage: "plus.circle")
                }
                .disabled(!overrideEnabled)
                .opacity(!overrideEnabled ? 0.55 : 1)
            }
        } header: {
            SectionHeader(title: "Event Scheduler")
        } footer: {
            SectionFooter(text: settings.schedulerEnabled
                ? "Events fire when the VIRTUAL clock crosses their time — jump forward and a past event fires immediately. Each fires once, then leaves the list."
                : "Schedule the clock to land on a moment: pick a virtual fire time, choose whether it moves the clock, plays a sound or pushes to the device.")
        }
    }

    private var schedulerSubtitle: String {
        guard settings.schedulerEnabled else { return "Make the clock hit moments on its own" }
        let upcoming = settings.scheduledEvents
            .filter { $0.fireEpoch > time.currentVirtualNow.timeIntervalSince1970 }
            .min { $0.fireEpoch < $1.fireEpoch }
        guard let next = upcoming else {
            return settings.scheduledEvents.isEmpty ? "No events yet" : "All events fired"
        }
        let delta = next.fireEpoch - time.currentVirtualNow.timeIntervalSince1970
        return "Next: \(next.title) in \(offsetString(delta))"
    }

    private var schedulerBinding: Binding<Bool> {
        Binding(get: { settings.schedulerEnabled },
                set: { on in
                    settings.schedulerEnabled = on
                    time.noteSchedulerStateChanged()
                })
    }

    /// One-line description of a scheduled event for the row.
    private static func eventLine(_ event: ScheduledEvent) -> String {
        let f = DateFormatter()
        f.dateFormat = SettingsStore.shared.use24Hour ? "MMM d, HH:mm" : "MMM d, h:mm a"
        var actions: [String] = []
        if event.movesClock { actions.append("moves clock") }
        if event.pushesToDevice { actions.append("pushes") }
        if event.soundsAlarm { actions.append("alarm") }
        let suffix = actions.isEmpty ? "alarm only" : actions.joined(separator: " · ")
        return "\(f.string(from: Date(timeIntervalSince1970: event.fireEpoch))) — \(suffix)"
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

            Button {
                showingJumpEditor = true
            } label: {
                Label("Custom Jump Targets", systemImage: "bookmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .tint(DesignSystem.accent)
        } header: {
            SectionHeader(title: "Fun & Games")
        } footer: {
            SectionFooter(text: time.deepModeEnabled
                ? "Deep Mode is on — the clock re-rolls every \(deepIntervalShort) and every engine follows it. Configure patterns, magnitude and interval in Settings."
                : "Jump To lands the clock on famous moments; Dice Roll jumps a random ±\(Self.diceMaxText(settings.diceMaxSeconds)) from now. Deep Mode keeps re-rolling the clock automatically — patterns and interval live in Settings.")
        }
    }

    /// Dice size as human text for footers.
    private static func diceMaxText(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: return "\(seconds) s"
        case ..<3600: return "\(seconds / 60) min"
        case ..<86_400: return "\(seconds / 3600) h"
        default: return "\(seconds / 86_400) d"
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

            // Pairing status — which records exist (the route picks itself)
            HStack {
                Text("Pairing")
                Spacer()
                if pairing.rpRecord != nil {
                    StatusBadge(text: "Self-Paired · RSD", kind: .positive)
                } else if pairing.record != nil {
                    StatusBadge(text: "File · Tunnel", kind: .positive)
                } else if pairing.rpRecord == nil && pairing.record == nil {
                    StatusBadge(text: "None", kind: .neutral)
                }
            }
            if pairing.record != nil || pairing.rpRecord != nil {
                HStack {
                    Text("Pairing records")
                    Spacer()
                    Text(recordsLine)
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
                Button {
                    showingLogConsole = true
                } label: {
                    Label("Open Activity Console", systemImage: "terminal")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(DesignSystem.accent)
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

    /// Compact list of which pairing credentials exist, e.g. "file + self".
    private var recordsLine: String {
        var parts: [String] = []
        if pairing.record != nil { parts.append("file") }
        if pairing.rpRecord != nil { parts.append("self") }
        return parts.joined(separator: " + ")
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
            Text(entry.displayMessage)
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

/// The Time Travel card: the active offset translated into ever-grander
/// units ("that's X weeks / years / leap-years") plus the two dates side by
/// side, so the fun of a big warp lands. Only shows when the override is on
/// and the warp exceeds a minute — below that it stays out of the way.
struct TimeTravelCard: View {
    var offset: TimeInterval
    var virtualDate: Date
    var realDate: Date

    var body: some View {
        if abs(offset) >= 60 {
            VStack(alignment: .leading, spacing: DesignSystem.grid8) {
                MicroLabel(text: "TIME TRAVEL")
                HStack(alignment: .top, spacing: DesignSystem.grid16) {
                    Image(systemName: offset >= 0 ? "arrow.uturn.forward.circle.fill" : "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 30))
                        .foregroundColor(offset >= 0 ? DesignSystem.accent : Color.purple)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: DesignSystem.grid4) {
                        Text(headline)
                            .font(.subheadline.weight(.semibold))
                        Text(subline)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    /// "You are 4 weeks in the future" / "2 years in the past" style line.
    private var headline: String {
        let direction = offset >= 0 ? "future" : "past"
        let absOffset = abs(offset)
        let unit: (value: Double, name: String) = {
            let m = absOffset / 60, h = m / 60, d = h / 24, w = d / 7, mo = d / 30.44, y = d / 365.25
            switch absOffset {
            case 3_600..<86_400:   return (h, "hour")
            case 86_400..<604_800: return (d, "day")
            case 604_800..<2_629_800: return (w, "week")
            case 2_629_800..<31_557_600: return (mo, "month")
            default:               return (y, "year")
            }
        }()
        let value = Int(unit.value.rounded())
        let plural = value == 1 ? "" : "s"
        return "That's about \(value) \(unit.name)\(plural) in the \(direction)"
    }

    /// The two dates, one line, so the warp reads at a glance.
    private var subline: String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return "Virtual \(f.string(from: virtualDate)) · Real \(f.string(from: realDate))"
    }
}

/// Full-screen console of every sync-log entry (the Home footer shows only
/// the last few): every lockdownd push, NTP answer, drift event and system
/// line, newest first, with copy-all and clear actions and the lifetime NTP
/// request counter.
struct LogConsoleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [SyncLogEntry] = []
    @State private var requestCount = 0
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        MicroLabel(text: "LIFETIME NTP ANSWERS")
                        Spacer()
                        Text("\(requestCount)")
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                            .foregroundColor(DesignSystem.accent)
                    }
                } header: {
                    Text("Statistics")
                }
                Section {
                    if entries.isEmpty {
                        Text("No sync activity yet.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(entries) { entry in
                            SyncLogRow(entry: entry)
                        }
                    }
                } header: {
                    Text("Sync Log — \(entries.count) entries")
                }
            }
            .navigationTitle("Activity Console")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        SharedStore.clearSyncLog()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(entries.isEmpty)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        UIPasteboard.general.string = entries
                            .map { "\(Self.timeFormatter.string(from: $0.date)) [\($0.channel)] \($0.outcome == .failure ? "✗" : $0.outcome == .success ? "✓" : "·") \($0.displayMessage)" }
                            .joined(separator: "\n")
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(entries.isEmpty)
                }
            }
            .onAppear { reload() }
            .onReceive(NotificationCenter.default.publisher(for: .syncLogDidChange)) { _ in reload() }
            .onReceive(NotificationCenter.default.publisher(for: .ntpRequestCountDidChange)) { _ in reload() }
        }
    }

    private func reload() {
        entries = SharedStore.loadSyncLog()
        requestCount = SharedStore.ntpRequestCount()
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// Editor for the user's own jump targets: name + date/time wheel, saved to
/// Settings and shown in the Jump To menu when "show in menu" is on.
struct CustomJumpEditorSheet: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var picked = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Birthday)", text: $title)
                    DatePicker("Moment", selection: $picked)
                } header: {
                    SectionHeader(title: "New Jump Target")
                } footer: {
                    SectionFooter(text: "Saved jumps appear in the Jump To menu. Swipe a saved one to delete; the arrow jumps there now.")
                }

                Section {
                    ForEach(settings.customJumps) { jump in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(jump.title)
                                Text(Self.lineText(jump.epoch))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                            }
                            Spacer()
                            Button {
                                TimeManager.shared.setOverrideEnabled(true)
                                TimeManager.shared.setCustomTime(Date(timeIntervalSince1970: jump.epoch))
                            } label: {
                                Image(systemName: "arrow.right.circle")
                            }
                            .buttonStyle(.borderless)
                            .tint(DesignSystem.accent)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                settings.customJumps.removeAll { $0.id == jump.id }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    SectionHeader(title: "Saved — \(settings.customJumps.count)")
                }
            }
            .navigationTitle("Custom Jumps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmed = title.trimmingCharacters(in: .whitespaces)
                        guard !trimmed.isEmpty else { return }
                        settings.customJumps.append(
                            CustomJump(title: trimmed, epoch: picked.timeIntervalSince1970))
                        title = ""
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private static func lineText(_ epoch: Double) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: Date(timeIntervalSince1970: epoch))
    }
}

/// Editor for scheduled events: pick the virtual fire moment, then what
/// happens when it fires (move the clock, push to the device, alarm).
struct ScheduledEventEditorSheet: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var time: TimeManager
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var firesAt = Date().addingTimeInterval(300)
    @State private var movesClock = true
    @State private var target = Date().addingTimeInterval(3600)
    @State private var pushesToDevice = false
    @State private var soundsAlarm = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Event name", text: $title)
                    DatePicker("Fires at (virtual)", selection: $firesAt)
                } header: {
                    SectionHeader(title: "When")
                } footer: {
                    SectionFooter(text: "The event fires when the virtual clock crosses this moment. Jump the clock past it and it fires immediately.")
                }

                Section {
                    Toggle("Move the clock", isOn: $movesClock)
                        .tint(DesignSystem.accent)
                    if movesClock {
                        DatePicker("Clock lands on", selection: $target)
                        Toggle("Push to device clock", isOn: $pushesToDevice)
                            .tint(DesignSystem.accent)
                    }
                    Toggle("Play alarm", isOn: $soundsAlarm)
                        .tint(DesignSystem.accent)
                } header: {
                    SectionHeader(title: "What Happens")
                } footer: {
                    SectionFooter(text: "Move the clock snaps it to the landing time. Push sends the new reading to the device via lockdownd (Lockdown mode). Alarm plays sound and haptic per Settings.")
                }
            }
            .navigationTitle("Scheduled Event")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        settings.scheduledEvents.append(ScheduledEvent(
                            title: title.trimmingCharacters(in: .whitespaces).isEmpty
                                ? "Event \(settings.scheduledEvents.count + 1)"
                                : title.trimmingCharacters(in: .whitespaces),
                            fireEpoch: firesAt.timeIntervalSince1970,
                            targetEpoch: target.timeIntervalSince1970,
                            movesClock: movesClock,
                            pushesToDevice: pushesToDevice,
                            soundsAlarm: soundsAlarm))
                        if !settings.schedulerEnabled {
                            settings.schedulerEnabled = true
                            time.noteSchedulerStateChanged()
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Sparkline of the last two minutes of drift (device clock − virtual
/// clock), one sample per second. Pure SwiftUI: bars from the midline,
/// scaled so the drift threshold is always visible; flat at zero means the
/// phone's clock is following iTimer's virtual time exactly.
struct DriftSparkline: View {
    var samples: [Double]
    var threshold: Double

    private static let midline = Color.secondary.opacity(0.35)

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.grid4) {
            HStack(spacing: DesignSystem.grid8) {
                MicroLabel(text: "DRIFT TELEMETRY")
                Spacer()
                if let last = samples.last {
                    Text(String(format: "%+.2f s", last))
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundColor(abs(last) > threshold ? DesignSystem.error : Color.secondary)
                }
            }
            GeometryReader { geo in
                let chartHeight: CGFloat = geo.size.height
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Self.midline)
                        .frame(height: 1)
                        .offset(y: chartHeight / 2 - 0.5)
                    Self.barsView(samples: samples,
                                  threshold: threshold,
                                  width: geo.size.width,
                                  height: chartHeight)
                }
            }
            .frame(height: 44)
        }
    }

    /// The bar row, built standalone so the GeometryReader closure stays
    /// trivial for the type-checker.
    private static func barsView(samples: [Double],
                                 threshold: Double,
                                 width: CGFloat,
                                 height: CGFloat) -> some View {
        let scale: CGFloat = height / 2 / CGFloat(max(threshold, 0.5))
        let halfHeight: CGFloat = height / 2
        let barW: CGFloat = barWidth(sampleCount: samples.count, total: width)
        return HStack(alignment: .center, spacing: 1) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                DriftSparkBar(sample: sample,
                              scale: scale,
                              halfHeight: halfHeight,
                              width: barW,
                              overThreshold: abs(sample) > threshold)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: height)
    }

    /// Bar width so the history fills the available width at the 120-sample
    /// cap without ever over-drawing.
    private static func barWidth(sampleCount: Int, total: CGFloat) -> CGFloat {
        let count = max(sampleCount, 60)
        return max(1, (total - CGFloat(count)) / CGFloat(count))
    }
}

/// One bar of the drift sparkline. Extracted so the parent expression stays
/// simple enough for the Swift type-checker.
private struct DriftSparkBar: View {
    let sample: Double
    let scale: CGFloat
    let halfHeight: CGFloat
    let width: CGFloat
    let overThreshold: Bool

    var body: some View {
        let magnitude = CGFloat(abs(sample)) * scale
        let height = min(max(magnitude, sample == 0 ? 0.5 : 1.5), halfHeight)
        let drop: CGFloat = sample >= 0 ? -magnitude / 2 : magnitude / 2
        return Rectangle()
            .fill(overThreshold
                  ? DesignSystem.error.opacity(0.75)
                  : DesignSystem.accent.opacity(0.55))
            .frame(width: width, height: height)
            .offset(y: drop)
    }
}
