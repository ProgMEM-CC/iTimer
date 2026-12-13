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

/// A RemotePairing (iOS 27, RSD-tunnel) record — the identity the phone
/// minted for iTimer during self-pairing. Kept as the FFI's plist bytes so
/// `it_rp_file_read` can rehydrate the live handle on demand.
struct RPPairingRecord: Codable, Equatable {
    var deviceName: String
    var plistData: Data
    var pairedAt: Date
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
    /// The iOS 27 self-pairing (RSD) record, when the phone paired with itself.
    @Published private(set) var rpRecord: RPPairingRecord?
    @Published private(set) var lastError: String?

    // String constants are Sendable; `nonisolated` keeps them usable from
    // keychain helpers regardless of future default-actor isolation changes.
    private nonisolated static let keychainService = "com.itimer.pairing"
    private nonisolated static let keychainAccount = "lockdown-pairing"
    private nonisolated static let rpKeychainAccount = "remote-pairing"

    private init() {
        record = Self.loadFromKeychain()
        rpRecord = Self.loadRPFromKeychain()
    }

    // MARK: Import

    /// Imports and validates a pairing file. Returns a human-readable
    /// confirmation (with any warning appended) for the Settings alert.
    ///
    /// Structural failures (unreadable file, not a plist, missing required
    /// keys) throw. A host key whose encoding SecKey does not recognize does
    /// NOT block the import: the PEMs are stored verbatim and the identity is
    /// rebuilt at push time, where a real failure surfaces in the sync log
    /// with its exact reason — rejecting a valid record here made the picker
    /// look broken.
    func importFile(at url: URL) throws -> String {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }

