import CryptoKit
import Foundation
import Security

/// An SSH key pair formatted for OpenSSH / libssh2 authentication.
public struct GitSSHKeyPair: Equatable, Sendable {
    /// OpenSSH authorized-keys format public key (e.g. `"ssh-ed25519 AAAA... quill@ios"`).
    public let publicKey: String
    /// OpenSSH `openssh-key-v1` PEM-encoded private key (or imported PEM private key).
    public let privateKeyPEM: String
    /// Optional passphrase for an imported encrypted private key.
    public let passphrase: String?
    /// SHA-256 fingerprint of the raw SSH public key wire blob (`"SHA256:<base64-no-padding>"`).
    public let fingerprintSHA256: String

    public init(
        publicKey: String,
        privateKeyPEM: String,
        passphrase: String? = nil,
        fingerprintSHA256: String
    ) {
        self.publicKey = publicKey
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.fingerprintSHA256 = fingerprintSHA256
    }
}

/// Credentials supplied to `LibGit2SyncEngine` for HTTPS or SSH remote operations.
public struct GitCredentials: Equatable, Sendable {
    /// Optional HTTPS Personal Access Token.
    public var httpsToken: String?
    /// Optional SSH key pair for `git@host:owner/repo.git` or `ssh://` remotes.
    public var sshKeyPair: GitSSHKeyPair?
    /// Fallback SSH username when not embedded in the remote URL (defaults to `"git"`).
    public var sshUsername: String

    public init(
        httpsToken: String? = nil,
        sshKeyPair: GitSSHKeyPair? = nil,
        sshUsername: String = "git"
    ) {
        self.httpsToken = httpsToken
        self.sshKeyPair = sshKeyPair
        self.sshUsername = sshUsername
    }
}

/// Cross-platform (macOS + iOS) Ed25519 SSH key generator, OpenSSH PEM codec, and Keychain store.
public struct GitSSHKeyStore: Sendable {
    public static let defaultServiceName = "com.bonusobjective.corvanib.gitsync.ssh"
    public static let defaultAccountName = "ssh-keypair"

    public static let shared = GitSSHKeyStore()

    private static let opensshKeyMagic = Data("openssh-key-v1\0".utf8)
    private static let ed25519KeyType = "ssh-ed25519"
    private static let pemHeader = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let pemFooter = "-----END OPENSSH PRIVATE KEY-----"

    public let service: String
    public let account: String

    public init(
        service: String? = nil,
        account: String = GitSSHKeyStore.defaultAccountName,
        isDev: Bool = AppStorage.isDevBundle
    ) {
        if let service {
            self.service = service
        } else {
            self.service = isDev ? "\(Self.defaultServiceName).dev" : Self.defaultServiceName
        }
        self.account = account
    }

    // MARK: - Key Generation & Parsing

    /// Generates a new Ed25519 SSH key pair in standard RFC/OpenSSH wire and `openssh-key-v1` PEM format.
    public static func generateEd25519KeyPair(comment: String = "corvanib@ios") -> GitSSHKeyPair {
        let privateKey = Curve25519.Signing.PrivateKey()
        let seedBytes = privateKey.rawRepresentation
        let publicKeyBytes = privateKey.publicKey.rawRepresentation
        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Public key wire blob: string("ssh-ed25519") || string(32-byte pubkey)
        var publicKeyBlob = Data()
        appendSSHString(ed25519KeyType, to: &publicKeyBlob)
        appendSSHData(publicKeyBytes, to: &publicKeyBlob)

        let publicKeyBase64 = publicKeyBlob.base64EncodedString()
        let publicKeyString = trimmedComment.isEmpty
            ? "\(ed25519KeyType) \(publicKeyBase64)"
            : "\(ed25519KeyType) \(publicKeyBase64) \(trimmedComment)"

        let fingerprint = fingerprintSHA256(forPublicKeyBlob: publicKeyBlob)

        // 2. Private key section (unencrypted):
        //    uint32 checkint1 || uint32 checkint2 || string("ssh-ed25519") ||
        //    string(32-byte pub) || string(64-byte seed||pub) || string(comment) || pad(1,2,3,...)
        let checkint = UInt32.random(in: UInt32.min...UInt32.max)
        var privateSection = Data()
        appendUInt32(checkint, to: &privateSection)
        appendUInt32(checkint, to: &privateSection)
        appendSSHString(ed25519KeyType, to: &privateSection)
        appendSSHData(publicKeyBytes, to: &privateSection)

        var combinedPrivate = Data(capacity: 64)
        combinedPrivate.append(seedBytes)
        combinedPrivate.append(publicKeyBytes)
        appendSSHData(combinedPrivate, to: &privateSection)
        appendSSHString(trimmedComment, to: &privateSection)

        // Deterministic padding 1, 2, 3, ... to 8-byte block boundary (cipher "none" block size is 8).
        var padByte: UInt8 = 1
        while privateSection.count % 8 != 0 {
            privateSection.append(padByte)
            padByte &+= 1
        }

        // 3. Outer OpenSSH `openssh-key-v1` envelope:
        //    "openssh-key-v1\0" || string("none") || string("none") || string("") ||
        //    uint32(1) || string(publicKeyBlob) || string(privateSection)
        var payload = Data()
        payload.append(opensshKeyMagic)
        appendSSHString("none", to: &payload)
        appendSSHString("none", to: &payload)
        appendSSHData(Data(), to: &payload)
        appendUInt32(1, to: &payload)
        appendSSHData(publicKeyBlob, to: &payload)
        appendSSHData(privateSection, to: &payload)

        let wrappedBase64 = wrapLines(payload.base64EncodedString(), width: 70)
        let privateKeyPEM = "\(pemHeader)\n\(wrappedBase64)\n\(pemFooter)\n"

        return GitSSHKeyPair(
            publicKey: publicKeyString,
            privateKeyPEM: privateKeyPEM,
            passphrase: nil,
            fingerprintSHA256: fingerprint
        )
    }

