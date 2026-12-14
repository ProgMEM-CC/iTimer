import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Settings ▸ Imports, Deep Mode, Routing & Engine Settings.
///
/// UI note: there is exactly ONE `.fileImporter` on this view, driven by
/// `importKind`. Attaching two `.fileImporter` modifiers to the same view
/// (the earlier layout) is a known SwiftUI defect — the second sheet
/// silently fails to present, which is why the pairing picker appeared
/// dead. One modifier presenting with per-kind content types is the fix.
struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var pairing: PairingStore
    @EnvironmentObject private var tunnel: TunnelMonitor
    @EnvironmentObject private var syncEngine: LockdownSyncEngine
    @EnvironmentObject private var ntp: NTPServerEngine
    @ObservedObject private var rulesServer = LocalhostRulesServer.shared

    /// Which file the single importer is presenting for. Non-nil while the
    /// sheet is up; set BEFORE `showingImporter` flips true and cleared in
    /// the completion so the kind always survives the round-trip.
    private enum ImportKind {
        case pairing
        case domains
    }

    @State private var showingImporter = false
    @State private var importKind: ImportKind?
    @State private var importMessage: String?
    @State private var showingDomainEditor = false
    @State private var showingDeletePairingConfirm = false
    @State private var showingPastePairing = false
    @State private var showingResetAllConfirm = false
    @State private var snippetProxy: ProxyApp = .singBox
    /// Status/error line for the self-pairing flow (drives the PIN sheet too).
    @State private var selfPairingMessage: String?
    @State private var showingPairingPIN = false

    var body: some View {
        Form {
            deepModeSection
            timeRushSettingsSection
            importSection
            engineSection
            modeSpecificSections
            backgroundSection
            alarmsSection
            diceSection
            displaySection
            accentSection
            automationSection
            dangerZoneSection
            aboutSection
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settings.ntpPort) { _ in restartNTPIfNeeded() }
        .onChange(of: settings.ntpBind) { _ in restartNTPIfNeeded() }
        .onChange(of: settings.deepPattern) { _ in reconfigureDeepTimer() }
        .onChange(of: settings.deepInterval) { _ in reconfigureDeepTimer() }
        // The ONE file importer for both import buttons (see class comment).
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: activeImportTypes,
                      allowsMultipleSelection: false) { result in
            let kind = importKind ?? .pairing
            importKind = nil
            handleImport(kind, result)
        }
        .alert("Delete Pairing File", isPresented: $showingDeletePairingConfirm) {
            Button("Delete", role: .destructive) { pairing.deletePairing() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The stored host certificate, private key and device record will be removed from the Keychain.")
        }
        .alert("Reset All Settings", isPresented: $showingResetAllConfirm) {
            Button("Reset", role: .destructive) {
                TimeManager.shared.setDeepModeEnabled(false)
                settings.resetAllSettings()
                NTPServerEngine.shared.stop()
                InterceptorManager.shared.update(state: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every setting returns to its default; engines stop. The imported pairing file and the current virtual time are kept.")
        }
        .alert("Import", isPresented: Binding(
            get: { importMessage != nil },
            set: { if !$0 { importMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importMessage ?? "")
        }
        .sheet(isPresented: $showingDomainEditor) {
            DomainEditorSheet()
                .environmentObject(settings)
        }
        .sheet(isPresented: $showingPastePairing) {
            PastePairingSheet { message in
                importMessage = message
            }
            .environmentObject(pairing)
        }
        // iOS 27 self-pairing: PIN surface. Closing the sheet does NOT
        // cancel the run — pairing keeps advertising in the background and
        // the outcome surfaces in the import alert / sync log.
        .sheet(isPresented: $showingPairingPIN) {
            SelfPairingPINSheet(controller: SelfPairingController.shared) { outcome in
                importMessage = outcome
            }
            .presentationDetents([.medium])
        }
    }

    // MARK: Deep Mode

    private var deepModeSection: some View {
        Section {
            Toggle(isOn: deepModeBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Deep Mode")
                        .font(.headline)
                    Text(deepModeSubtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.large)
            .tint(Color.purple)
            .disabled(!time.overrideEnabled)
            .opacity(time.overrideEnabled ? 1 : 0.55)

            if time.deepModePaused {
                // The chaos engine was paused by a manual clock set (picker,
                // jump, dice) so the picked time sticks — one tap resumes it.
                Button {
                    time.resumeDeepModeIfPaused()
                } label: {
                    Label("Resume Chaos (paused by manual set)", systemImage: "play.circle")
                        .foregroundColor(.primary)
                }
            }

            if time.deepModeEnabled {
                Picker("Pattern", selection: $settings.deepPattern) {
                    ForEach(DeepModePattern.allCases) { p in
                        Text(p.title).tag(p)
                    }
                }
                .tint(Color.purple)
                if settings.deepPattern.usesMagnitude {
                    Picker("Magnitude", selection: $settings.deepMagnitude) {
                        ForEach(DeepMagnitude.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .tint(Color.purple)
                }
                Stepper(value: $settings.deepInterval, in: 1...300) {
                    HStack {
                        Text("Every")
                        Spacer()
                        Text(deepIntervalText)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
                Button {
                    time.deepStepNow()
                } label: {
                    Label("Roll Once Now", systemImage: "dice")
                }
                .disabled(!time.deepModeEnabled)
            }
        } header: {
            SectionHeader(title: "Deep Mode")
        } footer: {
            SectionFooter(text: settings.deepPattern.detail
                          + " While enabled, the clock keeps re-rolling on every tick — and every engine mode (lockdownd pushes, NTP replies, VPN interception) serves the chaos. Needs the master override on.")
        }
    }

    private var deepModeBinding: Binding<Bool> {
        Binding(get: { time.deepModeEnabled },
                set: { time.setDeepModeEnabled($0) })
    }

    private var deepModeSubtitle: String {
        if time.deepModePaused {
            return "Paused — a manual set landed the clock; resume to restart the chaos"
        }
        return time.deepModeEnabled
            ? "Chaos engine running — \(settings.deepPattern.title)"
            : "Keep changing the time to random values"
    }

    /// Pattern / interval changes restart the chaos timer live (without
    /// rolling the clock an extra time).
    private func reconfigureDeepTimer() {
        time.noteDeepSettingsChanged()
    }

    private var deepIntervalText: String {
        let s = settings.deepInterval
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return String(format: "%.1f h", Double(s) / 3600)
    }

    private var time: TimeManager { TimeManager.shared }

    // MARK: Engine mode

    private var engineSection: some View {
        Section {
            Picker("Routing & Sync Engine", selection: engineBinding) {
                ForEach(EngineMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .tint(DesignSystem.accent)

            if settings.engineMode == .vpnInterceptor {
                Text("The VPN Interceptor needs the network-extension entitlement, granted by TrollStore, paid developer or enterprise signing.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            SectionHeader(title: "Routing & Sync Engine")
        } footer: {
            SectionFooter(text: settings.engineMode.subtitle)
        }
    }

    private var engineBinding: Binding<EngineMode> {
        Binding(get: { settings.engineMode },
                set: { newMode in
                    settings.engineMode = newMode
                    syncEngine.noteConfigurationChanged()
                    applyEngineConsequences()
                })
    }

    /// Side effects of switching engine mode: start/stop the engines. The
    /// localhost rules server follows the NTP server (the document points
    /// Clash at the NTP bind address, so it is only meaningful while that
    /// server is up) but can also be forced on in its own section.
    private func applyEngineConsequences() {
        switch settings.engineMode {
        case .ntpServer:
            NTPServerEngine.shared.start(port: settings.ntpPort,
                                         bind: settings.ntpBind.host)
            if settings.localhostRulesEnabled {
                LocalhostRulesServer.shared.start()
            }
        case .lockdownPairing:
            NTPServerEngine.shared.stop()
            InterceptorManager.shared.update(state: false)
        case .vpnInterceptor:
            NTPServerEngine.shared.stop()
            if settings.interceptorEnabled {
                InterceptorManager.shared.update(state: true)
            }
        }
    }

    /// Port / bind changes apply live: restart the listener while it runs.
    private func restartNTPIfNeeded() {
        guard settings.engineMode == .ntpServer, ntp.isRunning else { return }
        ntp.start(port: settings.ntpPort, bind: settings.ntpBind.host)
    }

    /// Localhost rules server on/off: start or stop serving the Clash
    /// override document immediately.
    private var localhostRulesBinding: Binding<Bool> {
        Binding(get: { settings.localhostRulesEnabled },
                set: { on in
                    settings.localhostRulesEnabled = on
                    if on {
                        LocalhostRulesServer.shared.start()
                    } else {
                        LocalhostRulesServer.shared.stop()
                    }
                })
    }

    /// Tiny confirmation haptic after a copy tap.
    private func copyHaptic() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    // MARK: Imports

    /// Pairing records come as `.mobiledevicepairing`, `.plist`, `.xml` or
    /// extension-less exports. The mobiledevicepairing type is DECLARED in
    /// the app's Info.plist (UTExportedTypeDeclarations) and looked up by its
    /// stable identifier — the earlier `UTType(filenameExtension:)` call
    /// returned a dynamic `dyn.*` type, which makes the document picker grey
    /// out EVERY file. `.data` keeps binary plists and extension-less exports
    /// selectable; without it the picker only enables files the system
    /// already indexed.
    private static let pairingTypes: [UTType] = {
        var types: [UTType] = [.xml, .propertyList, .data]
        if let mobile = UTType("com.itimer.mobiledevicepairing") {
            types.insert(mobile, at: 0)
        }
        return types
    }()

    /// Domain lists: `.txt` / `.list` / `.json` exports from any tool. `.list`
    /// is declared in Info.plist; `.data` keeps unknown extensions selectable.
    private static let domainTypes: [UTType] = {
        var types: [UTType] = [.plainText, .json, .data]
        if let list = UTType("com.itimer.domainlist") {
            types.insert(list, at: 0)
        }
        return types
    }()

    private var activeImportTypes: [UTType] {
        importKind == .domains ? Self.domainTypes : Self.pairingTypes
    }

    private var importSection: some View {
        Section {
            // Domain list only — pairing-file import lives in the Pairing
            // File section, shown only when that method is selected.
            Button {
                importKind = .domains
                showingImporter = true
            } label: {
                Label("Import Time Server / Domain List", systemImage: "square.and.arrow.down")
                    .foregroundColor(.primary)
            }
            Button {
                showingDomainEditor = true
            } label: {
                Label("Edit Domain List (\(settings.ntpDomains.count))", systemImage: "list.bullet")
                    .foregroundColor(.primary)
            }
        } header: {
            SectionHeader(title: "Imports")
        } footer: {
            SectionFooter(text: "Domain lists: one domain per line (.txt / .list) or a JSON array. Pairing files import from the Pairing File section once that method is selected.")
        }
    }

    // MARK: Mode-specific sections

    @ViewBuilder
    private var modeSpecificSections: some View {
        switch settings.engineMode {
        case .lockdownPairing: lockdownSections
        case .ntpServer:      ntpSections
        case .vpnInterceptor: interceptorSections
        }
    }

    // MARK: Mode 1: Lockdown pairing

    private var lockdownSections: some View {
        Group {
            Section {
                LabeledRow(label: "This iPhone", value: SettingsStore.osVersionLabel)
                LabeledRow(label: "Active route", value: activeRouteLabel)
                Text("Pushes route automatically — no method to pick: a self-pairing record (iOS 27, no VPN needed) wins when present; otherwise the imported pairing file goes over the VPN tunnel.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                SectionHeader(title: "Lockdown Push Route")
            } footer: {
                SectionFooter(text: "Self Pair (iOS 27 RemotePairing, RSD tunnel) or Pairing File (classic lockdownd over StosVPN / LocalDevVPN) — whichever credential exists is used. A self-pairing record always wins because it needs no tunnel.")
            }

            // Self-pairing controls: only meaningful when the route is (or
            // can be) selected. On iOS 27 the whole flow lives here; below 27
            // the section is replaced by a one-line explanation.
            if SettingsStore.supportsSelfPairing {
                Section {
                    if let rp = pairing.rpRecord {
                        HStack {
                            MicroLabel(text: "SELF-PAIRED (iOS 27)")
                            Spacer()
                            StatusBadge(text: "Paired", kind: .positive)
                        }
                        LabeledRow(label: "Device", value: rp.deviceName)
                        HStack {
                            Text("Paired at")
                            Spacer()
                            Text(rp.pairedAt, style: .date)
                                .foregroundColor(.secondary)
                        }
                        Button(role: .destructive) {
                            pairing.deleteRPRecord()
                        } label: {
                            Text("Forget Self-Pairing")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.red)
                    } else {
                        Button {
                            startSelfPairing()
                        } label: {
                            Label("Pair This iPhone (iOS 27)", systemImage: "link.badge.plus")
                                .foregroundColor(.primary)
                        }
                        .disabled(SelfPairingController.shared.isBusy)
                        if SelfPairingController.shared.isRunning {
                            Button {
                                showingPairingPIN = true
                            } label: {
                                Label("Show PIN & Status", systemImage: "eye")
                            }
                            LabeledRow(label: "Status", value: SelfPairingController.shared.statusText)
                        }
                        if let rpErr = selfPairingMessage {
                            Text(rpErr)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Push endpoint for the RSD route (49152 is where iOS 27
                    // serves remotepairingdeviced; moved when the port is
                    // held).
                    if pairing.rpRecord != nil {
                        TextField("Host", text: $settings.rsEndpointHost)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Stepper(value: $settings.rsEndpointPort, in: 1024...65535) {
                            HStack {
                                Text("RSD port")
                                Spacer()
                                Text(String(settings.rsEndpointPort))
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                } header: {
                    SectionHeader(title: "Self-Pairing (iOS 27)")
                } footer: {
                    SectionFooter(text: "Tap Pair, then open Settings › Privacy & Security › Developer Mode, scroll to the bottom and tap the “iTimer” host. Keep this phone on Wi-Fi; you can switch apps — iTimer keeps advertising in the background and the PIN also arrives as a notification. After pairing, clock pushes travel the phone's own RSD tunnel with no computer or VPN.")
                }
            } else {
                Section {
                    Text("Self Pairing needs iOS 27 — this iPhone runs \(SettingsStore.osVersionLabel), so only the Pairing File route is available.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    SectionHeader(title: "Self-Pairing (iOS 27)")
                } footer: {
                    SectionFooter(text: "The phone's Developer-Mode pairing screen (Settings › Privacy & Security › Developer Mode) appears from iOS 27; older systems have no RemotePairing listener for iTimer to advertise to.")
                }
            }

            // Pairing File section: import / paste / paired-device rows.
            // Always visible — the push route picks itself by whichever
            // credential exists, so both credential sections stay shown.
            Section {
                Button {
                    importKind = .pairing
                    showingImporter = true
                } label: {
                    Label("Import Pairing File", systemImage: "square.and.arrow.down")
                        .foregroundColor(.primary)
                }
                Button {
                    showingPastePairing = true
                } label: {
                    Label("Paste Pairing Text", systemImage: "doc.on.clipboard")
                        .foregroundColor(.primary)
                }

                if let rec = pairing.record {
                    VStack(alignment: .leading, spacing: DesignSystem.grid8) {
                        HStack {
                            MicroLabel(text: "PAIRED DEVICE")
                            Spacer()
                            StatusBadge(text: "Imported", kind: .positive)
                        }
                        LabeledRow(label: "Name", value: rec.deviceName)
                        LabeledRow(label: "UDID", value: Self.shortened(rec.udid))
                        LabeledRow(label: "HostID", value: Self.shortened(rec.hostID))
                        LabeledRow(label: "System BUID", value: Self.shortened(rec.systemBUID))
                        HStack {
                            Button("Replace") {
                                importKind = .pairing
                                showingImporter = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(role: .destructive) { showingDeletePairingConfirm = true } label: {
                                Text("Delete")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.red)
                        }
                    }
                    .padding(.vertical, 4)
                } else if PairingStore.shared.rpRecord != nil {
                    // No classic record, but an RP-format file was imported —
                    // it pushes over the RSD listener, no VPN tunnel needed.
                    HStack {
                        MicroLabel(text: "RP-FORMAT RECORD")
                        Spacer()
                        StatusBadge(text: "Imported", kind: .positive)
                    }
                    Text("The imported file is RemotePairing-format, so its pushes travel the phone's RSD listener (no VPN tunnel needed).")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Text("No pairing file imported yet — import one from idevice_pair, idevicepair or pymobiledevice3.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                SectionHeader(title: "Pairing File (computer)")
            } footer: {
                SectionFooter(text: "Classic lockdownd records (HostID / SystemBUID / certificates) or RP-format .mobiledevicepairing exports — the importer recognizes both. On iOS 26.4+ the phone rejects classic records, so use an RP-format file there.")
            }

            Section {
                // Tunnel preset picker.
                Picker("Tunnel Preset", selection: $settings.tunnelPreset) {
                    ForEach(TunnelPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .tint(DesignSystem.accent)

                if settings.tunnelPreset == .custom {
                    TextField("IP address", text: $settings.customHost)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Port", text: $settings.customPort)
                        .keyboardType(.numberPad)
                }

                // Tunnel status with quick-launch.
                HStack {
                    Text("Tunnel status")
                    Spacer()
                    if tunnel.tunnelActive {
                        StatusBadge(text: "Lockdown Tunnel Active", kind: .positive)
                    } else if tunnel.anyTunnelActive {
                        StatusBadge(text: "Tunnel (other subnet)", kind: .neutral)
                    } else {
                        StatusBadge(text: "Tunnel Not Detected", kind: .warning)
                    }
                }
                // Every discovered utun with address + MTU (sing-box / Clash
                // TUN devices appear here with their configured MTU).
                ForEach(tunnel.tunnelDetails) { info in
                    LabeledRow(label: info.id,
                               value: "\(info.address) · MTU \(info.mtu)\(info.isLockdown ? " · lockdown" : "")")
                }
                if !tunnel.tunnelActive {
                    HStack(spacing: DesignSystem.grid8) {
                        Button {
                            Task { await TunnelController.open(.localDevVPN) }
                        } label: {
                            Label("LocalDevVPN", systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            Task { await TunnelController.open(.stosVPN) }
                        } label: {
                            Label("StosVPN", systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("Quick-launch opens the VPN app when it is installed.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // Port mode (standard vs RemoteXPC/CoreDevice).
                Picker("Service", selection: $settings.lockdownPortMode) {
                    ForEach(LockdownPortMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .tint(DesignSystem.accent)
            } header: {
                SectionHeader(title: "Lockdown Clock Push")
            } footer: {
                SectionFooter(text: "lockdownd over StosVPN / LocalDevVPN — works on any free Apple ID. Endpoint: \(settings.effectiveTunnelEndpoint.host):\(settings.effectiveTunnelEndpoint.port). sing-box / Clash users: their TUN shows up in the tunnel list above; lockdown needs the 10.7.0.x forwarder.")
            }

            Section {
                Toggle("Sync Whenever Out of Sync", isOn: $settings.autoSyncOnDrift)
                    .tint(DesignSystem.accent)
                Stepper(value: $settings.driftThreshold, in: 0.5...30, step: 0.5) {
                    HStack {
                        Text("Drift threshold")
                        Spacer()
                        Text("\(settings.driftThreshold, specifier: "%.1f") s")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }

                // Time zone push — applies to BOTH routes (classic lockdownd
                // SetValue TimeZone and the RSD tunnel flight), so it lives
                // here rather than under either route's section.
                Toggle("Also set time zone", isOn: $settings.pushTimeZone)
                    .tint(DesignSystem.accent)
                if settings.pushTimeZone {
                    Picker("Time zone", selection: $settings.timeZoneID) {
                        ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                }

                Button {
                    Task { await syncEngine.syncNow() }
                } label: {
                    HStack {
                        Text("Sync Clock Now")
                        if syncEngine.isSyncing { Spacer(); ProgressView() }
                    }
                }
                .disabled(syncEngine.isSyncing || !hasAnyPairing)

                // Diagnostic flight: one real push whose result (with an
                // actionable hint on failure) shows right below.
                Button {
                    Task { await syncEngine.testPush() }
                } label: {
                    Label("Test Push (show exact error)", systemImage: "stethoscope")
                }
                .disabled(syncEngine.isSyncing || !hasAnyPairing)

                if let result = syncEngine.lastResult {
                    Text(result.message)
                        .font(.footnote)
                        .foregroundColor(result.success ? Color.secondary : DesignSystem.error)
                }
                if syncEngine.consecutivePushFailures > 0 {
                    HStack {
                        Text("Auto-sync backoff")
                        Spacer()
                        StatusBadge(text: "\(syncEngine.consecutivePushFailures) failed · retrying in \(Int(syncEngine.nextBackoffRemaining())) s",
                                    kind: .negative)
                    }
                    Text("Automatic pushes pause briefly after failures so the log stays readable. Manual pushes (Sync Clock Now, Test Push, Apply) always run immediately.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                SectionHeader(title: "Auto-Sync on Drift")
            } footer: {
                SectionFooter(text: "iTimer watches Date() against its expected virtual clock. When iOS's timed daemon snaps the clock back — say after Wi-Fi or Airplane Mode changes — a lockdownd SetValue is pushed over the tunnel to restore the custom time. Threshold defaults to 1.5 seconds.")
            }
        }
    }

    /// Whether any pairing credential exists for the lockdown engine.
    private var hasAnyPairing: Bool {
        pairing.record != nil || pairing.rpRecord != nil
    }

    /// Which route the next push will take, for the Push Route header row.
    /// Auto-routing: RP record wins (no tunnel needed), then the classic
    /// file record over the tunnel, else nothing has been set up yet.
    private var activeRouteLabel: String {
        if PairingStore.shared.rpRecord != nil { return "Self Pair · RSD tunnel" }
        if PairingStore.shared.record != nil { return "Pairing File · VPN tunnel" }
        return "No credential yet"
    }

    // MARK: Mode 2: Standalone NTP server

    private var ntpSections: some View {
        Group {
            Section {
                Picker("Bind address", selection: $settings.ntpBind) {
                    ForEach(NTPBindAddress.allCases) { bind in
                        Text(bind.title).tag(bind)
                    }
                }
                .tint(DesignSystem.accent)
                Picker("Port", selection: $settings.ntpPort) {
                    ForEach(Self.ntpPortChoices, id: \.self) { p in
                        Text(String(p)).tag(p)
                    }
                }
                .tint(DesignSystem.accent)
                Stepper(value: $settings.ntpStratum, in: 1...15) {
                    HStack {
                        Text("Stratum")
                        Spacer()
                        Text(String(settings.ntpStratum))
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
                LabeledRow(label: "Server status", value: serverStatus)
            } header: {
                SectionHeader(title: "NTP Server (RFC 5905)")
            } footer: {
                SectionFooter(text: "Replies to 48-byte NTPv3/NTPv4 requests with LI=0, Mode=4, Stratum as chosen, and 64-bit NTP-epoch timestamps from the virtual clock. Port and bind changes apply immediately.")
            }

            Section {
                Toggle("Localhost Rules Server", isOn: localhostRulesBinding)
                    .tint(DesignSystem.accent)
                if settings.localhostRulesEnabled {
                    HStack {
                        Text("Import URL")
                        Spacer()
                        Text(LocalhostRulesServer.url)
                            .font(.footnote.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Button {
                        UIPasteboard.general.string = LocalhostRulesServer.url
                        copyHaptic()
                    } label: {
                        Label("Copy Import URL", systemImage: "doc.on.doc")
                    }
                    LabeledRow(label: "Server",
                               value: rulesServer.isRunning ? "Listening on 127.0.0.1:9280" : "Starting…")
                    Text("In Clash: Profiles › Import from URL, paste the URL, then apply the downloaded profile. iTimer serves the rules file right on this phone — no external host needed.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                SectionHeader(title: "Localhost Rules (Clash Import from URL)")
            } footer: {
                SectionFooter(text: "Hosts the current domain list as a mihomo override at the URL above. The server binds 127.0.0.1 only; Clash on this phone fetches it directly. Toggle it off to stop serving.")
            }

            Section {
                Picker("Copy snippet for", selection: $snippetProxy) {
                    ForEach(ProxyApp.allCases) { app in
                        Text(app.title).tag(app)
                    }
                }
                .tint(DesignSystem.accent)
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(snippetText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.85))
                        .textSelection(.enabled)
                        .padding(DesignSystem.grid12)
                }
                .frame(maxHeight: 120)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                Button {
                    UIPasteboard.general.string = snippetText
                    copyHaptic()
                } label: {
                    Label("Copy \(snippetProxy.title) Snippet", systemImage: "doc.on.doc")
                }
                Text("Snippets carry no comments — paste them straight into the tool's config.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                SectionHeader(title: "External Proxy Routing")
            } footer: {
                SectionFooter(text: "Map the imported domain list to \(settings.ntpBind.host):\(settings.ntpPort). Formats: sing-box and sing-box MT (JSON), Clash / mihomo (YAML hosts + fake-ip-filter), Shadowrocket, Surge, Stash, or dnsmasq for a LAN router.")
            }

            // Clash's GUI has no TUN/DNS field editor, so these are the
            // exact values to retype into Clash by hand — one row per field,
            // each with its own copy button.
            Section {
                ForEach(Array(RoutingSnippet.clashTUNFields(host: settings.ntpBind.host,
                                                            port: settings.ntpPort,
                                                            domains: settings.ntpDomains).enumerated()),
                        id: \.offset) { _, field in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(field.label)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Button {
                                UIPasteboard.general.string = field.value
                                copyHaptic()
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.footnote)
                            }
                            .buttonStyle(.borderless)
                        }
                        Text(field.value)
                            .font(.footnote.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                SectionHeader(title: "Clash TUN — Manual Entry Fields")
            } footer: {
                SectionFooter(text: "Clash exposes no TUN editor, so enter these values by hand in Clash's settings: DNS hijack points at iTimer's server, the fake-ip filter keeps NTP domains resolving to it, and the rules force those flows DIRECT. Tap the copy icon next to a row to copy just that value.")
            }
        }
    }

    private var snippetText: String {
        RoutingSnippet.snippet(for: snippetProxy,
                               domains: settings.ntpDomains,
                               host: settings.ntpBind.host,
                               port: settings.ntpPort)
    }

    private static let ntpPortChoices: [UInt16] = [12300, 123, 8123, 9123]

    private var serverStatus: String {
        if ntp.isRunning {
            return "Listening on \(ntp.bindHost):\(ntp.boundPort)"
        }
        return "Stopped"
    }

    // MARK: Mode 3: VPN interceptor

    private var interceptorSections: some View {
        Section {
            Toggle("Enable VPN Interceptor", isOn: interceptorBinding)
                .tint(DesignSystem.accent)
            LabeledRow(label: "Tunnel status", value: interceptorStatusText)
            LabeledRow(label: "Domains captured", value: "\(settings.ntpDomains.count)")
            LabeledRow(label: "Extension", value: extensionStatusText)
            Stepper(value: $settings.tunnelMTU, in: 1280...9000, step: 20) {
                HStack {
                    Text("TUN MTU")
                    Spacer()
                    Text(String(settings.tunnelMTU))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
            if settings.interceptorEnabled && !Self.hasTunnelCapability {
                HStack {
                    StatusBadge(text: "Extension unavailable", kind: .warning)
                    Spacer()
                }
                Text("The PacketTunnel extension is missing from this install — free-Apple-ID sideload tools strip it when re-signing. Use TrollStore or a paid/enterprise signing with the network-extension entitlement to enable interception.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            SectionHeader(title: "VPN Interceptor Mode")
        } footer: {
            SectionFooter(text: "Intercepts DNS for the domain list and UDP port 123 inside iTimer via a NEPacketTunnelProvider, sharing state through the App Group group.com.itimer.shared. MTU applies on the next tunnel start; 1280 is the IPv6 minimum, 1400 the default.")
        }
    }

    /// Binding that starts/stops the NETunnelProvider when the user flips the
    /// interceptor toggle (requires the embedded extension).
    private var interceptorBinding: Binding<Bool> {
        Binding(get: { settings.interceptorEnabled },
                set: { newValue in
                    settings.interceptorEnabled = newValue
                    InterceptorManager.shared.update(state: newValue)
                })
    }

    private var interceptorStatusText: String {
        switch InterceptorManager.shared.tunnelStatus {
        case .connected: return "Connected"
        case .connecting, .reasserting: return "Connecting"
        case .disconnecting: return "Disconnecting"
        case .disconnected: return "Disconnected"
        case .invalid: return "Unavailable"
        @unknown default: return "Unknown"
        }
    }

    /// Whether this binary embeds the PacketTunnel extension: the app bundle
    /// contains a PlugIns/*.appex directory.
    private static var hasTunnelCapability: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let contents = try? FileManager.default.contentsOfDirectory(
                at: plugins, includingPropertiesForKeys: nil) else { return false }
        return contents.contains { $0.pathExtension == "appex" }
    }

    private var extensionStatusText: String {
        Self.hasTunnelCapability ? "Embedded" : "Stripped / unavailable"
    }

    // MARK: Background keep-alive

    private var backgroundSection: some View {
        Section {
            Toggle("Run in Background", isOn: backgroundRunBinding)
                .tint(DesignSystem.accent)
            if settings.backgroundRunEnabled {
                Picker("Persistence method", selection: $settings.keepAliveMethod) {
                    ForEach(KeepAliveMethod.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .tint(DesignSystem.accent)
                Text(settings.keepAliveMethod.detail)
                    .font(.footnote)
                    .foregroundColor(.secondary)

                // Live status line.
                HStack {
                    Text("Status")
                    Spacer()
                    let keepAlive = BackgroundKeepAliveManager.shared
                    Group {
                        if keepAlive.isRunning {
                            StatusBadge(text: statusTextForKeepAlive, kind: .positive)
                        } else {
                            StatusBadge(text: "Inactive", kind: .neutral)
                        }
                    }
                }
                if settings.keepAliveMethod == .location || settings.keepAliveMethod == .hybrid {
                    Button("Request Location Permission") {
                        BackgroundKeepAliveManager.shared.requestLocationPermission()
                    }
                    HStack {
                        Text("Location permission")
                        Spacer()
                        switch BackgroundKeepAliveManager.shared.locationStatus {
                        case .authorizedAlways:
                            StatusBadge(text: "Always", kind: .positive)
                        case .authorizedWhenInUse:
                            StatusBadge(text: "While Using", kind: .warning)
                        case .denied:
                            StatusBadge(text: "Denied", kind: .negative)
                        case .notDetermined:
                            StatusBadge(text: "Not Asked", kind: .neutral)
                        case .restricted:
                            StatusBadge(text: "Restricted", kind: .negative)
                        @unknown default:
                            StatusBadge(text: "Unknown", kind: .neutral)
                        }
                    }
                }
            }
        } header: {
            SectionHeader(title: "Background Keep-Alive")
        } footer: {
            SectionFooter(text: "Off by default. When enabled, keeps the NTP server and drift-correction loop running while the app is backgrounded or the screen is locked.")
        }
    }

    private var statusTextForKeepAlive: String {
        let m = BackgroundKeepAliveManager.shared
        switch (m.audioActive, m.locationActive) {
        case (true, true):   return "Audio + Location"
        case (true, false):  return "Silent Audio"
        case (false, true):  return "Location"
        case (false, false): return "Inactive"
        }
    }

    private var backgroundRunBinding: Binding<Bool> {
        Binding(get: { settings.backgroundRunEnabled },
                set: { newValue in
                    settings.backgroundRunEnabled = newValue
                    BackgroundKeepAliveManager.shared.update(settings: settings)
                })
    }

    // MARK: Display & feel

    private var displaySection: some View {
        Section {
            Toggle("24-hour clock", isOn: $settings.use24Hour)
                .tint(DesignSystem.accent)
            Toggle("Haptics on time actions", isOn: $settings.hapticsEnabled)
                .tint(DesignSystem.accent)
            Toggle("Seconds bar under the clock", isOn: $settings.showSecondsBar)
                .tint(DesignSystem.accent)
            Toggle("Show real reference clock", isOn: $settings.showRealClock)
                .tint(DesignSystem.accent)
            Toggle("Technical readout (epoch · hex · JDN)", isOn: $settings.showTechnicalReadout)
                .tint(DesignSystem.accent)
            Picker("Hero clock style", selection: $settings.clockStyle) {
                ForEach(ClockDisplayStyle.allCases) { s in
                    Text(s.title).tag(s)
                }
            }
            .tint(DesignSystem.accent)
            Text(settings.clockStyle.detail)
                .font(.footnote)
                .foregroundColor(.secondary)
        } header: {
            SectionHeader(title: "Display & Feel")
        } footer: {
            SectionFooter(text: "24-hour controls the big Clock readout. Haptics fire on apply, quick shifts, jumps and dice rolls. The seconds bar sweeps once per virtual minute. The technical readout adds the epoch / hex / Julian Day line under the hero clock, and the drift sparkline on Home tracks how far the device clock wanders from the virtual one.")
        }
    }

    // MARK: Accent picker

    private var accentSection: some View {
        Section {
            Picker("App tint", selection: $settings.accentChoice) {
                ForEach(AccentChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .tint(DesignSystem.accent)
            HStack(spacing: DesignSystem.grid12) {
                ForEach(AccentChoice.allCases) { choice in
                    Circle()
                        .fill(choice.color)
                        .frame(width: 22, height: 22)
                        .overlay(
                            Circle().strokeBorder(
                                settings.accentChoice == choice
                                    ? Color.primary.opacity(0.6) : Color.clear,
                                lineWidth: 2)
                        )
                        .onTapGesture { settings.accentChoice = choice }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        } header: {
            SectionHeader(title: "Accent Color")
        } footer: {
            SectionFooter(text: "Retints the whole app: hero clock, toggles, buttons and badges. All choices are system colors, so light and dark mode keep their contrast.")
        }
    }

    // MARK: Alarms

    private var alarmsSection: some View {
        Section {
            Picker("Drift alarm", selection: $settings.driftAlarmStyle) {
                ForEach(DriftAlarmStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .tint(DesignSystem.accent)
            Toggle("Haptic on scheduled events", isOn: $settings.eventHaptic)
                .tint(DesignSystem.accent)
            Toggle("Sound on scheduled events", isOn: $settings.schedulerSound)
                .tint(DesignSystem.accent)
        } header: {
            SectionHeader(title: "Alarms & Feedback")
        } footer: {
            SectionFooter(text: "The drift alarm fires when the device clock snaps away from iTimer's virtual time by more than the drift threshold — at most once a minute per episode.")
        }
    }

    // MARK: Dice & custom jumps

    private var diceSection: some View {
        Section {
            Stepper(value: $settings.diceMaxSeconds, in: 60...86_400 * 7, step: 1_800) {
                HStack {
                    Text("Dice Roll size")
                    Spacer()
                    Text(Self.diceSizeText(settings.diceMaxSeconds))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
            Toggle("Custom jumps in Jump To menu", isOn: $settings.customJumpsInMenu)
                .tint(DesignSystem.accent)
            LabeledRow(label: "Saved custom jumps", value: "\(settings.customJumps.count)")
        } header: {
            SectionHeader(title: "Dice & Custom Jumps")
        } footer: {
            SectionFooter(text: "Dice Roll jumps the clock by a random amount within the size chosen here. Manage saved jump targets from Clock ▸ Fun & Games ▸ Custom Jump Targets.")
        }
    }

    private static func diceSizeText(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: return "\(seconds) s"
        case ..<3_600: return "\(seconds / 60) min"
        case ..<86_400: return "\(seconds / 3_600) h"
        default: return "\(seconds / 86_400) d"
        }
    }

    // MARK: Time Rush

    private var timeRushSettingsSection: some View {
        Section {
            Toggle("Time Rush enabled", isOn: rushSettingsBinding)
                .tint(DesignSystem.accent)
            if settings.timeRushEnabled {
                Picker("Speed", selection: rushSpeedSettingsBinding) {
                    ForEach(TimeRushSpeed.allCases) { s in
                        Text(s.title).tag(s)
                    }
                }
                .tint(DesignSystem.accent)
                Text(settings.rushSpeed.detail)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            SectionHeader(title: "Time Rush")
        } footer: {
            SectionFooter(text: "Time Rush runs the virtual clock at a custom speed — 60× turns one real minute into a virtual hour, backwards runs it in reverse. The Home tab has the same controls with a live translation.")
        }
    }

    private var rushSettingsBinding: Binding<Bool> {
        Binding(get: { settings.timeRushEnabled },
                set: { on in
                    settings.timeRushEnabled = on
                    TimeManager.shared.setTimeRushEnabled(on)
                })
    }

    private var rushSpeedSettingsBinding: Binding<TimeRushSpeed> {
        Binding(get: { settings.rushSpeed },
                set: { s in
                    settings.rushSpeed = s
                    TimeManager.shared.noteRushSpeedChanged()
                })
    }

    // MARK: Automation (URL scheme)

    private var automationSection: some View {
        Section {
            LabeledRow(label: "Scheme", value: "itimer://")
            ScrollView(.horizontal, showsIndicators: false) {
                Text(Self.automationCheatsheet)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.primary.opacity(0.85))
                    .textSelection(.enabled)
                    .padding(DesignSystem.grid12)
            }
            .frame(maxHeight: 150)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            Button {
                UIPasteboard.general.string = Self.automationCheatsheet
            } label: {
                Label("Copy URL Examples", systemImage: "doc.on.doc")
            }
        } header: {
            SectionHeader(title: "Automation & Shortcuts")
        } footer: {
            SectionFooter(text: "Use these URLs from the Shortcuts app, scripts or other apps. Every action also logs to the sync log. itimer://speed runs Time Rush; itimer://schedule adds virtual-time events; itimer://pair starts self-pairing on iOS 27 (pushes route automatically by whichever credential exists).")
        }
    }

    private static let automationCheatsheet = """
    itimer://set?epoch=1767225600
    itimer://set?date=2026-12-25T10:00:00Z
    itimer://offset?seconds=3600
    itimer://random?max=86400
    itimer://jump?epoch=946684800
    itimer://jump?list=1
    itimer://speed?rate=2
    itimer://speed?preset=ludicrous
    itimer://speed?off=1
    itimer://schedule?add=Party&date=2026-12-31T23:50:00Z
    itimer://schedule?list=1
    itimer://schedule?clear=1
    itimer://alarm?style=haptic
    itimer://pair              (self-pair, iOS 27)
    itimer://pair?status=1     (records + active route)
    itimer://deep          (on)
    itimer://deep?off=1    (off)
    itimer://deep?step=1   (one roll now)
    itimer://deep?resume=1 (resume after manual set)
    itimer://freeze        (on)
    itimer://freeze?off=1  (off)
    itimer://sync
    itimer://reset
    """

    // MARK: Danger zone

    private var dangerZoneSection: some View {
        Section {
            Button(role: .destructive) {
                showingResetAllConfirm = true
            } label: {
                Label("Reset All Settings", systemImage: "arrow.counterclockwise")
                    .foregroundColor(.red)
            }
            Button(role: .destructive) {
                SharedStore.clearSyncLog()
            } label: {
                Label("Clear Sync Log", systemImage: "trash")
                    .foregroundColor(.red)
            }
        } header: {
            SectionHeader(title: "Danger Zone")
        } footer: {
            SectionFooter(text: "Reset All Settings keeps the pairing file and the current virtual time. Clear Sync Log wipes the recent activity list on Home.")
        }
    }

    // MARK: About

    private var aboutSection: some View {
        Section {
            LabeledRow(label: "Version", value: appVersion)
            LabeledRow(label: "Build", value: Self.hasTunnelCapability ? "iTimer (with extension)" : "iTimer (no extension)")
            LabeledRow(label: "App Group", value: SharedStore.isAppGroupAvailable ? "group.com.itimer.shared" : "Unavailable (standard defaults)")
        } header: {
            SectionHeader(title: "About")
        }
    }

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
    }

    // MARK: Import handling

    // MARK: Self-pairing (iOS 27)

    /// Launches the self-pairing flow and drives the PIN sheet: the sheet
    /// stays up while the run is in flight, shows the PIN once the phone
    /// reaches the PIN stage, and reports the outcome in the message line.
    private func startSelfPairing() {
        showingPairingPIN = true
        selfPairingMessage = nil
        Task { @MainActor in
            do {
                let result = try await SelfPairingController.shared.startPairing()
                importMessage = result
            } catch {
                importMessage = error.localizedDescription
            }
            showingPairingPIN = false
        }
    }

    private func handleImport(_ kind: ImportKind, _ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            switch kind {
            case .pairing: handlePairingImport(url)
            case .domains: handleDomainImport(url)
            }
        case .failure(let error):
            importMessage = error.localizedDescription
        }
    }

    private func handlePairingImport(_ url: URL) {
        do {
            importMessage = try pairing.importFile(at: url)
        } catch {
            importMessage = error.localizedDescription
            SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .failure,
                                            message: "Pairing import failed: \(error.localizedDescription)"))
        }
    }

    private func handleDomainImport(_ url: URL) {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let parsed = DomainListParser.parse(data: data)
            guard !parsed.domains.isEmpty else {
                importMessage = "No domains found in the file."
                return
            }
            settings.ntpDomains = parsed.domains
            importMessage = "Imported \(parsed.domains.count) NTP domains."
            SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .success,
                                            message: "Imported \(parsed.domains.count) NTP domains"))
        } catch {
            importMessage = "Could not read the file: \(error.localizedDescription)"
        }
    }

    private static func shortened(_ s: String) -> String {
        s.count <= 12 ? s : String(s.prefix(6)) + "…" + String(s.suffix(4))
    }
}

/// Sheet for pasting a pairing record's raw plist / JSON text.
struct PastePairingSheet: View {    @EnvironmentObject private var pairing: PairingStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    let onDone: (String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 220)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("Paste the full contents of a .mobiledevicepairing / .plist file (XML or binary-as-text won't work — use the file button for binary). JSON exports are accepted too.")
                }
            }
            .navigationTitle("Paste Pairing File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        do {
                            let message = try pairing.importPasted(text: text)
                            onDone(message)
                        } catch {
                            onDone(error.localizedDescription)
                        }
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Inline domain list editor (sheet).
struct DomainEditorSheet: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var newDomain = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(settings.ntpDomains, id: \.self) { domain in
                        Text(domain)
                            .font(.system(.body, design: .monospaced))
                    }
                    .onDelete { indexSet in
                        settings.ntpDomains.remove(atOffsets: indexSet)
                    }
                } header: {
                    Text("NTP domains to spoof")
                }

                Section {
                    HStack {
                        TextField("time.example.com", text: $newDomain)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($fieldFocused)
                        Button("Add") {
                            let d = newDomain.trimmingCharacters(in: .whitespaces).lowercased()
                            guard !d.isEmpty, !settings.ntpDomains.contains(d) else { return }
                            settings.ntpDomains.append(d)
                            newDomain = ""
                        }
                        .disabled(newDomain.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Button("Restore Defaults") {
                        settings.restoreDefaultDomains()
                    }
                } footer: {
                    Text("These domains are answered by the local NTP server / intercepted by the tunnel.")
                }
            }
            .navigationTitle("Domain List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// PIN surface for the iOS 27 self-pairing run: shows the host status and,
/// once the phone reaches the PIN stage, the 6-digit code to enter in
/// Settings ▸ Privacy & Security ▸ Developer Mode (scroll to the bottom).
///
/// Closing this sheet does NOT cancel the run — the run survives the app
/// being backgrounded (UIKit background task) so the advertisement stays up
/// while the user is inside system Settings; the PIN also arrives as a
/// notification. Pairing ends on its own (this sheet reports the outcome) or
/// when explicitly cancelled with the Cancel button.
struct SelfPairingPINSheet: View {
    @ObservedObject var controller: SelfPairingController
    /// Called once with the outcome message when the run ends on its own.
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reportedDone = false

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignSystem.grid16) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 40))
                    .foregroundColor(.purple)
                    .padding(.top, 24)

                Text("Pair This iPhone")
                    .font(.title2.bold())

                Text("Open Settings › Privacy & Security › Developer Mode on this iPhone, scroll to the bottom, tap the host named “iTimer”, then enter the PIN below. You can leave iTimer — the PIN also arrives as a notification and pairing keeps running.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignSystem.grid20)

                if let pin = controller.pin {
                    Text(pin)
                        .font(.system(size: 44, weight: .bold, design: .monospaced))
                        .kerning(6)
                        .padding(.horizontal, DesignSystem.grid24)
                        .padding(.vertical, DesignSystem.grid8)
                        .background(Color.purple.opacity(0.12))
                        .cornerRadius(12)
                } else {
                    ProgressView()
                        .padding(.vertical, 20)
                }

                Text(controller.statusText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Spacer()

                Button(role: .cancel) {
                    controller.cancel()
                    dismiss()
                } label: {
                    Text("Cancel Pairing")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .padding(.horizontal, DesignSystem.grid20)
                .padding(.bottom, 24)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        // Intentionally does NOT cancel — the run keeps
                        // advertising in the background; reopen this sheet
                        // from Settings to watch it again.
                        dismiss()
                    }
                }
            }
            .onDisappear {
                // The run continues after the sheet closes; nothing to do.
            }
            .onChange(of: controller.isRunning) { running in
                // The run finished on its own (success or failure): report
                // the outcome once and close.
                if !running && !reportedDone {
                    reportedDone = true
                    onDone(controller.statusText.isEmpty
                           ? "Pairing ended." : controller.statusText)
                    dismiss()
                }
            }
        }
    }
}
