import Foundation
import Security

/// A validated lockdownd pairing record imported from a plist file.
struct PairingRecord: Codable, Equatable {
    var deviceName: String
    var udid: String
    var systemBUID: String
    var hostID: String
    var rootCertificatePEM: String
    var hostCertificatePEM: String
    var hostPrivateKeyPEM: String
    var deviceCertificatePEM: String
    var wifiMAC: String?
    var importedAt: Date
}

enum PairingImportError: LocalizedError {
    case unreadableFile
    case notAPlist
    case missingField(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile:   return "The selected file could not be read."
        case .notAPlist:        return "That file is not a pairing plist (expected XML or binary plist keys like HostID, SystemBUID, HostCertificate)."
        case .missingField(let f): return "Pairing file is missing the required key “\(f)”."
        }
    }
}

/// Validates, stores and deletes the lockdownd pairing file.
///
/// The six required fields (`HostID`, `SystemBUID`, `HostCertificate`,
/// `HostPrivateKey`, `RootCertificate`, `DeviceCertificate`) are extracted and
/// stored in the iOS Keychain — never in plain UserDefaults — because the
/// plist contains a private key. Falls back to an encrypted-at-rest store
/// only via Keychain; there is deliberately no UserDefaults path for secrets.
@MainActor
final class PairingStore: ObservableObject {
    static let shared = PairingStore()

    @Published private(set) var record: PairingRecord?
    @Published private(set) var lastError: String?

    // String constants are Sendable; `nonisolated` keeps them usable from
    // keychain helpers regardless of future default-actor isolation changes.
    private nonisolated static let keychainService = "com.itimer.pairing"
    private nonisolated static let keychainAccount = "lockdown-pairing"

    private init() {
        record = Self.loadFromKeychain()
    }

    // MARK: Import

    func importFile(at url: URL) throws {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }

