import Foundation

nonisolated enum CloudBackupProviderKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case dropbox
    case googleDrive
    case awsS3
    case cloudflareR2

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dropbox: return "Dropbox"
        case .googleDrive: return "Google Drive"
        case .awsS3: return "Amazon S3"
        case .cloudflareR2: return "Cloudflare R2"
        }
    }

    var shortName: String {
        switch self {
        case .dropbox: return "Dropbox"
        case .googleDrive: return "Google Drive"
        case .awsS3: return "AWS S3"
        case .cloudflareR2: return "Cloudflare R2"
        }
    }

    var iconName: String {
        switch self {
        case .dropbox: return "shippingbox"
        case .googleDrive: return "externaldrive.badge.icloud"
        case .awsS3: return "server.rack"
        case .cloudflareR2: return "cloud"
        }
    }
}

nonisolated enum CloudBackupContentMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case audioAndText
    case textOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .audioAndText: return String(localized: "Áudio + Texto")
        case .textOnly: return String(localized: "Apenas textos")
        }
    }

    var summaryDescription: String {
        switch self {
        case .audioAndText:
            return String(localized: "Inclui gravações de reuniões e ditados (.caf), transcrições, resumos, chats, histórico, pastas e conflitos.")
        case .textOnly:
            return String(localized: "Salva transcrições, resumos, chats, histórico, pastas e conflitos sem enviar arquivos de áudio.")
        }
    }
}

nonisolated enum CloudBackupScheduleMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case manual
    case interval
    case daily
    case weekly
    case cron

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .manual: return String(localized: "Manual")
        case .interval: return String(localized: "Intervalo")
        case .daily: return String(localized: "Diário")
        case .weekly: return String(localized: "Semanal")
        case .cron: return String(localized: "Cron")
        }
    }
}

nonisolated struct CloudBackupSchedule: Codable, Equatable, Sendable {
    var mode: CloudBackupScheduleMode = .manual
    var intervalMinutes: Int = 60
    var dailyHour: Int = 22
    var dailyMinute: Int = 0
    /// Calendar weekday numbers (`1 = Sunday ... 7 = Saturday`).
    var weeklyDays: [Int] = [2, 3, 4, 5, 6]
    var cronExpression: String = "0 22 * * *"
    var syncOnLocalChanges: Bool = false
    var changeDebounceSeconds: Int = 300
    var catchUpMissedRuns: Bool = true
    var retentionLimit: Int? = 30

    var clampedIntervalMinutes: Int { min(10_080, max(5, intervalMinutes)) }
    var clampedDailyHour: Int { min(23, max(0, dailyHour)) }
    var clampedDailyMinute: Int { min(59, max(0, dailyMinute)) }
    var clampedChangeDebounceSeconds: Int { min(3_600, max(30, changeDebounceSeconds)) }
    var normalizedRetentionLimit: Int? { retentionLimit.map { max(1, $0) } }
    var normalizedWeeklyDays: [Int] {
        let valid = Set(weeklyDays.filter { (1...7).contains($0) })
        return valid.isEmpty ? [2] : valid.sorted()
    }

    init(
        mode: CloudBackupScheduleMode = .manual,
        intervalMinutes: Int = 60,
        dailyHour: Int = 22,
        dailyMinute: Int = 0,
        weeklyDays: [Int] = [2, 3, 4, 5, 6],
        cronExpression: String = "0 22 * * *",
        syncOnLocalChanges: Bool = false,
        changeDebounceSeconds: Int = 300,
        catchUpMissedRuns: Bool = true,
        retentionLimit: Int? = 30
    ) {
        self.mode = mode
        self.intervalMinutes = intervalMinutes
        self.dailyHour = dailyHour
        self.dailyMinute = dailyMinute
        self.weeklyDays = weeklyDays
        self.cronExpression = cronExpression
        self.syncOnLocalChanges = syncOnLocalChanges
        self.changeDebounceSeconds = changeDebounceSeconds
        self.catchUpMissedRuns = catchUpMissedRuns
        self.retentionLimit = retentionLimit
    }

    private enum CodingKeys: String, CodingKey {
        case mode, intervalMinutes, dailyHour, dailyMinute, weeklyDays, cronExpression
        case syncOnLocalChanges, changeDebounceSeconds, catchUpMissedRuns, retentionLimit
    }

    init(from decoder: Decoder) throws {
        var value = CloudBackupSchedule()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value.mode = (try? c.decodeIfPresent(CloudBackupScheduleMode.self, forKey: .mode)) ?? value.mode
        value.intervalMinutes = try c.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? value.intervalMinutes
        value.dailyHour = try c.decodeIfPresent(Int.self, forKey: .dailyHour) ?? value.dailyHour
        value.dailyMinute = try c.decodeIfPresent(Int.self, forKey: .dailyMinute) ?? value.dailyMinute
        value.weeklyDays = try c.decodeIfPresent([Int].self, forKey: .weeklyDays) ?? value.weeklyDays
        value.cronExpression = try c.decodeIfPresent(String.self, forKey: .cronExpression) ?? value.cronExpression
        value.syncOnLocalChanges = try c.decodeIfPresent(Bool.self, forKey: .syncOnLocalChanges) ?? value.syncOnLocalChanges
        value.changeDebounceSeconds = try c.decodeIfPresent(Int.self, forKey: .changeDebounceSeconds) ?? value.changeDebounceSeconds
        value.catchUpMissedRuns = try c.decodeIfPresent(Bool.self, forKey: .catchUpMissedRuns) ?? value.catchUpMissedRuns
        if c.contains(.retentionLimit) {
            value.retentionLimit = try c.decodeIfPresent(Int.self, forKey: .retentionLimit)
        }
        self = value
    }
}