        // .mobiledevicepairing files are XML plists; .plist may be binary.
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PairingImportError.unreadableFile
        }
        // SideInstaller / iOS 27 self-pairing exports carry the RPPairing
        // keys (public_key/private_key/identifier) instead of the classic
        // lockdown fields — accept those here too, transparently.
        if (try? Self.decodePairingPlist(data: data))?["HostID"] == nil,
           let dict = try? Self.decodePairingPlist(data: data),
           dict["public_key"] != nil || dict["private_key"] != nil || dict["identifier"] != nil {
            return try importRPData(data)
        }
        return try importData(data)
    }

    /// Paste fallback: import from raw plist / JSON text (the same formats the
    /// file picker accepts) for when the pairing file lives in a chat message,
    /// a notes app or an SSH clipboard instead of a real file.
    func importPasted(text: String) throws -> String {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw PairingImportError.unreadableFile
        }
        return try importData(data)
    }

    /// Shared validation + storage pipeline for both the file picker and the
    /// paste path. See `importFile` for the design notes.
    private func importData(_ data: Data) throws -> String {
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

        let deviceName = (decoded["DeviceName"] as? String) ?? "Paired Device"
        let udid = (decoded["UDID"] as? String)
            ?? (decoded["SerialNumber"] as? String)
            ?? "Unknown UDID"

        // Probe the host identity so encoding problems surface early — but
        // only as a warning. SecKeyCreateWithData rejects some legal wrappings
        // (PKCS#8 variants, tool-specific exports); the improved parser below
        // covers the common ones and push time reports any real residue.
        let message: String
        if Self.identity(hostCertificatePEM: hostCert, hostPrivateKeyPEM: hostKey) == nil {
            message = "Pairing file imported for \(deviceName) — but the host private key uses an unrecognized encoding; clock pushes may fail until the record is re-exported."
        } else {
            message = "Pairing file imported for \(deviceName)."
        }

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
                                        message: message))
        return message
    }

    func deletePairing() {
        Self.deleteFromKeychain()
        record = nil
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .info,
                                        message: "Pairing file removed"))
    }

    // MARK: iOS 27 self-pairing (RP) record

    /// The live FFI handle for the stored RP record, or nil when none is
    /// stored. The handle is rehydrated from the Keychain bytes on each call
    /// and must be freed with `it_rp_file_free` by the caller.
    var rpFileHandle: UnsafeMutablePointer<ITRpPairingFile>? {
        guard let rec = rpRecord else { return nil }
        var handle: UnsafeMutablePointer<ITRpPairingFile>?
        rec.plistData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            _ = it_rp_file_read(base.assumingMemoryBound(to: UInt8.self), raw.count, &handle)
        }
        return handle
    }

    /// Stores (or replaces) the self-pairing record from a fresh FFI handle
    /// and takes ownership of it. Replaces the classic record too: a device
    /// that self-paired should push over the RSD route, and keeping a stale
    /// lockdown record around invites the wrong route.
    func storeRPFile(handle: UnsafeMutablePointer<ITRpPairingFile>, deviceName: String) throws {
        defer { it_rp_file_free(handle) }
        var dataPtr: UnsafeMutablePointer<UInt8>?
        var dataLen = 0
        try Self.throwFFI(it_rp_file_write(handle, &dataPtr, &dataLen))
        guard let dataPtr else { throw SelfPairingController.SelfPairingError.ffi("serialize failed") }
        defer { it_data_free(dataPtr, dataLen) }

        let rec = RPPairingRecord(deviceName: deviceName,
                                  plistData: Data(bytes: dataPtr, count: dataLen),
                                  pairedAt: Date())
        try Self.saveRPToKeychain(rec)
        rpRecord = rec
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .success,
                                        message: "Self-pairing record stored for \(deviceName)"))
    }

    /// Imports an RP record from raw plist bytes (a .mobiledevicepairing
    /// file with `public_key` / `private_key` / `identifier` keys — what
    /// SideInstaller exports). Returns a human-readable confirmation.
    func importRPData(_ data: Data) throws -> String {
        var handle: UnsafeMutablePointer<ITRpPairingFile>?
        var ffErr: UnsafeMutablePointer<ITFFIError>?
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            ffErr = it_rp_file_read(base.assumingMemoryBound(to: UInt8.self), raw.count, &handle)
        }
        try Self.throwFFI(ffErr)
        guard let handle else { throw SelfPairingController.SelfPairingError.ffi("read returned no handle") }
        try storeRPFile(handle: handle, deviceName: "This iPhone")
        return "Remote-pairing record imported."
    }

    func deleteRPRecord() {
        Self.deleteRPFromKeychain()
        rpRecord = nil
        SharedStore.appendSyncLog(.init(date: Date(), channel: .lockdown, outcome: .info,
                                        message: "Self-pairing record removed"))
    }

    // MARK: FFI helpers

    private static func throwFFI(_ err: UnsafeMutablePointer<ITFFIError>?) throws {
        guard let err else { return }
        let code = err.pointee.code
        let msg = err.pointee.message.map { String(cString: $0) } ?? ""
        it_error_free(err)
        throw SelfPairingController.SelfPairingError.ffi(msg.isEmpty ? "FFI error code \(code)" : msg)
    }

    // MARK: Plist decoding

    /// Accepts XML and binary plists, plus bare-bones sudu / pymobiledevice3
    /// JSON variants that embed the same keys. Key lookup is case-sensitive
    /// per the plist spec, but the JSON fallback tolerates the camelCase
    /// spellings some exporters use (hostCertificate, systemBUID, …).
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
           var dict = obj as? [String: Any] {
            // Normalize camelCase / lower-case JSON spellings to the canonical
            // plist keys the rest of the importer expects.
            let canonical: [String: String] = [
                "hostid": "HostID", "systembuid": "SystemBUID",
                "hostcertificate": "HostCertificate", "hostprivatekey": "HostPrivateKey",
                "rootcertificate": "RootCertificate", "devicecertificate": "DeviceCertificate",
                "devicename": "DeviceName", "udid": "UDID", "serialnumber": "SerialNumber",
                "wifimacaddress": "WiFiMACAddress",
            ]
            for (raw, normalized) in canonical where dict[raw] != nil && dict[normalized] == nil {
                dict[normalized] = dict[raw]
            }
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
        let cert = Self.certificate(fromPEM: hostCertificatePEM)
        guard let cert else { return nil }
        guard let key = Self.privateKey(fromPEM: hostPrivateKeyPEM) else { return nil }
        return Self.identity(cert: cert, key: key)
    }

    /// Keychain-backed identity formation shared by both call paths.
    private nonisolated static func identity(cert: SecCertificate, key: SecKey) -> SecIdentity? {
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
        // Pairing host keys are RSA by default; some tooling exports EC. The
        // PEM label is a hint only (DER-wrapped records carry the plist key
        // name, not the real algorithm), so both types are tried — preferred
        // order first, then PKCS#8-stripped retries.
        let looksEC = pem.contains("EC PRIVATE KEY") || pem.contains("ECDSA")
        let types: [CFString] = looksEC
            ? [kSecAttrKeyTypeEC, kSecAttrKeyTypeRSA]
            : [kSecAttrKeyTypeRSA, kSecAttrKeyTypeEC]
        for type in types {
            if let key = Self.secKey(fromDER: der, type: type) { return key }
        }
        // Newer exports wrap the key in PKCS#8 PrivateKeyInfo; SecKey wants
        // the bare PKCS#1/SEC1 bytes inside. Strip and retry both orders.
        if let inner = Self.stripPKCS8Header(der) {
            for type in types {
                if let key = Self.secKey(fromDER: inner, type: type) { return key }
            }
        }
        return nil
    }

    private nonisolated static func secKey(fromDER der: Data, type: CFString) -> SecKey? {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: type,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error)
    }

    /// Minimal DER walk over a PKCS#8 PrivateKeyInfo:
    /// `SEQUENCE { INTEGER 0, AlgorithmIdentifier, OCTET STRING innerKey }`.
    /// Returns the inner key bytes, or nil when the input is not PKCS#8.
    private nonisolated static func stripPKCS8Header(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        guard bytes.count > 30, bytes[0] == 0x30 else { return nil }
        // Only strip when the AlgorithmIdentifier advertises RSA
        // (OID 1.2.840.113549.1.1.1) or EC — otherwise this is not a wrap we
        // understand and nil keeps the caller on its original path.
        let rsaOID = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        let ecOID  = Data([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
        guard der.range(of: rsaOID) != nil || der.range(of: ecOID) != nil else { return nil }
        var idx = bytes[1] & 0x80 != 0 ? 2 + Int(bytes[1] & 0x7F) : 2
        guard idx < bytes.count, bytes[idx] == 0x02 else { return nil }   // version INTEGER
        idx += 2 + Int(bytes[idx + 1])
        guard idx < bytes.count, bytes[idx] == 0x30 else { return nil }   // AlgorithmIdentifier
        idx += 2 + Int(bytes[idx + 1])
        guard idx < bytes.count, bytes[idx] == 0x04 else { return nil }   // OCTET STRING
        let len = Int(bytes[idx + 1])
        idx += 2
        guard len > 0, idx + len <= bytes.count else { return nil }
        return der.subdata(in: idx..<(idx + len))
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

    // The RP record lives in the Keychain for the same reason as the classic
    // one: it contains a private key (Ed25519).

    private nonisolated static func rpKeychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: rpKeychainAccount,
        ]
    }

    private static func saveRPToKeychain(_ rec: RPPairingRecord) throws {
        let data = try JSONEncoder().encode(rec)
        var query = rpKeychainQuery()
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Keychain write failed (\(status))."])
        }
    }

    private static func loadRPFromKeychain() -> RPPairingRecord? {
        var query = rpKeychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let rec = try? JSONDecoder().decode(RPPairingRecord.self, from: data) else { return nil }
        return rec
    }

    private static func deleteRPFromKeychain() {
        SecItemDelete(rpKeychainQuery() as CFDictionary)
    }
}
