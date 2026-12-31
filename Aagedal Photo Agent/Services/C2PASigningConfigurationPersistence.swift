import CryptoKit
import Foundation
import Security

/// The complete signing material extracted from an import source before anything is persisted.
nonisolated struct C2PAImportedIdentity: Sendable {
    let certificatePEM: String
    let privateKeyPEM: String
    let subject: String
    let expiry: String
}

nonisolated protocol C2PAIdentityImporting: Sendable {
    func importIdentity(from url: URL, password: String) throws -> C2PAImportedIdentity
}

nonisolated struct SecurityPKCS12IdentityImporter: C2PAIdentityImporting {
    static var unusableCertificateMessage: String {
        String(localized: "Couldn't import the certificate. Make sure it's a .p12 or .pem file with its private key.")
    }

    func importIdentity(from url: URL, password: String) throws -> C2PAImportedIdentity {
        let data = try Data(contentsOf: url)
        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: password,
            kSecImportToMemoryOnly as String: true,
        ]
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first else {
            let passwordRejected = status == errSecAuthFailed || status == errSecPkcs12VerifyFailure
                || status == errSecPassphraseRequired
            throw C2PASigningError.processFailed(passwordRejected
                ? String(localized: "Couldn't import the certificate. Check the password and try again.")
                : Self.unusableCertificateMessage)
        }
        guard let identityValue = first[kSecImportItemIdentity as String],
              CFGetTypeID(identityValue as CFTypeRef) == SecIdentityGetTypeID() else {
            throw C2PASigningError.processFailed(Self.unusableCertificateMessage)
        }
        // Security exposes this CF object through an untyped dictionary. Swift does
        // not support a conditional SecIdentity downcast; the exact CF type check
        // above is the required validation before this bridge.
        let identity = identityValue as! SecIdentity

        var certRef: SecCertificate?
        let certificateStatus = SecIdentityCopyCertificate(identity, &certRef)
        guard certificateStatus == errSecSuccess, let cert = certRef else {
            throw C2PASigningError.processFailed(Self.unusableCertificateMessage)
        }
        var keyRef: SecKey?
        let keyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)
        guard keyStatus == errSecSuccess, let key = keyRef else {
            throw C2PASigningError.processFailed(Self.unusableCertificateMessage)
        }
        guard let privateKeyPEM = Self.privateKeyPEM(for: key) else {
            throw C2PASigningError.processFailed(Self.unusableCertificateMessage)
        }

        var certChain: [SecCertificate] = [cert]
        var seenCertDER: Set<Data> = [SecCertificateCopyData(cert) as Data]
        if let rawChain = first[kSecImportItemCertChain as String] as? [Any] {
            for candidate in rawChain {
                guard CFGetTypeID(candidate as CFTypeRef) == SecCertificateGetTypeID() else { continue }
                let chainCert = candidate as! SecCertificate
                let der = SecCertificateCopyData(chainCert) as Data
                if seenCertDER.insert(der).inserted {
                    certChain.append(chainCert)
                }
            }
        }
        let certificatePEM = certChain
            .map { pem(data: SecCertificateCopyData($0) as Data, type: "CERTIFICATE") }
            .joined()
        let subject = SecCertificateCopySubjectSummary(cert) as String? ?? "Unknown"
        let expiry = C2PASigningConfigurationService.certificateExpiry(from: cert)
        return C2PAImportedIdentity(certificatePEM: certificatePEM, privateKeyPEM: privateKeyPEM, subject: subject, expiry: expiry)
    }

    private static func privateKeyPEM(for key: SecKey) -> String? {
        if let keyData = SecKeyCopyExternalRepresentation(key, nil) as Data?,
           let attributes = SecKeyCopyAttributes(key) as? [String: Any],
           let keyType = attributes[kSecAttrKeyType as String] as? String {
            if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) {
                if let p256 = try? P256.Signing.PrivateKey(x963Representation: keyData) {
                    return ensureTrailingNewline(p256.pemRepresentation)
                }
                if let p384 = try? P384.Signing.PrivateKey(x963Representation: keyData) {
                    return ensureTrailingNewline(p384.pemRepresentation)
                }
                if let p521 = try? P521.Signing.PrivateKey(x963Representation: keyData) {
                    return ensureTrailingNewline(p521.pemRepresentation)
                }
            } else if keyType == (kSecAttrKeyTypeRSA as String) {
                return pem(data: keyData, type: "RSA PRIVATE KEY")
            }
        }

        var exportedData: CFData?
        let status = SecItemExport(key, .formatPEMSequence, [], nil, &exportedData)
        guard status == errSecSuccess,
              let data = exportedData as Data?,
              let pemString = String(data: data, encoding: .utf8),
              pemString.contains("PRIVATE KEY") else {
            return nil
        }
        return ensureTrailingNewline(pemString)
    }

    private static func ensureTrailingNewline(_ string: String) -> String {
        string.hasSuffix("\n") ? string : string + "\n"
    }

    private func pem(data: Data, type: String) -> String {
        Self.pem(data: data, type: type)
    }

    private static func pem(data: Data, type: String) -> String {
        "-----BEGIN \(type)-----\n" + data.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]) + "\n-----END \(type)-----\n"
    }
}