nonisolated struct DropboxBackupConfig: Codable, Equatable, Sendable {
    var appKey: String = ""
    var folderPath: String = "/VoizBackup"
    var accountDisplayName: String?
    var accountEmail: String?

    var normalizedFolderPath: String {
        let components = folderPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        if components.isEmpty { return "/VoizBackup" }
        return "/" + components.joined(separator: "/")
    }
}

nonisolated struct GoogleDriveBackupConfig: Codable, Equatable, Sendable {
    var clientID: String = ""
    var folderName: String = "VoizBackup"
    var parentFolderID: String = ""
    var accountDisplayName: String?
    var accountEmail: String?

    var normalizedFolderName: String {
        let trimmed = folderName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        return trimmed.isEmpty ? "VoizBackup" : trimmed
    }

    var normalizedParentFolderID: String {
        parentFolderID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated struct AWSS3BackupConfig: Codable, Equatable, Sendable {
    var bucket: String = ""
    var region: String = "us-east-1"
    var prefix: String = "voiz-backups"
    var customEndpoint: String = ""
    var usePathStyle: Bool = false

    var normalizedBucket: String { bucket.trimmingCharacters(in: .whitespacesAndNewlines) }
    var normalizedRegion: String {
        let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "us-east-1" : trimmed
    }
    var normalizedPrefix: String { CloudBackupKeyPath.normalizePrefix(prefix) }
    var normalizedCustomEndpoint: String { customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines) }
}

nonisolated struct CloudflareR2BackupConfig: Codable, Equatable, Sendable {
    var accountID: String = ""
    var bucket: String = ""
    var prefix: String = "voiz-backups"
    var jurisdictionEndpoint: String = ""

    var normalizedAccountID: String { accountID.trimmingCharacters(in: .whitespacesAndNewlines) }
    var normalizedBucket: String { bucket.trimmingCharacters(in: .whitespacesAndNewlines) }
    var normalizedPrefix: String { CloudBackupKeyPath.normalizePrefix(prefix) }
    var normalizedJurisdictionEndpoint: String { jurisdictionEndpoint.trimmingCharacters(in: .whitespacesAndNewlines) }

    var resolvedEndpointURL: URL? {
        let raw = normalizedJurisdictionEndpoint
        if !raw.isEmpty {
            let candidate = raw.contains("://") ? raw : "https://\(raw)"
            return URL(string: candidate)
        }
        let account = normalizedAccountID
        guard !account.isEmpty else { return nil }
        return URL(string: "https://\(account).r2.cloudflarestorage.com")
    }
}

nonisolated enum CloudBackupKeyPath {
    static func normalizePrefix(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
    }

    static func validateRelativeKey(_ raw: String) throws -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              !key.hasPrefix("/"),
              !key.contains("\\"),
              !key.contains("\0") else {
            throw CloudBackupError.invalidManifest
        }
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw CloudBackupError.invalidManifest
        }
        return parts.map(String.init).joined(separator: "/")
    }
}

