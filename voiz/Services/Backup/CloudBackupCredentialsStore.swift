import Foundation
import LocalAuthentication
import Security

nonisolated struct CloudBackupCredentialsRecord: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var dropboxAccessToken: String = ""
    var dropboxRefreshToken: String = ""
    var dropboxExpiresAt: Date?
    var googleDriveClientSecret: String = ""
    var googleDriveAccessToken: String = ""
    var googleDriveRefreshToken: String = ""
    var googleDriveExpiresAt: Date?
    var awsS3AccessKeyID: String = ""
    var awsS3SecretAccessKey: String = ""
    var awsS3SessionToken: String = ""
    var cloudflareR2AccessKeyID: String = ""
    var cloudflareR2SecretAccessKey: String = ""

    mutating func clearProvider(_ provider: CloudBackupProviderKind) {
        switch provider {
        case .dropbox:
            dropboxAccessToken = ""
            dropboxRefreshToken = ""
            dropboxExpiresAt = nil
        case .googleDrive:
            googleDriveAccessToken = ""
            googleDriveRefreshToken = ""
            googleDriveExpiresAt = nil
        case .awsS3:
            awsS3AccessKeyID = ""
            awsS3SecretAccessKey = ""
            awsS3SessionToken = ""
        case .cloudflareR2:
            cloudflareR2AccessKeyID = ""
            cloudflareR2SecretAccessKey = ""
        }
    }

    func hasCredentials(for provider: CloudBackupProviderKind) -> Bool {
        switch provider {
        case .dropbox:
            return !dropboxAccessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !dropboxRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .googleDrive:
            return !googleDriveAccessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !googleDriveRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .awsS3:
            return !awsS3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !awsS3SecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .cloudflareR2:
            return !cloudflareR2AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !cloudflareR2SecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

nonisolated protocol CloudBackupCredentialsPersisting: Sendable {
    func read() throws -> CloudBackupCredentialsRecord?
    func write(_ record: CloudBackupCredentialsRecord) throws
    func clear() throws
}

nonisolated final class InMemoryCloudBackupCredentialsStore: CloudBackupCredentialsPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: CloudBackupCredentialsRecord?

    init(initial: CloudBackupCredentialsRecord? = nil) {
        self.stored = initial
    }

    func read() throws -> CloudBackupCredentialsRecord? {
        lock.withLock { stored }
    }

    func write(_ record: CloudBackupCredentialsRecord) throws {
        lock.withLock { stored = record }
    }

    func clear() throws {
        lock.withLock { stored = nil }
    }
}

/// Seals cloud backup tokens and S3/R2 secrets to this Mac's Secure Enclave in Login Keychain,
/// mirroring `SettingsCredentialsStore` so sandboxed Voiz Dev and official builds isolate cleanly.
nonisolated struct CloudBackupCredentialsStore: CloudBackupCredentialsPersisting {
    let service: String

    init(environment: AppEnvironment = .current) {
        self.service = environment.keychainService(suffix: "cloud-backup-credentials")
    }

    init(service: String) {
        self.service = service
    }

    private var baseQuery: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "cloud-backup-se-v1",
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context
        ]
    }

    func read() throws -> CloudBackupCredentialsRecord? {
        do {
            guard let envelope = try readEnvelope() else { return nil }
            return try open(envelope)
        } catch {
            throw CloudBackupError.credentialsUnavailable
        }
    }

    func write(_ record: CloudBackupCredentialsRecord) throws {
        do {
            let existing = try readEnvelope()
            if let existing { _ = try open(existing) }
            let encoded = try JSONEncoder().encode(record)
            let envelope = try SettingsCredentialSealer.seal(
                encoded,
                namespace: service,
                existingKeyBlob: existing?.enclaveKeyBlob
            )
            let data = try JSONEncoder().encode(envelope)
            let update = [kSecValueData as String: data]
            var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var query = baseQuery
                query[kSecValueData as String] = data
                status = SecItemAdd(query as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw CloudBackupError.credentialsUnavailable }
        } catch {
            throw CloudBackupError.credentialsUnavailable
        }
    }

    func clear() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CloudBackupError.credentialsUnavailable
        }
    }

    private func readEnvelope() throws -> SettingsCredentialEnvelope? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, data.count <= 131_072 else {
            throw CloudBackupError.credentialsUnavailable
        }
        return try JSONDecoder().decode(SettingsCredentialEnvelope.self, from: data)
    }

    private func open(_ envelope: SettingsCredentialEnvelope) throws -> CloudBackupCredentialsRecord {
        let data = try SettingsCredentialSealer.open(envelope, namespace: service)
        let record = try JSONDecoder().decode(CloudBackupCredentialsRecord.self, from: data)
        guard record.schemaVersion == 1 else { throw CloudBackupError.credentialsUnavailable }
        return record
    }
}
