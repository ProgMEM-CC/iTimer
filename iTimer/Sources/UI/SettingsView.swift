import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Settings ▸ Imports, Routing & Engine Settings.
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
    @State private var snippetProxy: ProxyApp = .shadowrocket

    var body: some View {
        Form {
            importSection
            engineSection
            modeSpecificSections
            backgroundSection
            aboutSection
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settings.ntpPort) { _ in restartNTPIfNeeded() }
        .onChange(of: settings.ntpBind) { _ in restartNTPIfNeeded() }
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
    }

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

    /// Side effects of switching engine mode: start/stop the engines.
    private func applyEngineConsequences() {
        switch settings.engineMode {
        case .ntpServer:
            NTPServerEngine.shared.start(port: settings.ntpPort,
                                         bind: settings.ntpBind.host)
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

    // MARK: Imports

    /// Pairing records come as `.mobiledevicepairing`, `.plist`, `.xml` or
    /// extension-less exports, so the type list is permissive: a declared
    /// custom type for the native extension plus `.data` keeps every real
    /// pairing file selectable instead of greyed out in Files.
    private static let pairingTypes: [UTType] = {
        var types: [UTType] = [.xml, .propertyList, .data]
        if let mobile = UTType(filenameExtension: "mobiledevicepairing") ?? UTType("com.itimer.lockdown-pairing") {
            types.insert(mobile, at: 0)
        }
        return types
    }()

    /// Domain lists: `.txt` / `.list` / `.json` exports from any tool.
    private static let domainTypes: [UTType] = {
        var types: [UTType] = [.plainText, .json, .data]
        if let list = UTType(filenameExtension: "list") {
            types.insert(list, at: 0)
        }
        return types
    }()

    private var activeImportTypes: [UTType] {
        importKind == .domains ? Self.domainTypes : Self.pairingTypes
    }

    private var importSection: some View {
        Section {
            // Pairing file
            Button {
                importKind = .pairing
                showingImporter = true
            } label: {
                Label("Import Pairing File", systemImage: "square.and.arrow.down")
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
            }

            // Domain list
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
            SectionFooter(text: "Pairing files generated by idevice_pair, idevicepair or pymobiledevice3 are supported. Domain lists are one domain per line (.txt / .list) or a JSON array.")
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
                        StatusBadge(text: "Local Tunnel Active", kind: .positive)
                    } else {
                        StatusBadge(text: "Tunnel Not Detected", kind: .warning)
                    }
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

                // Time zone push.
                Toggle("Also set time zone", isOn: $settings.pushTimeZone)
                    .tint(DesignSystem.accent)
                if settings.pushTimeZone {
                    Picker("Time zone", selection: $settings.timeZoneID) {
                        ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                }
            } header: {
                SectionHeader(title: "Lockdown Pairing File Mode")
            } footer: {
                SectionFooter(text: "lockdownd over StosVPN / LocalDevVPN — works on any free Apple ID. Endpoint: \(settings.effectiveTunnelEndpoint.host):\(settings.effectiveTunnelEndpoint.port).")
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
                Button {
                    Task { await syncEngine.syncNow() }
                } label: {
                    HStack {
                        Text("Sync Clock Now")
                        if syncEngine.isSyncing { Spacer(); ProgressView() }
                    }
                }
                .disabled(syncEngine.isSyncing || pairing.record == nil)
            } header: {
                SectionHeader(title: "Auto-Sync on Drift")
            } footer: {
                SectionFooter(text: "iTimer watches Date() against its expected virtual clock. When iOS's timed daemon snaps the clock back — say after Wi-Fi or Airplane Mode changes — a lockdownd SetValue is pushed over the tunnel to restore the custom time. Threshold defaults to 1.5 seconds.")
            }
        }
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
                } label: {
                    Label("Copy Routing Snippet", systemImage: "doc.on.doc")
                }
            } header: {
                SectionHeader(title: "External Proxy Routing")
            } footer: {
                SectionFooter(text: "Map the imported domain list to \(settings.ntpBind.host):\(settings.ntpPort) in Shadowrocket, Surge, Stash or your LAN router so other devices and apps use iTimer's time.")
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
            SectionFooter(text: "Intercepts DNS for the domain list and UDP port 123 inside iTimer via a NEPacketTunnelProvider, sharing state through the App Group group.com.itimer.shared.")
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