nonisolated struct CloudBackupConfiguration: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var isEnabled: Bool = false
    var activeProvider: CloudBackupProviderKind = .awsS3
    var contentMode: CloudBackupContentMode = .audioAndText
    var includeTemplatesAndPreferences: Bool = true
    var schedule: CloudBackupSchedule = CloudBackupSchedule()
    var dropbox: DropboxBackupConfig = DropboxBackupConfig()
    var googleDrive: GoogleDriveBackupConfig = GoogleDriveBackupConfig()
    var awsS3: AWSS3BackupConfig = AWSS3BackupConfig()
    var cloudflareR2: CloudflareR2BackupConfig = CloudflareR2BackupConfig()
    var lastScheduledRunAt: Date?
    var lastSuccessfulBackupAt: Date?
    var lastSnapshotID: String?

    init(
        schemaVersion: Int = 1,
        isEnabled: Bool = false,
        activeProvider: CloudBackupProviderKind = .awsS3,
        contentMode: CloudBackupContentMode = .audioAndText,
        includeTemplatesAndPreferences: Bool = true,
        schedule: CloudBackupSchedule = CloudBackupSchedule(),
        dropbox: DropboxBackupConfig = DropboxBackupConfig(),
        googleDrive: GoogleDriveBackupConfig = GoogleDriveBackupConfig(),
        awsS3: AWSS3BackupConfig = AWSS3BackupConfig(),
        cloudflareR2: CloudflareR2BackupConfig = CloudflareR2BackupConfig(),
        lastScheduledRunAt: Date? = nil,
        lastSuccessfulBackupAt: Date? = nil,
        lastSnapshotID: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.isEnabled = isEnabled
        self.activeProvider = activeProvider
        self.contentMode = contentMode
        self.includeTemplatesAndPreferences = includeTemplatesAndPreferences
        self.schedule = schedule
        self.dropbox = dropbox
        self.googleDrive = googleDrive
        self.awsS3 = awsS3
        self.cloudflareR2 = cloudflareR2
        self.lastScheduledRunAt = lastScheduledRunAt
        self.lastSuccessfulBackupAt = lastSuccessfulBackupAt
        self.lastSnapshotID = lastSnapshotID
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isEnabled, activeProvider, contentMode, includeTemplatesAndPreferences
        case schedule, dropbox, googleDrive, awsS3, cloudflareR2
        case lastScheduledRunAt, lastSuccessfulBackupAt, lastSnapshotID
    }

    init(from decoder: Decoder) throws {
        var value = CloudBackupConfiguration()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? value.schemaVersion
        value.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? value.isEnabled
        value.activeProvider = (try? c.decodeIfPresent(CloudBackupProviderKind.self, forKey: .activeProvider)) ?? value.activeProvider
        value.contentMode = (try? c.decodeIfPresent(CloudBackupContentMode.self, forKey: .contentMode)) ?? value.contentMode
        value.includeTemplatesAndPreferences = try c.decodeIfPresent(Bool.self, forKey: .includeTemplatesAndPreferences) ?? value.includeTemplatesAndPreferences
        value.schedule = (try? c.decodeIfPresent(CloudBackupSchedule.self, forKey: .schedule)) ?? value.schedule
        value.dropbox = (try? c.decodeIfPresent(DropboxBackupConfig.self, forKey: .dropbox)) ?? value.dropbox
        value.googleDrive = (try? c.decodeIfPresent(GoogleDriveBackupConfig.self, forKey: .googleDrive)) ?? value.googleDrive
        value.awsS3 = (try? c.decodeIfPresent(AWSS3BackupConfig.self, forKey: .awsS3)) ?? value.awsS3
        value.cloudflareR2 = (try? c.decodeIfPresent(CloudflareR2BackupConfig.self, forKey: .cloudflareR2)) ?? value.cloudflareR2
        value.lastScheduledRunAt = try c.decodeIfPresent(Date.self, forKey: .lastScheduledRunAt)
        value.lastSuccessfulBackupAt = try c.decodeIfPresent(Date.self, forKey: .lastSuccessfulBackupAt)
        value.lastSnapshotID = try c.decodeIfPresent(String.self, forKey: .lastSnapshotID)
        self = value
    }
}