        // .mobiledevicepairing files are XML plists; .plist may be binary.
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PairingImportError.unreadableFile
        }

        let decoded = try Self.decodePairingPlist(data: data)
        guard let hostID = decoded["HostID"] as? String, !hostID.isEmpty else {
            throw PairingImportError.missingField("HostID")
        }
        guard let buid = decoded["SystemBUID"] as? String, !buid.isEmpty else {
            throw PairingImportError.missingField("SystemBUID")
        }

        // Certificates may be Data (DER) or String (PEM); normalize to PEM text.
        func pemString(_ value: Any?, label: String) throws -> String {
            guard let v = value else { throw PairingImportError.missingField(label) }
            if let s = v as? String {
                return s.contains("BEGIN") ? s : Self.pemFromDER(base64Body: s, label: label)
            }
            if let d = v as? Data {
                return Self.pemFromDER(derData: d, label: label)
            }
            throw PairingImportError.missingField(label)
        }

        let hostCert   = try pemString(decoded["HostCertificate"], label: "HostCertificate")
        let hostKey    = try pemString(decoded["HostPrivateKey"], label: "HostPrivateKey")
        let rootCert   = try pemString(decoded["RootCertificate"], label: "RootCertificate")
        let deviceCert = try pemString(decoded["DeviceCertificate"], label: "DeviceCertificate")

        // Validate that the host identity actually parses into Sec objects.
        guard let _ = Self.identity(hostCertificatePEM: hostCert, hostPrivateKeyPEM: hostKey) else {
            throw PairingImportError.notAPlist
        }

        let deviceName = (decoded["DeviceName"] as? String) ?? "Paired Device"
        let udid = (decoded["UDID"] as? String)
            ?? (decoded["SerialNumber"] as? String)
            ?? "Unknown UDID"

        let rec = PairingRecord(
            deviceName: deviceName,
            udid: udid,
            systemBUID: buid,
            hostID: hostID,
            rootCertificatePEM: rootCert,
            hostCertificatePEM: hostCert,
            hostPrivateKeyPEM: hostKey,
            deviceCertificatePEM: deviceCert,
            wifiMAC: decoded["WiFiMACAddress"] as? String,
            importedAt: Date()
        )

        try Self.saveToKeychain(rec)
        record = rec
        lastError = nil
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                        message: "Pairing file imported for \(deviceName)"))
    }

    func deletePairing() {
        Self.deleteFromKeychain()
        record = nil
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .info,
                                        message: "Pairing file removed"))
    }

    // MARK: Plist decoding

    /// Accepts XML and binary plists, plus bare-bones sudu / pymobiledevice3
    /// JSON variants that embed the same keys.
    nonisolated static func decodePairingPlist(data: Data) throws -> [String: Any] {
        var format = PropertyListSerialization.PropertyListFormat.xml
        if let dict = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: &format) as? [String: Any] {
            return dict
        }
        // Binary plist
        format = .binary
        if let dict = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: &format) as? [String: Any] {
            return dict
        }
        // JSON fallback (some pymobiledevice3 exports)
        if let obj = try? JSONSerialization.jsonObject(with: data),
           let dict = obj as? [String: Any] {
            return dict
        }
        throw PairingImportError.notAPlist
    }

    // MARK: PEM helpers

    nonisolated static func pemFromDER(derData: Data, label: String) -> String {
        // 64-character PEM lines, exactly like openssl encodes pairing keys.
        let b64 = derData.base64EncodedString()
        var lines: [String] = []
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        return Self.wrapPEM(lines.joined(separator: "\n"), label: label)
    }

    nonisolated static func pemFromDER(base64Body: String, label: String) -> String {
        Self.wrapPEM(base64Body, label: label)
    }

    private nonisolated static func wrapPEM(_ b64: String, label: String) -> String {
        "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----"
    }

    /// Builds a `SecIdentity` from the host certificate + private key PEMs.
    /// The certificate and key are added to the keychain so a `SecIdentity`
    /// can be formed, then located by matching the certificate.
    /// Returns nil when either does not parse or no identity can be formed.
    nonisolated static func identity(hostCertificatePEM: String, hostPrivateKeyPEM: String) -> SecIdentity? {
        guard let cert = Self.certificate(fromPEM: hostCertificatePEM),
              let key  = Self.privateKey(fromPEM: hostPrivateKeyPEM) else { return nil }

        // Remove stale copies, then add both to the keychain.
        SecItemDelete([kSecClass as String: kSecClassCertificate,
                       kSecValueRef as String: cert] as [String: Any] as CFDictionary)
        SecItemDelete([kSecClass as String: kSecClassKey,
                       kSecValueRef as String: key] as [String: Any] as CFDictionary)

        let addCert: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                      kSecValueRef as String: cert]
        let addKey: [String: Any]  = [kSecClass as String: kSecClassKey,
                                      kSecValueRef as String: key]
        guard SecItemAdd(addCert as CFDictionary, nil) == errSecSuccess,
              SecItemAdd(addKey as CFDictionary, nil) == errSecSuccess else { return nil }

        // Find the identity whose certificate is the one we just added.
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let identities = item as? [SecIdentity] else { return nil }
        for identity in identities {
            var idCert: SecCertificate?
            if SecIdentityCopyCertificate(identity, &idCert) == errSecSuccess,
               let idCert, CFEqual(idCert, cert) {
                return identity
            }
        }
        return nil
    }

    nonisolated static func certificate(fromPEM pem: String) -> SecCertificate? {
        let der = Self.derFromPEM(pem)
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    nonisolated static func privateKey(fromPEM pem: String) -> SecKey? {
        let der = Self.derFromPEM(pem)
        guard !der.isEmpty else { return nil }
        // Modern Security.framework API: build the key directly from DER data.
        // Lockdown pairing keys are RSA; fall back to EC if the header says so.
        let isEC = pem.contains("EC PRIVATE KEY") || pem.contains("ECDSA")
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: isEC ? kSecAttrKeyTypeEC : kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData,
                                              attributes as CFDictionary,
                                              &error) else {
            return nil
        }
        return key
    }

    nonisolated static func derFromPEM(_ pem: String) -> Data {
        var b64 = ""
        for line in pem.split(separator: "\n") {
            if line.hasPrefix("-----") { continue }
            b64 += line
        }
        return Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Data()
    }

    // MARK: Keychain storage

    private nonisolated static func keychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
    }

    private static func saveToKeychain(_ rec: PairingRecord) throws {
        let data = try JSONEncoder().encode(rec)
        var query = keychainQuery()
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Keychain write failed (\(status))."])
        }
    }

    private static func loadFromKeychain() -> PairingRecord? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let rec = try? JSONDecoder().decode(PairingRecord.self, from: data) else { return nil }
        return rec
    }

    private static func deleteFromKeychain() {
        SecItemDelete(keychainQuery() as CFDictionary)
    }
}