    /// Parses an unencrypted OpenSSH `openssh-key-v1` Ed25519 private key PEM to extract its
    /// OpenSSH public key line and SHA-256 fingerprint.
    ///
    /// Gracefully returns `(nil, nil)` for encrypted keys, non-Ed25519 (e.g. RSA/ECDSA) keys,
    /// or unrecognized formats.
    public static func extractPublicKeyAndFingerprint(
        from privateKeyText: String
    ) -> (publicKey: String?, fingerprint: String?) {
        let normalized = privateKeyText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        guard let headerRange = normalized.range(of: pemHeader),
              let footerRange = normalized.range(of: pemFooter, range: headerRange.upperBound..<normalized.endIndex) else {
            return (nil, nil)
        }

        let base64Body = normalized[headerRange.upperBound..<footerRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard !base64Body.isEmpty, let payload = Data(base64Encoded: base64Body) else {
            return (nil, nil)
        }

        guard payload.starts(with: opensshKeyMagic) else {
            return (nil, nil)
        }

        var cursor = opensshKeyMagic.count
        guard let cipherName = readSSHString(from: payload, cursor: &cursor),
              let kdfName = readSSHString(from: payload, cursor: &cursor),
              readSSHData(from: payload, cursor: &cursor) != nil,
              let keyCount = readUInt32(from: payload, cursor: &cursor),
              keyCount >= 1 else {
            return (nil, nil)
        }

        // Only parse unencrypted keys here; encrypted keys return (nil, nil).
        guard cipherName == "none", kdfName == "none" else {
            return (nil, nil)
        }

        guard let publicKeyBlob = readSSHData(from: payload, cursor: &cursor),
              let privateSection = readSSHData(from: payload, cursor: &cursor) else {
            return (nil, nil)
        }

        // Verify the public key blob is a valid Ed25519 key (type "ssh-ed25519" + 32-byte pubkey).
        var pubCursor = 0
        guard let pubKeyType = readSSHString(from: publicKeyBlob, cursor: &pubCursor),
              pubKeyType == ed25519KeyType,
              let rawPub = readSSHData(from: publicKeyBlob, cursor: &pubCursor),
              rawPub.count == 32 else {
            return (nil, nil)
        }

        // Validate the unencrypted private section and recover any embedded comment.
        var privCursor = 0
        guard let check1 = readUInt32(from: privateSection, cursor: &privCursor),
              let check2 = readUInt32(from: privateSection, cursor: &privCursor),
              check1 == check2,
              let privKeyType = readSSHString(from: privateSection, cursor: &privCursor),
              privKeyType == ed25519KeyType,
              let privPub = readSSHData(from: privateSection, cursor: &privCursor),
              privPub == rawPub,
              let privCombined = readSSHData(from: privateSection, cursor: &privCursor),
              privCombined.count == 64,
              let comment = readSSHString(from: privateSection, cursor: &privCursor) else {
            return (nil, nil)
        }

        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let base64Blob = publicKeyBlob.base64EncodedString()
        let publicKeyString = trimmedComment.isEmpty
            ? "\(ed25519KeyType) \(base64Blob)"
            : "\(ed25519KeyType) \(base64Blob) \(trimmedComment)"
        let fingerprint = fingerprintSHA256(forPublicKeyBlob: publicKeyBlob)
        return (publicKeyString, fingerprint)
    }

    /// Computes an OpenSSH `"SHA256:<base64-no-padding>"` fingerprint from an OpenSSH public key line
    /// (e.g. `"ssh-ed25519 AAAA... comment"`), returning `nil` if the line cannot be parsed.
    public static func fingerprintSHA256(forPublicKey publicKey: String) -> String? {
        let parts = publicKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2,
              let blob = Data(base64Encoded: String(parts[1])),
              !blob.isEmpty else {
            return nil
        }
        return fingerprintSHA256(forPublicKeyBlob: blob)
    }

    /// Computes an OpenSSH `"SHA256:<base64-no-padding>"` fingerprint from a raw public key wire blob.
    public static func fingerprintSHA256(forPublicKeyBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        let encoded = Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "SHA256:\(encoded)"
    }

    // MARK: - Keychain Persistence

    /// Persists (or replaces) the SSH key pair in the Keychain.
    public func saveKeyPair(_ keyPair: GitSSHKeyPair) throws {
        let trimmedPrivate = keyPair.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrivate.isEmpty else {
            throw GitSyncError.authenticationFailed("SSH private key cannot be empty.")
        }

        let payload = StoredKeyPairPayload(
            publicKey: keyPair.publicKey,
            privateKeyPEM: keyPair.privateKeyPEM,
            passphrase: keyPair.passphrase,
            fingerprintSHA256: keyPair.fingerprintSHA256
        )
        let encodedData: Data
        do {
            encodedData = try JSONEncoder().encode(payload)
        } catch {
            throw GitSyncError.authenticationFailed("Could not encode SSH key pair: \(error.localizedDescription)")
        }

        deleteKeyPair()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: encodedData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw GitSyncError.authenticationFailed("Could not store SSH key in Keychain (status \(status)).")
        }
    }