nonisolated enum CloudBackupTrigger: String, Codable, Sendable {
    case manual
    case scheduled
    case cron
    case onChange
    case catchUp

    var displayName: String {
        switch self {
        case .manual: return String(localized: "Manual")
        case .scheduled: return String(localized: "Agendado")
        case .cron: return String(localized: "Cron")
        case .onChange: return String(localized: "Ao alterar")
        case .catchUp: return String(localized: "Recuperação de agenda")
        }
    }
}

nonisolated enum CloudBackupRunStatus: String, Codable, Sendable {
    case succeeded
    case failed
    case cancelled
    case deferredBusy

    var displayName: String {
        switch self {
        case .succeeded: return String(localized: "Concluído")
        case .failed: return String(localized: "Falhou")
        case .cancelled: return String(localized: "Cancelado")
        case .deferredBusy: return String(localized: "Adiado")
        }
    }
}

nonisolated struct CloudBackupRunRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let startedAt: Date
    let finishedAt: Date
    let provider: CloudBackupProviderKind
    let contentMode: CloudBackupContentMode
    let trigger: CloudBackupTrigger
    let status: CloudBackupRunStatus
    let snapshotID: String?
    let uploadedFiles: Int
    let skippedFiles: Int
    let uploadedBytes: Int64
    let errorSummary: String?
}

nonisolated struct CloudBackupProgress: Equatable, Sendable {
    var phaseDescription: String
    var completedUnits: Int
    var totalUnits: Int
    var completedBytes: Int64
    var totalBytes: Int64

    var fractionCompleted: Double {
        if totalBytes > 0 {
            return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
        }
        guard totalUnits > 0 else { return 0 }
        return min(1, max(0, Double(completedUnits) / Double(totalUnits)))
    }
}

nonisolated struct CloudBackupConnectionInfo: Equatable, Sendable {
    var provider: CloudBackupProviderKind
    var accountDisplayName: String?
    var accountEmail: String?
    var destinationSummary: String
}

nonisolated enum CloudBackupRestoreDestination: String, CaseIterable, Codable, Identifiable, Sendable {
    case newLocalLibrary
    case mergeCurrentLibrary
    case replaceCurrentLibrary

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .newLocalLibrary: return String(localized: "Nova biblioteca local")
        case .mergeCurrentLibrary: return String(localized: "Mesclar na biblioteca atual")
        case .replaceCurrentLibrary: return String(localized: "Substituir a biblioteca atual")
        }
    }

    var detailDescription: String {
        switch self {
        case .newLocalLibrary:
            return String(localized: "Cria uma nova biblioteca isolada e a abre sem alterar seus dados atuais.")
        case .mergeCurrentLibrary:
            return String(localized: "Adiciona e atualiza itens do backup mantendo registros locais existentes e áudios locais.")
        case .replaceCurrentLibrary:
            return String(localized: "Cria uma cópia de segurança local antes de substituir a biblioteca atual pelos dados do backup.")
        }
    }
}

nonisolated struct CloudBackupRestoreOptions: Equatable, Sendable {
    var destination: CloudBackupRestoreDestination = .newLocalLibrary
    var restoreTemplatesAndPreferences: Bool = true
    var restoreProfile: Bool = true
    var restoreAudioIfAvailable: Bool = true
}

nonisolated struct CloudBackupRestoreReport: Equatable, Sendable {
    var snapshotID: String
    var destination: CloudBackupRestoreDestination
    var targetLibraryID: UUID
    var meetingsRestored: Int
    var foldersRestored: Int
    var dictationsRestored: Int
    var translationsRestored: Int
    var chatsRestored: Int
    var templatesRestored: Int
    var workspaceRestored: Bool
    var audioFilesRestored: Int
    var syncEntitiesRestored: Int
    var conflictsRestored: Int
    var safetyCopyPath: String?
}