/// Persistence boundary for a signing pair. Keeping this injectable lets failures be tested
/// without touching the user's Keychain or Application Support directory.
nonisolated protocol C2PASigningConfigurationPersisting: Sendable {
    var certificateURL: URL { get }
    func stageCertificate(_ pem: String) throws -> URL
    func replaceCertificate(with stagedURL: URL) throws
    func discardStagedCertificate(at stagedURL: URL)
    func restoreCertificate(_ data: Data?) throws
    func currentCertificateData() throws -> Data?
    func loadPrivateKey() -> String?
    func replacePrivateKey(with value: String?) throws
}

nonisolated struct AppC2PASigningConfigurationPersistence: C2PASigningConfigurationPersisting {
    let certificateURL: URL

    init(certificateURL: URL = AppPaths.certificatesDirectory.appendingPathComponent("signing_cert.pem")) {
        self.certificateURL = certificateURL
    }

    func stageCertificate(_ pem: String) throws -> URL {
        let directory = certificateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let stagedURL = directory.appendingPathComponent(".signing_cert.\(UUID().uuidString).pem")
        try pem.write(to: stagedURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagedURL.path)
        return stagedURL
    }

    func replaceCertificate(with stagedURL: URL) throws {
        let data = try Data(contentsOf: stagedURL)
        try data.write(to: certificateURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: certificateURL.path)
        try? FileManager.default.removeItem(at: stagedURL)
    }

    func discardStagedCertificate(at stagedURL: URL) {
        try? FileManager.default.removeItem(at: stagedURL)
    }

    func restoreCertificate(_ data: Data?) throws {
        if let data {
            try data.write(to: certificateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: certificateURL.path)
        } else if FileManager.default.fileExists(atPath: certificateURL.path) {
            try FileManager.default.removeItem(at: certificateURL)
        }
    }

    func currentCertificateData() throws -> Data? {
        guard FileManager.default.fileExists(atPath: certificateURL.path) else { return nil }
        return try Data(contentsOf: certificateURL)
    }

    func loadPrivateKey() -> String? { KeychainService.load(forKey: "c2pa_private_key") }

    func replacePrivateKey(with value: String?) throws {
        if let value {
            try KeychainService.save(password: value, forKey: "c2pa_private_key")
        } else {
            try KeychainService.deleteThrowing(forKey: "c2pa_private_key")
        }
    }
}

nonisolated struct C2PACertificateFileIO: Sendable {
    let readData: @Sendable (URL) throws -> Data
    let fileExists: @Sendable (URL) -> Bool

    static let system = C2PACertificateFileIO(
        readData: { try Data(contentsOf: $0) },
        fileExists: { FileManager.default.fileExists(atPath: $0.path) }
    )
}

nonisolated struct C2PACertificateImportCommit: Equatable, Sendable {
    let requestID: UUID
    let certificateURL: URL?
    let subject: String
    let expiry: String
    let configurationChanged: Bool
    let cancellationObservedAfterCommit: Bool
}

nonisolated enum C2PACertificateImportResult: Equatable, Sendable {
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, sourceURL: URL, byteCount: Int?)
    case committed(C2PACertificateImportCommit)
}

nonisolated struct C2PACertificateRemovalCommit: Equatable, Sendable {
    let requestID: UUID
    let certificateURL: URL
    let certificateExisted: Bool
    let privateKeyExisted: Bool
    let cancellationObservedAfterCommit: Bool
}

