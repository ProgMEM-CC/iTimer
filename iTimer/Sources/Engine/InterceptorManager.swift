import Foundation
import NetworkExtension

/// Manages the NETunnelProviderManager configuration for VPN Interceptor mode
/// (needs the embedded PacketTunnel extension, present unless the install
/// channel stripped it). Loads or creates the saved manager, applies the
/// current settings and starts / stops the tunnel.
@MainActor
final class InterceptorManager: ObservableObject {
    static let shared = InterceptorManager()

    @Published private(set) var tunnelStatus: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    private init() {
        Task { await loadManager() }
        observeStatus()
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    // MARK: Manager lifecycle

    private func loadManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            if let existing = managers.first(where: { manager in
                (manager.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == Self.bundleID
            }) {
                manager = existing
            } else {
                let m = NETunnelProviderManager()
                m.localizedDescription = "iTimer Interceptor"
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = Self.bundleID
                proto.serverAddress = "iTimer"
                m.protocolConfiguration = proto
                m.isEnabled = true
                try await m.saveToPreferences()
                manager = m
            }
            refreshStatus()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func observeStatus() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main) { [weak self] notification in
            Task { @MainActor in
                self?.refreshStatus(from: notification)
            }
        }
    }

    private func refreshStatus(from notification: Notification? = nil) {
        if let session = notification?.object as? NETunnelProviderSession {
            tunnelStatus = session.status
        } else if let session = manager?.connection as? NETunnelProviderSession {
            tunnelStatus = session.status
        }
    }

    nonisolated private static var bundleID: String {
        "com.itimer.app.PacketTunnel"
    }

    // MARK: Start / stop

    func start() {
        guard let manager else {
            lastError = "Interceptor manager not loaded yet."
            return
        }
        manager.isEnabled = true
        do {
            try manager.connection.startVPNTunnel()
        } catch {
            lastError = error.localizedDescription
            SharedStore.appendSyncLog(.init(date: Date(), channel: .system, outcome: .failure,
                                            message: "Interceptor start failed: \(error.localizedDescription)"))
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    func update(state enabled: Bool) {
        if enabled { start() } else { stop() }
    }
}