nonisolated enum CloudBackupEntryCategory: String, Codable, Sendable {
    case meeting
    case meetingAudio
    case folders
    case dictations
    case dictationAudio
    case translations
    case chats
    case workspace
    case syncIndex
    case templates
    case profile
    case preferences
    case chatModelChoice
}

nonisolated struct CloudBackupManifestEntry: Codable, Equatable, Sendable {
    var logicalPath: String
    var category: CloudBackupEntryCategory
    var sha256: String
    var byteSize: Int64
    var blobKey: String
    var isAudio: Bool
    var entityID: String?
}

nonisolated struct CloudBackupAudioReference: Codable, Equatable, Sendable {
    var logicalPath: String
    var category: CloudBackupEntryCategory
    var entityID: String
    var fileName: String
    var byteSize: Int64
    var includedInSnapshot: Bool
}

nonisolated struct CloudBackupSummaryCounts: Codable, Equatable, Sendable {
    var meetings: Int = 0
    var folders: Int = 0
    var dictations: Int = 0
    var translations: Int = 0
    var chats: Int = 0
    var templates: Int = 0
    var workspaceRecords: Int = 0
    var trashItems: Int = 0
    var conflicts: Int = 0
    var audioFiles: Int = 0
    var totalBytes: Int64 = 0
    var audioBytes: Int64 = 0
}

nonisolated struct CloudBackupManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = CloudBackupManifest.currentSchemaVersion
    var snapshotID: String
    var createdAt: Date
    var appVersion: String
    var sourceBundleIdentifier: String
    var sourceLibraryID: UUID
    var deviceLabel: String
    var contentMode: CloudBackupContentMode
    var counts: CloudBackupSummaryCounts
    var entries: [CloudBackupManifestEntry]
    var audioReferences: [CloudBackupAudioReference]
}

nonisolated struct CloudBackupRemoteSnapshotSummary: Identifiable, Codable, Equatable, Sendable {
    var id: String { snapshotID }
    var snapshotID: String
    var createdAt: Date
    var deviceLabel: String
    var sourceLibraryID: UUID
    var contentMode: CloudBackupContentMode
    var counts: CloudBackupSummaryCounts
    var manifestKey: String
}

nonisolated struct CloudBackupRemoteIndex: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = CloudBackupRemoteIndex.currentSchemaVersion
    var updatedAt: Date
    var latestSnapshotID: String?
    var snapshots: [CloudBackupRemoteSnapshotSummary]
}

nonisolated struct BackupHistoryRecord<Entry: Codable>: Codable {
    var id: UUID
    var timestampMs: Int64
    var hidden: Bool
    var entry: Entry
}

nonisolated struct BackupSyncEntityRecord: Codable, Equatable, Sendable {
    var entityKey: String
    var entityType: String
    var entityID: String
    var documentData: Data
    var visibility: String
    var revision: Int64
}

nonisolated struct BackupSyncTombstoneRecord: Codable, Equatable, Sendable {
    var entityKey: String
    var visibility: String
    var revision: Int64
}

nonisolated struct BackupSyncConflictRecord: Codable, Equatable, Sendable {
    var entityKey: String
    var cursor: Int64
    var payloadSHA256: String
    var documentData: Data
    var resolved: Bool
}

nonisolated struct BackupSyncLocalTrashChildRecord: Codable, Equatable, Sendable {
    var parent: String
    var child: String
}

nonisolated struct BackupSyncIndexState: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var entities: [BackupSyncEntityRecord] = []
    var tombstones: [BackupSyncTombstoneRecord] = []
    var conflicts: [BackupSyncConflictRecord] = []
    var localTrashChildren: [BackupSyncLocalTrashChildRecord] = []
}