nonisolated enum C2PACertificateRemovalResult: Equatable, Sendable {
    case cancelledBeforeCommit(requestID: UUID)
    case committed(C2PACertificateRemovalCommit)
}

nonisolated struct C2PACertificateStatusSnapshot: Equatable, Sendable {
    let requestID: UUID
    let configuredPath: String
    let certificateExists: Bool
}

nonisolated enum C2PACertificateStatusResult: Equatable, Sendable {
    case cancelled(requestID: UUID)
    case loaded(C2PACertificateStatusSnapshot)
}

/// Owns Settings certificate reads, parsing, Keychain access, and durable replacement/removal.
/// Foundation and Security calls are synchronous and non-preemptible once entered, so callers get
/// explicit cancellation evidence at the safe boundaries around them. Actor isolation also keeps
/// overlapping certificate mutations serialized.
actor C2PASigningConfigurationService {
    private let persistence: any C2PASigningConfigurationPersisting
    private let pkcs12Importer: any C2PAIdentityImporting
    private let fileIO: C2PACertificateFileIO

    init(
        persistence: any C2PASigningConfigurationPersisting = AppC2PASigningConfigurationPersistence(),
        pkcs12Importer: any C2PAIdentityImporting = SecurityPKCS12IdentityImporter(),
        fileIO: C2PACertificateFileIO = .system
    ) {
        self.persistence = persistence
        self.pkcs12Importer = pkcs12Importer
        self.fileIO = fileIO
    }

    func status(configuredPath: String, requestID: UUID) -> C2PACertificateStatusResult {
        guard !Task.isCancelled else { return .cancelled(requestID: requestID) }
        let exists = !configuredPath.isEmpty
            && fileIO.fileExists(URL(fileURLWithPath: configuredPath))
        guard !Task.isCancelled else { return .cancelled(requestID: requestID) }
        return .loaded(C2PACertificateStatusSnapshot(
            requestID: requestID,
            configuredPath: configuredPath,
            certificateExists: exists
        ))
    }

    func importCertificate(
        from sourceURL: URL,
        password: String,
        requestID: UUID
    ) throws -> C2PACertificateImportResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }

        let ext = sourceURL.pathExtension.lowercased()
        if ext == "p12" || ext == "pfx" {
            let identity = try pkcs12Importer.importIdentity(from: sourceURL, password: password)
            guard !Task.isCancelled else {
                return .cancelledAfterRead(
                    requestID: requestID,
                    sourceURL: sourceURL,
                    byteCount: nil
                )
            }
            return try commitCertificate(
                pem: identity.certificatePEM,
                privateKey: identity.privateKeyPEM,
                subject: identity.subject,
                expiry: identity.expiry,
                sourceURL: sourceURL,
                sourceByteCount: nil,
                requestID: requestID
            )
        }

        let data = try fileIO.readData(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        let privateKey = Self.privateKeyPEM(in: content)
        let certificatePEM = Self.allPEMBlocks(in: content, header: "CERTIFICATE")
        guard let certificatePEM, !certificatePEM.contains("PRIVATE KEY") else {
            if let privateKey {
                try persistence.replacePrivateKey(with: privateKey)
                return .committed(C2PACertificateImportCommit(
                    requestID: requestID,
                    certificateURL: nil,
                    subject: "",
                    expiry: "",
                    configurationChanged: true,
                    cancellationObservedAfterCommit: Task.isCancelled
                ))
            }
            return .committed(C2PACertificateImportCommit(
                requestID: requestID,
                certificateURL: nil,
                subject: "",
                expiry: "",
                configurationChanged: false,
                cancellationObservedAfterCommit: Task.isCancelled
            ))
        }

        let info = Self.certificateInfo(from: certificatePEM)
        return try commitCertificate(
            pem: certificatePEM,
            privateKey: privateKey,
            subject: info.subject,
            expiry: info.expiry,
            sourceURL: sourceURL,
            sourceByteCount: data.count,
            requestID: requestID
        )
    }

    func removeCertificate(requestID: UUID) throws -> C2PACertificateRemovalResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID)
        }

        let previousCertificate = try persistence.currentCertificateData()
        let previousKey = persistence.loadPrivateKey()
        do {
            try persistence.replacePrivateKey(with: nil)
            do {
                try persistence.restoreCertificate(nil)
            } catch {
                try? persistence.replacePrivateKey(with: previousKey)
                throw error
            }
        } catch {
            try? persistence.restoreCertificate(previousCertificate)
            throw error
        }

        return .committed(C2PACertificateRemovalCommit(
            requestID: requestID,
            certificateURL: persistence.certificateURL,
            certificateExisted: previousCertificate != nil,
            privateKeyExisted: previousKey != nil,
            cancellationObservedAfterCommit: Task.isCancelled
        ))
    }

    private func commitCertificate(
        pem: String,
        privateKey: String?,
        subject: String,
        expiry: String,
        sourceURL: URL,
        sourceByteCount: Int?,
        requestID: UUID
    ) throws -> C2PACertificateImportResult {
        let previousCertificate = try persistence.currentCertificateData()
        let previousKey = persistence.loadPrivateKey()
        let stagedCertificate = try persistence.stageCertificate(pem)

        guard !Task.isCancelled else {
            persistence.discardStagedCertificate(at: stagedCertificate)
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: sourceByteCount
            )
        }

        do {
            if let privateKey {
                try persistence.replacePrivateKey(with: privateKey)
            }
            do {
                try persistence.replaceCertificate(with: stagedCertificate)
            } catch {
                if privateKey != nil {
                    try? persistence.replacePrivateKey(with: previousKey)
                }
                try? persistence.restoreCertificate(previousCertificate)
                throw error
            }
        } catch {
            persistence.discardStagedCertificate(at: stagedCertificate)
            throw error
        }

        return .committed(C2PACertificateImportCommit(
            requestID: requestID,
            certificateURL: persistence.certificateURL,
            subject: subject,
            expiry: expiry,
            configurationChanged: true,
            cancellationObservedAfterCommit: Task.isCancelled
        ))
    }

    private static func privateKeyPEM(in content: String) -> String? {
        pemBlock(in: content, header: "PRIVATE KEY")
            ?? pemBlock(in: content, header: "RSA PRIVATE KEY")
            ?? pemBlock(in: content, header: "EC PRIVATE KEY")
    }

    nonisolated static func pemBlock(in content: String, header: String) -> String? {
        let beginMarker = "-----BEGIN \(header)-----"
        let endMarker = "-----END \(header)-----"
        // The END marker must follow BEGIN, and may be the file's last bytes (no trailing
        // newline): a closed range to `endRange.upperBound` would then run past `endIndex`.
        guard let beginRange = content.range(of: beginMarker),
              let endRange = content.range(of: endMarker,
                                           range: beginRange.upperBound..<content.endIndex) else {
            return nil
        }
        return String(content[beginRange.lowerBound..<endRange.upperBound]) + "\n"
    }

    nonisolated static func allPEMBlocks(in content: String, header: String) -> String? {
        let beginMarker = "-----BEGIN \(header)-----"
        let endMarker = "-----END \(header)-----"
        var blocks: [String] = []
        var searchStart = content.startIndex
        while searchStart < content.endIndex,
              let beginRange = content.range(of: beginMarker, range: searchStart..<content.endIndex),
              let endRange = content.range(of: endMarker, range: beginRange.upperBound..<content.endIndex) {
            blocks.append(String(content[beginRange.lowerBound..<endRange.upperBound]))
            searchStart = endRange.upperBound
        }
        guard !blocks.isEmpty else { return nil }
        return blocks.joined(separator: "\n") + "\n"
    }

    nonisolated static func certificateExpiry(from certificate: SecCertificate) -> String {
        let keys = [kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: Any],
              let validity = values[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
              let rawValue = validity[kSecPropertyKeyValue as String] else {
            return ""
        }
        let date: Date?
        if let directDate = rawValue as? Date {
            date = directDate
        } else if let number = rawValue as? NSNumber {
            date = Date(timeIntervalSinceReferenceDate: number.doubleValue)
        } else {
            date = nil
        }
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    private static func certificateInfo(from pem: String) -> (subject: String, expiry: String) {
        let leafPEM = Self.pemBlock(in: pem, header: "CERTIFICATE") ?? pem
        let base64 = leafPEM.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") && !$0.isEmpty }
            .joined()
        guard let derData = Data(base64Encoded: base64),
              let certificate = SecCertificateCreateWithData(nil, derData as CFData) else {
            return ("", "")
        }

        let subject = SecCertificateCopySubjectSummary(certificate) as String? ?? "Unknown"
        return (subject, certificateExpiry(from: certificate))
    }
}