    /// Imports an existing SSH private key (with optional public key and passphrase), validates it,
    /// extracts its public key and SHA-256 fingerprint when possible, and persists it in the Keychain.
    @discardableResult
    public func importPrivateKey(
        _ privateKeyPEM: String,
        publicKey: String? = nil,
        passphrase: String? = nil
    ) throws -> GitSSHKeyPair {
        let normalizedPrivate = normalizePrivateKeyPEM(privateKeyPEM)
        guard !normalizedPrivate.isEmpty,
              normalizedPrivate.contains("-----BEGIN "),
              normalizedPrivate.contains("-----END ") else {
            throw GitSyncError.authenticationFailed("Invalid SSH private key format. Expected a PEM-encoded key.")
        }

        let extracted = Self.extractPublicKeyAndFingerprint(from: normalizedPrivate)
        let trimmedSuppliedPublic = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPublicKey: String
        if let supplied = trimmedSuppliedPublic, !supplied.isEmpty {
            resolvedPublicKey = supplied
        } else {
            resolvedPublicKey = extracted.publicKey ?? ""
        }

        let resolvedFingerprint: String
        if let supplied = trimmedSuppliedPublic, !supplied.isEmpty,
           let fp = Self.fingerprintSHA256(forPublicKey: supplied) {
            resolvedFingerprint = fp
        } else if let fp = extracted.fingerprint {
            resolvedFingerprint = fp
        } else {
            resolvedFingerprint = ""
        }

        let normalizedPassphrase: String? = {
            guard let passphrase, !passphrase.isEmpty else { return nil }
            return passphrase
        }()

        let keyPair = GitSSHKeyPair(
            publicKey: resolvedPublicKey,
            privateKeyPEM: normalizedPrivate,
            passphrase: normalizedPassphrase,
            fingerprintSHA256: resolvedFingerprint
        )
        try saveKeyPair(keyPair)
        return keyPair
    }

    /// Loads the stored SSH key pair from the Keychain, or `nil` if none is saved.
    public func loadKeyPair() -> GitSSHKeyPair? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let payload = try? JSONDecoder().decode(StoredKeyPairPayload.self, from: data),
              !payload.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return GitSSHKeyPair(
            publicKey: payload.publicKey,
            privateKeyPEM: payload.privateKeyPEM,
            passphrase: payload.passphrase,
            fingerprintSHA256: payload.fingerprintSHA256
        )
    }

    /// Deletes any stored SSH key pair for this service and account from the Keychain.
    public func deleteKeyPair() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Returns `true` if an SSH key pair is stored in the Keychain for this service and account.
    public func hasKeyPair() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - Wire Encoding Helpers

    private struct StoredKeyPairPayload: Codable {
        let publicKey: String
        let privateKeyPEM: String
        let passphrase: String?
        let fingerprintSHA256: String
    }

    private func normalizePrivateKeyPEM(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }
        return normalized + "\n"
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private static func appendSSHData(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendSSHString(_ string: String, to data: inout Data) {
        appendSSHData(Data(string.utf8), to: &data)
    }

    private static func readUInt32(from data: Data, cursor: inout Int) -> UInt32? {
        guard cursor + 4 <= data.count else { return nil }
        let b0 = UInt32(data[cursor])
        let b1 = UInt32(data[cursor + 1])
        let b2 = UInt32(data[cursor + 2])
        let b3 = UInt32(data[cursor + 3])
        cursor += 4
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func readSSHData(from data: Data, cursor: inout Int) -> Data? {
        guard let length32 = readUInt32(from: data, cursor: &cursor) else { return nil }
        let length = Int(length32)
        guard length >= 0, cursor + length <= data.count else { return nil }
        let slice = data.subdata(in: cursor..<(cursor + length))
        cursor += length
        return slice
    }

    private static func readSSHString(from data: Data, cursor: inout Int) -> String? {
        guard let bytes = readSSHData(from: data, cursor: &cursor) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    private static func wrapLines(_ text: String, width: Int) -> String {
        guard width > 0, text.count > width else { return text }
        var lines: [Substring] = []
        lines.reserveCapacity((text.count + width - 1) / width)
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: width, limitedBy: text.endIndex) ?? text.endIndex
            lines.append(text[start..<end])
            start = end
        }
        return lines.joined(separator: "\n")
    }
}
