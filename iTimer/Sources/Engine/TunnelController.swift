import UIKit
import SwiftUI

/// Opens LocalDevVPN / StosVPN via their URL schemes when the tunnel is down.
/// `LSApplicationQueriesSchemes` lists both schemes in Info.plist so
/// `canOpenURL` works from a third-party app.
@MainActor
enum TunnelController {
    enum VPNApp: String, CaseIterable, Identifiable {
        case localDevVPN = "LocalDevVPN"
        case stosVPN = "StosVPN"
        var id: String { rawValue }

        var schemeURL: URL? {
            switch self {
            case .localDevVPN: return URL(string: "localdevvpn://")
            case .stosVPN:     return URL(string: "stosvpn://")
            }
        }
    }

    /// Returns true when the scheme open succeeded.
    @discardableResult
    static func open(_ app: VPNApp) async -> Bool {
        guard let url = app.schemeURL else { return false }
        guard UIApplication.shared.canOpenURL(url) else { return false }
        return await withCheckedContinuation { cont in
            UIApplication.shared.open(url, options: [:]) { ok in
                cont.resume(returning: ok)
            }
        }
    }
}