nonisolated enum CloudBackupError: Error, LocalizedError, Equatable, Sendable {
    case providerNotConfigured(CloudBackupProviderKind)
    case missingCredentials(CloudBackupProviderKind)
    case credentialsUnavailable
    case libraryUnavailable
    case activeWorkInProgress
    case operationAlreadyRunning
    case invalidSchedule(String)
    case oauthCancelled
    case oauthFailed(String)
    case authenticationFailed(CloudBackupProviderKind)
    case rateLimited(retryAfterSeconds: Int?)
    case networkFailure(String)
    case providerError(statusCode: Int, message: String)
    case objectNotFound(String)
    case invalidManifest
    case integrityMismatch(path: String)
    case restoreFailed(String)

    var errorDescription: String? {
        switch self {
        case .providerNotConfigured(let provider):
            return String(localized: "Configure o destino de backup para \(provider.displayName) antes de continuar.")
        case .missingCredentials(let provider):
            return String(localized: "Conecte ou informe as credenciais de \(provider.displayName) no Keychain antes de continuar.")
        case .credentialsUnavailable:
            return String(localized: "Não foi possível acessar as credenciais de backup no Keychain.")
        case .libraryUnavailable:
            return String(localized: "A biblioteca local não está pronta para backup ou restauração.")
        case .activeWorkInProgress:
            return String(localized: "Conclua a gravação, o processamento ou a resposta de IA antes de restaurar ou trocar a biblioteca.")
        case .operationAlreadyRunning:
            return String(localized: "Já existe uma operação de backup ou restauração em andamento.")
        case .invalidSchedule(let message):
            return message
        case .oauthCancelled:
            return String(localized: "A autorização foi cancelada.")
        case .oauthFailed(let detail):
            return String(localized: "Não foi possível concluir a autorização: \(CloudBackupRedactor.redact(detail))")
        case .authenticationFailed(let provider):
            return String(localized: "As credenciais de \(provider.displayName) foram recusadas ou expiraram.")
        case .rateLimited:
            return String(localized: "O provedor limitou as requisições temporariamente. Tente novamente em instantes.")
        case .networkFailure(let detail):
            return String(localized: "Erro de rede durante o backup: \(CloudBackupRedactor.redact(detail))")
        case .providerError(let statusCode, let message):
            let clean = CloudBackupRedactor.redact(message)
            return String(localized: "O provedor respondeu com erro (\(statusCode)): \(clean)")
        case .objectNotFound(let key):
            return String(localized: "Arquivo ausente no backup remoto: \(key)")
        case .invalidManifest:
            return String(localized: "O manifesto do snapshot é inválido ou incompatível com esta versão.")
        case .integrityMismatch(let path):
            return String(localized: "Falha na verificação de integridade do arquivo: \(path). A biblioteca atual foi preservada.")
        case .restoreFailed(let detail):
            return String(localized: "Não foi possível concluir a restauração: \(CloudBackupRedactor.redact(detail))")
        }
    }
}

nonisolated enum CloudBackupRedactor {
    private static let patterns: [(regex: NSRegularExpression, replacement: String)] = {
        let specs: [(String, String)] = [
            (#"(?i)(authorization\s*[:=]\s*bearer\s+)[^\s,;\"']+"#, "$1[REDACTED]"),
            (#"(?i)(bearer\s+)[A-Za-z0-9\-._~+/]+=*"#, "$1[REDACTED]"),
            (#"(?i)(AWS4-HMAC-SHA256\s+Credential=)[^,\s]+"#, "$1[REDACTED]"),
            (#"(?i)(Signature=)[0-9a-fA-F]{16,}"#, "$1[REDACTED]"),
            (#"(?i)((?:access_token|refresh_token|client_secret|secret_access_key|x-amz-security-token|code|token)\s*[:=]\s*\"?)[^\s&,\"']+"#, "$1[REDACTED]"),
            (#"sl\.[A-Za-z0-9\-_]{16,}"#, "[REDACTED]"),
            (#"ya29\.[A-Za-z0-9\-_]{16,}"#, "[REDACTED]")
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    static func redact(_ raw: String) -> String {
        var result = raw
        for item in patterns {
            let range = NSRange(result.startIndex..., in: result)
            result = item.regex.stringByReplacingMatches(in: result, range: range, withTemplate: item.replacement)
        }
        return String(result.prefix(400))
    }
}
