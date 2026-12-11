import AppKit
import Combine
import Foundation

@MainActor
final class CloudBackupCoordinator: ObservableObject {
    static let shared = CloudBackupCoordinator()

    enum OperationState: Equatable {
        case idle
        case authenticating(CloudBackupProviderKind)
        case testing(CloudBackupProviderKind)
        case waitingForIdle(CloudBackupTrigger)
        case backingUp(CloudBackupProgress)
        case restoring(CloudBackupProgress)

        var isBusy: Bool {
            if case .idle = self { return false }
            return true
        }
    }

    @Published private(set) var configuration: CloudBackupConfiguration
    @Published private(set) var credentials: CloudBackupCredentialsRecord = CloudBackupCredentialsRecord()
    @Published private(set) var history: [CloudBackupRunRecord]
    @Published private(set) var operationState: OperationState = .idle
    @Published private(set) var nextScheduledRunAt: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var isSavingCredentials = false
    @Published private(set) var credentialsLoaded = false

    private let configStore: CloudBackupConfigurationStore
    private let credentialsStore: any CloudBackupCredentialsPersisting
    private let httpClient: any CloudBackupHTTPClient
    private let libraryRuntime: LocalLibraryRuntime
    private let defaults: UserDefaults
    private let bundleIdentifier: String
    private let hasActiveWork: @MainActor () -> Bool
    private let now: @Sendable () -> Date
    private let openURL: @MainActor (URL) -> Bool
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let storeFactory: (@Sendable (CloudBackupProviderKind, CloudBackupConfiguration, CloudBackupCredentialsRecord) throws -> any CloudBackupObjectStore)?

    private let credentialQueue = DispatchQueue(label: "voiz.backup.credentials.work", qos: .userInitiated)
    private var activeTask: Task<Void, Never>?
    private var schedulerTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var catchUpTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var schedulerStarted = false

    init(
        configStore: CloudBackupConfigurationStore = CloudBackupConfigurationStore(),
        credentialsStore: any CloudBackupCredentialsPersisting = CloudBackupCredentialsStore(),
        httpClient: any CloudBackupHTTPClient = URLSessionCloudBackupHTTPClient(),
        libraryRuntime: LocalLibraryRuntime = .shared,
        defaults: UserDefaults = .standard,
        bundleIdentifier: String = AppEnvironment.current.bundleIdentifier,
        hasActiveWork: @escaping @MainActor () -> Bool = { VoizWorkTracker.shared.hasActiveWork },
        now: @escaping @Sendable () -> Date = { Date() },
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        storeFactory: (@Sendable (CloudBackupProviderKind, CloudBackupConfiguration, CloudBackupCredentialsRecord) throws -> any CloudBackupObjectStore)? = nil
    ) {
        self.configStore = configStore
        self.credentialsStore = credentialsStore
        self.httpClient = httpClient
        self.libraryRuntime = libraryRuntime
        self.defaults = defaults
        self.bundleIdentifier = bundleIdentifier
        self.hasActiveWork = hasActiveWork
        self.now = now
        self.openURL = openURL
        self.sleep = sleep
        self.storeFactory = storeFactory

        self.configuration = configStore.loadConfiguration()
        self.history = configStore.loadHistory()
    }

    // MARK: - Configuration & Credentials

    func loadCredentialsIfNeeded() async {
        guard !credentialsLoaded else { return }
        await reloadCredentials()
    }

    func reloadCredentials() async {
        do {
            let loaded = try await runCredentialWork { [credentialsStore] in
                try credentialsStore.read() ?? CloudBackupCredentialsRecord()
            }
            credentials = loaded
            credentialsLoaded = true
        } catch {
            lastError = CloudBackupError.credentialsUnavailable.localizedDescription
            credentialsLoaded = false
        }
    }

    @discardableResult
    func saveCredentials(_ updated: CloudBackupCredentialsRecord) async -> Bool {
        isSavingCredentials = true
        defer { isSavingCredentials = false }
        do {
            try await runCredentialWork { [credentialsStore] in
                try credentialsStore.write(updated)
            }
            credentials = updated
            credentialsLoaded = true
            lastError = nil
            return true
        } catch {
            lastError = CloudBackupError.credentialsUnavailable.localizedDescription
            return false
        }
    }

    func updateConfiguration(_ mutate: (inout CloudBackupConfiguration) -> Void) {
        var updated = configuration
        mutate(&updated)
        configuration = updated
        lastError = nil
        do {
            try configStore.saveConfiguration(updated)
        } catch {
            lastError = CloudBackupRedactor.redact(error.localizedDescription)
        }
        reschedule()
    }

    func clearHistory() {
        do {
            try configStore.clearHistory()
            history = []
        } catch {
            lastError = CloudBackupRedactor.redact(error.localizedDescription)
        }
    }

    func disconnectProvider(_ provider: CloudBackupProviderKind) async {
        await loadCredentialsIfNeeded()
        var updatedCreds = credentials
        updatedCreds.clearProvider(provider)
        guard await saveCredentials(updatedCreds) else { return }
        updateConfiguration { cfg in
            switch provider {
            case .dropbox:
                cfg.dropbox.accountDisplayName = nil
                cfg.dropbox.accountEmail = nil
            case .googleDrive:
                cfg.googleDrive.accountDisplayName = nil
                cfg.googleDrive.accountEmail = nil
            case .awsS3, .cloudflareR2:
                break
            }
        }
        statusMessage = String(localized: "Credenciais removidas do Keychain.")
    }

    // MARK: - OAuth 2.0 PKCE

    func connectDropbox() async {
        guard !operationState.isBusy else { return }
        let appKey = configuration.dropbox.appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appKey.isEmpty else {
            lastError = CloudBackupError.providerNotConfigured(.dropbox).localizedDescription
            return
        }

        await loadCredentialsIfNeeded()
        operationState = .authenticating(.dropbox)
        lastError = nil
        statusMessage = String(localized: "Aguardando autorização do Dropbox no navegador…")
        let listener = CloudBackupLoopbackOAuthListener()

        defer {
            listener.cancel()
            if case .authenticating = operationState { operationState = .idle }
        }

        do {
            let pkce = try CloudBackupPKCE.generate()
            let state = try CloudBackupPKCE.generateState()
            let port = try await listener.bindPort(
                preferredPort: AppEnvironment.current.cloudBackupOAuthPort,
                allowEphemeralFallback: false
            )
            let redirectURI = CloudBackupOAuthHelper.dropboxRedirectURI(port: port)
            let authURL = try CloudBackupOAuthHelper.dropboxAuthorizationURL(
                appKey: appKey,
                redirectURI: redirectURI,
                pkce: pkce,
                state: state
            )
            guard openURL(authURL) else {
                throw CloudBackupError.oauthFailed(String(localized: "Não foi possível abrir o navegador."))
            }

            let code = try await listener.waitForCallbackCode(
                expectedPath: CloudBackupOAuthHelper.dropboxCallbackPath,
                expectedState: state
            )
            let tokens = try await CloudBackupOAuthHelper.exchangeDropboxCode(
                code: code,
                appKey: appKey,
                redirectURI: redirectURI,
                codeVerifier: pkce.verifier,
                httpClient: httpClient
            )

            var updated = credentials
            updated.dropboxAccessToken = tokens.accessToken
            if let refresh = tokens.refreshToken, !refresh.isEmpty {
                updated.dropboxRefreshToken = refresh
            }
            updated.dropboxExpiresAt = tokens.expiresAt
            guard await saveCredentials(updated) else { return }

            let store = try makeStore(for: .dropbox, configuration: configuration, credentials: updated)
            let info = try await store.testConnection()
            updateConfiguration { cfg in
                cfg.dropbox.accountDisplayName = info.accountDisplayName
                cfg.dropbox.accountEmail = info.accountEmail
            }
            statusMessage = String(localized: "Dropbox conectado com sucesso.")
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
        }
    }

    func connectGoogleDrive() async {
        guard !operationState.isBusy else { return }
        let clientID = configuration.googleDrive.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else {
            lastError = CloudBackupError.providerNotConfigured(.googleDrive).localizedDescription
            return
        }

        await loadCredentialsIfNeeded()
        operationState = .authenticating(.googleDrive)
        lastError = nil
        statusMessage = String(localized: "Aguardando autorização do Google Drive no navegador…")
        let listener = CloudBackupLoopbackOAuthListener()

        defer {
            listener.cancel()
            if case .authenticating = operationState { operationState = .idle }
        }

        do {
            let pkce = try CloudBackupPKCE.generate()
            let state = try CloudBackupPKCE.generateState()
            let port = try await listener.bindPort(
                preferredPort: AppEnvironment.current.cloudBackupOAuthPort,
                allowEphemeralFallback: true
            )
            let redirectURI = CloudBackupOAuthHelper.googleDriveRedirectURI(port: port)
            let authURL = try CloudBackupOAuthHelper.googleDriveAuthorizationURL(
                clientID: clientID,
                redirectURI: redirectURI,
                pkce: pkce,
                state: state
            )
            guard openURL(authURL) else {
                throw CloudBackupError.oauthFailed(String(localized: "Não foi possível abrir o navegador."))
            }

            let code = try await listener.waitForCallbackCode(
                expectedPath: CloudBackupOAuthHelper.googleDriveCallbackPath,
                expectedState: state
            )
            let tokens = try await CloudBackupOAuthHelper.exchangeGoogleCode(
                code: code,
                clientID: clientID,
                clientSecret: credentials.googleDriveClientSecret,
                redirectURI: redirectURI,
                codeVerifier: pkce.verifier,
                httpClient: httpClient
            )

            var updated = credentials
            updated.googleDriveAccessToken = tokens.accessToken
            if let refresh = tokens.refreshToken, !refresh.isEmpty {
                updated.googleDriveRefreshToken = refresh
            }
            updated.googleDriveExpiresAt = tokens.expiresAt
            guard await saveCredentials(updated) else { return }

            let store = try makeStore(for: .googleDrive, configuration: configuration, credentials: updated)
            let info = try await store.testConnection()
            updateConfiguration { cfg in
                cfg.googleDrive.accountDisplayName = info.accountDisplayName
                cfg.googleDrive.accountEmail = info.accountEmail
            }
            statusMessage = String(localized: "Google Drive conectado com sucesso.")
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
        }
    }

    // MARK: - Connection Test

    @discardableResult
    func testConnection(for provider: CloudBackupProviderKind? = nil) async -> CloudBackupConnectionInfo? {
        guard !operationState.isBusy else { return nil }
        let target = provider ?? configuration.activeProvider
        await loadCredentialsIfNeeded()
        operationState = .testing(target)
        lastError = nil
        defer {
            if case .testing = operationState { operationState = .idle }
        }

        do {
            let store = try makeStore(for: target, configuration: configuration, credentials: credentials)
            let info = try await store.testConnection()
            if target == .dropbox {
                updateConfiguration { cfg in
                    cfg.dropbox.accountDisplayName = info.accountDisplayName
                    cfg.dropbox.accountEmail = info.accountEmail
                }
            } else if target == .googleDrive {
                updateConfiguration { cfg in
                    cfg.googleDrive.accountDisplayName = info.accountDisplayName
                    cfg.googleDrive.accountEmail = info.accountEmail
                }
            }
            let detail = info.accountEmail ?? info.accountDisplayName ?? info.destinationSummary
            statusMessage = String(localized: "Conexão verificada: \(detail)")
            return info
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
            return nil
        }
    }

    // MARK: - Backup

    @discardableResult
    func runBackup(trigger: CloudBackupTrigger = .manual) async -> CloudBackupRunRecord? {
        if operationState.isBusy {
            if trigger == .manual {
                lastError = CloudBackupError.operationAlreadyRunning.localizedDescription
            }
            return nil
        }

        await loadCredentialsIfNeeded()
        let startedAt = now()
        let provider = configuration.activeProvider
        let contentMode = configuration.contentMode

        if trigger == .manual && hasActiveWork() {
            lastError = CloudBackupError.activeWorkInProgress.localizedDescription
            return nil
        }

        if trigger != .manual && hasActiveWork() {
            operationState = .waitingForIdle(trigger)
            let deadline = now().addingTimeInterval(30 * 60)
            while hasActiveWork() {
                if Task.isCancelled || now() >= deadline {
                    operationState = .idle
                    let deferred = CloudBackupRunRecord(
                        id: UUID(),
                        startedAt: startedAt,
                        finishedAt: now(),
                        provider: provider,
                        contentMode: contentMode,
                        trigger: trigger,
                        status: .deferredBusy,
                        snapshotID: nil,
                        uploadedFiles: 0,
                        skippedFiles: 0,
                        uploadedBytes: 0,
                        errorSummary: String(localized: "Adiado porque havia gravação ou processamento ativo.")
                    )
                    try? configStore.appendRun(deferred)
                    history = configStore.loadHistory()
                    reschedule()
                    return deferred
                }
                do { try await sleep(2) } catch {
                    operationState = .idle
                    return nil
                }
            }
        }

        guard let context = libraryRuntime.context, let persistence = libraryRuntime.persistence else {
            lastError = CloudBackupError.libraryUnavailable.localizedDescription
            operationState = .idle
            return nil
        }

        let taskBox = Task<CloudBackupRunRecord?, Never> { @MainActor in
            let activity = VoizWorkTracker.shared.beginActivity()
            defer {
                activity.finish()
                self.operationState = .idle
                self.activeTask = nil
            }

            do {
                self.lastError = nil
                self.operationState = .backingUp(CloudBackupProgress(
                    phaseDescription: String(localized: "Preparando snapshot local…"),
                    completedUnits: 0,
                    totalUnits: 1,
                    completedBytes: 0,
                    totalBytes: 0
                ))

                let snapshotDate = self.now()
                let snapshotID = VoizLibrarySnapshotBuilder.makeSnapshotID(date: snapshotDate)
                let staged = try VoizLibrarySnapshotBuilder.buildSnapshot(
                    context: context,
                    persistence: persistence,
                    contentMode: contentMode,
                    includeTemplatesAndPreferences: self.configuration.includeTemplatesAndPreferences,
                    defaults: self.defaults,
                    bundleIdentifier: self.bundleIdentifier,
                    createdAt: snapshotDate,
                    snapshotID: snapshotID
                )
                defer { staged.cleanup() }

                let store = try self.makeStore(for: provider, configuration: self.configuration, credentials: self.credentials)
                let remoteBlobs = try await store.listKeys(prefix: "blobs/")
                let existingKeys = Set(remoteBlobs.map(\.key))

                var seenBlobKeys = Set<String>()
                var uniqueToUpload: [StagedBackupEntry] = []
                for entry in staged.entries {
                    let key = entry.manifestEntry.blobKey
                    if !existingKeys.contains(key) && seenBlobKeys.insert(key).inserted {
                        uniqueToUpload.append(entry)
                    }
                }

                let skippedFiles = staged.entries.count - uniqueToUpload.count
                let totalUploadBytes = uniqueToUpload.reduce(Int64(0)) { $0 + $1.manifestEntry.byteSize }
                var completedBytes: Int64 = 0

                for (index, entry) in uniqueToUpload.enumerated() {
                    try Task.checkCancellation()
                    let contentType = entry.manifestEntry.isAudio ? "application/octet-stream" : "application/json"
                    self.operationState = .backingUp(CloudBackupProgress(
                        phaseDescription: String(localized: "Enviando arquivos…"),
                        completedUnits: index,
                        totalUnits: max(1, uniqueToUpload.count),
                        completedBytes: completedBytes,
                        totalBytes: totalUploadBytes
                    ))
                    try await store.uploadFile(
                        at: entry.localFileURL,
                        to: entry.manifestEntry.blobKey,
                        contentType: contentType,
                        progress: nil
                    )
                    completedBytes += entry.manifestEntry.byteSize
                    self.operationState = .backingUp(CloudBackupProgress(
                        phaseDescription: String(localized: "Enviando arquivos…"),
                        completedUnits: index + 1,
                        totalUnits: max(1, uniqueToUpload.count),
                        completedBytes: completedBytes,
                        totalBytes: totalUploadBytes
                    ))
                }

                try Task.checkCancellation()

                let isoEncoder = JSONEncoder()
                isoEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                isoEncoder.dateEncodingStrategy = .iso8601

                let manifestKey = "snapshots/\(staged.manifest.snapshotID)/manifest.json"
                let manifestData = try isoEncoder.encode(staged.manifest)
                try await store.uploadData(manifestData, to: manifestKey, contentType: "application/json")

                let summary = CloudBackupRemoteSnapshotSummary(
                    snapshotID: staged.manifest.snapshotID,
                    createdAt: staged.manifest.createdAt,
                    deviceLabel: staged.manifest.deviceLabel,
                    sourceLibraryID: staged.manifest.sourceLibraryID,
                    contentMode: staged.manifest.contentMode,
                    counts: staged.manifest.counts,
                    manifestKey: manifestKey
                )

                var remoteIndex = (try? await self.fetchRemoteIndex(from: store))
                    ?? CloudBackupRemoteIndex(updatedAt: self.now(), latestSnapshotID: nil, snapshots: [])
                remoteIndex.snapshots.removeAll { $0.snapshotID == summary.snapshotID }
                remoteIndex.snapshots.insert(summary, at: 0)
                remoteIndex.snapshots.sort {
                    if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                    return $0.snapshotID > $1.snapshotID
                }
                remoteIndex.updatedAt = self.now()
                remoteIndex.latestSnapshotID = remoteIndex.snapshots.first?.snapshotID

                var pruned: [CloudBackupRemoteSnapshotSummary] = []
                if let limit = self.configuration.schedule.normalizedRetentionLimit,
                   remoteIndex.snapshots.count > limit {
                    pruned = Array(remoteIndex.snapshots.dropFirst(limit))
                    remoteIndex.snapshots = Array(remoteIndex.snapshots.prefix(limit))
                }

                let indexData = try isoEncoder.encode(remoteIndex)
                try await store.uploadData(indexData, to: "snapshots/index.json", contentType: "application/json")
                let latestData = try isoEncoder.encode(summary)
                try await store.uploadData(latestData, to: "latest.json", contentType: "application/json")

                if !pruned.isEmpty {
                    await self.pruneSnapshotsSafely(
                        pruned: pruned,
                        retained: remoteIndex.snapshots,
                        currentManifest: staged.manifest,
                        remoteBlobs: remoteBlobs,
                        store: store
                    )
                }

                let finishedAt = self.now()
                self.updateConfiguration { cfg in
                    cfg.lastSuccessfulBackupAt = finishedAt
                    cfg.lastSnapshotID = staged.manifest.snapshotID
                    if [.scheduled, .cron, .catchUp].contains(trigger) {
                        cfg.lastScheduledRunAt = finishedAt
                    }
                }

                let record = CloudBackupRunRecord(
                    id: UUID(),
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    provider: provider,
                    contentMode: contentMode,
                    trigger: trigger,
                    status: .succeeded,
                    snapshotID: staged.manifest.snapshotID,
                    uploadedFiles: uniqueToUpload.count,
                    skippedFiles: skippedFiles,
                    uploadedBytes: totalUploadBytes,
                    errorSummary: nil
                )
                try? self.configStore.appendRun(record)
                self.history = self.configStore.loadHistory()
                self.statusMessage = String(localized: "Backup concluído: \(staged.manifest.counts.meetings) reuniões e \(staged.manifest.counts.dictations) ditados.")
                return record
            } catch is CancellationError {
                let record = CloudBackupRunRecord(
                    id: UUID(),
                    startedAt: startedAt,
                    finishedAt: self.now(),
                    provider: provider,
                    contentMode: contentMode,
                    trigger: trigger,
                    status: .cancelled,
                    snapshotID: nil,
                    uploadedFiles: 0,
                    skippedFiles: 0,
                    uploadedBytes: 0,
                    errorSummary: nil
                )
                try? self.configStore.appendRun(record)
                self.history = self.configStore.loadHistory()
                self.statusMessage = String(localized: "Backup cancelado.")
                return record
            } catch {
                let redacted = CloudBackupRedactor.redact(error.localizedDescription)
                self.lastError = redacted
                self.statusMessage = nil
                let record = CloudBackupRunRecord(
                    id: UUID(),
                    startedAt: startedAt,
                    finishedAt: self.now(),
                    provider: provider,
                    contentMode: contentMode,
                    trigger: trigger,
                    status: .failed,
                    snapshotID: nil,
                    uploadedFiles: 0,
                    skippedFiles: 0,
                    uploadedBytes: 0,
                    errorSummary: redacted
                )
                try? self.configStore.appendRun(record)
                self.history = self.configStore.loadHistory()
                self.reschedule()
                return record
            }
        }

        activeTask = Task { _ = await taskBox.value }
        return await taskBox.value
    }

    func cancelActiveOperation() {
        activeTask?.cancel()
    }

    // MARK: - Snapshots & Restore

    func listRemoteSnapshots(for provider: CloudBackupProviderKind? = nil) async throws -> [CloudBackupRemoteSnapshotSummary] {
        await loadCredentialsIfNeeded()
        let target = provider ?? configuration.activeProvider
        let store = try makeStore(for: target, configuration: configuration, credentials: credentials)
        if let index = try await fetchRemoteIndex(from: store) {
            return index.snapshots.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.snapshotID > $1.snapshotID
            }
        }
        let remoteObjects = try await store.listKeys(prefix: "snapshots/")
        let manifestKeys = remoteObjects.map(\.key).filter { $0.hasSuffix("/manifest.json") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var recovered: [CloudBackupRemoteSnapshotSummary] = []
        for key in manifestKeys {
            guard let data = try? await store.downloadData(from: key),
                  let manifest = try? decoder.decode(CloudBackupManifest.self, from: data),
                  manifest.schemaVersion == CloudBackupManifest.currentSchemaVersion else { continue }
            recovered.append(CloudBackupRemoteSnapshotSummary(
                snapshotID: manifest.snapshotID,
                createdAt: manifest.createdAt,
                deviceLabel: manifest.deviceLabel,
                sourceLibraryID: manifest.sourceLibraryID,
                contentMode: manifest.contentMode,
                counts: manifest.counts,
                manifestKey: key
            ))
        }
        return recovered.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.snapshotID > $1.snapshotID
        }
    }

    func restore(
        snapshotID: String,
        from provider: CloudBackupProviderKind,
        options: CloudBackupRestoreOptions
    ) async throws -> CloudBackupRestoreReport {
        guard !operationState.isBusy else {
            throw CloudBackupError.operationAlreadyRunning
        }
        await loadCredentialsIfNeeded()
        guard !hasActiveWork() else {
            throw CloudBackupError.activeWorkInProgress
        }

        let store = try makeStore(for: provider, configuration: configuration, credentials: credentials)
        lastError = nil
        operationState = .restoring(CloudBackupProgress(
            phaseDescription: String(localized: "Preparando restauração…"),
            completedUnits: 0,
            totalUnits: 1,
            completedBytes: 0,
            totalBytes: 0
        ))

        let taskBox = Task<CloudBackupRestoreReport, Error> { @MainActor in
            defer {
                self.operationState = .idle
                self.activeTask = nil
            }
            return try await VoizLibraryRestoreEngine.restore(
                snapshotID: snapshotID,
                from: store,
                options: options,
                runtime: self.libraryRuntime,
                defaults: self.defaults,
                bundleIdentifier: self.bundleIdentifier,
                hasActiveWork: self.hasActiveWork,
                progress: { progress in
                    self.operationState = .restoring(progress)
                }
            )
        }

        activeTask = Task { _ = try? await taskBox.value }
        do {
            let report = try await taskBox.value
            statusMessage = String(localized: "Restauração concluída com sucesso.")
            return report
        } catch {
            lastError = CloudBackupRedactor.redact(error.localizedDescription)
            throw error
        }
    }

    // MARK: - Scheduler & Cron Runner

    func startSchedulerIfNeeded(catchUpGraceSeconds: TimeInterval = 15) {
        guard !schedulerStarted else { return }
        schedulerStarted = true

        NotificationCenter.default.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.evaluateWakeOrStartup(graceSeconds: 2)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .voizSyncLocalWrite)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleLocalLibraryWrite()
            }
            .store(in: &cancellables)

        reschedule()
        evaluateWakeOrStartup(graceSeconds: catchUpGraceSeconds)
    }

    func reschedule() {
        schedulerTask?.cancel()
        schedulerTask = nil

        guard configuration.isEnabled, configuration.schedule.mode != .manual else {
            nextScheduledRunAt = nil
            return
        }

        let currentNow = now()
        let lastAnchor = configuration.lastScheduledRunAt ?? configuration.lastSuccessfulBackupAt
        guard let nextDate = BackupCronExpression.nextRunDate(
            for: configuration.schedule,
            after: currentNow,
            lastRunAt: lastAnchor
        ) else {
            nextScheduledRunAt = nil
            return
        }

        nextScheduledRunAt = nextDate
        let trigger: CloudBackupTrigger = configuration.schedule.mode == .cron ? .cron : .scheduled

        schedulerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let remaining = nextDate.timeIntervalSince(self.now())
                if remaining <= 0 { break }
                let slice = min(60.0, remaining)
                do { try await self.sleep(slice) } catch { return }
            }
            guard !Task.isCancelled else { return }
            _ = await self.runBackup(trigger: trigger)
        }
    }

    private func evaluateWakeOrStartup(graceSeconds: TimeInterval) {
        catchUpTask?.cancel()
        guard configuration.isEnabled,
              configuration.schedule.mode != .manual,
              configuration.schedule.catchUpMissedRuns else {
            return
        }
        guard let lastRun = configuration.lastScheduledRunAt ?? configuration.lastSuccessfulBackupAt else {
            return
        }
        let currentNow = now()
        guard let missedDue = BackupCronExpression.nextRunDate(
            for: configuration.schedule,
            after: lastRun,
            lastRunAt: lastRun
        ), missedDue <= currentNow else {
            reschedule()
            return
        }

        catchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await self.sleep(graceSeconds) } catch { return }
            guard !Task.isCancelled, self.configuration.isEnabled else { return }
            _ = await self.runBackup(trigger: .catchUp)
        }
    }

    private func handleLocalLibraryWrite() {
        guard configuration.isEnabled, configuration.schedule.syncOnLocalChanges else { return }
        debounceTask?.cancel()
        let delay = TimeInterval(configuration.schedule.clampedChangeDebounceSeconds)
        debounceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await self.sleep(delay) } catch { return }
            guard !Task.isCancelled, self.configuration.isEnabled, self.configuration.schedule.syncOnLocalChanges else {
                return
            }
            _ = await self.runBackup(trigger: .onChange)
        }
    }

    // MARK: - Provider Factory & Helpers

    func makeStore(
        for provider: CloudBackupProviderKind,
        configuration: CloudBackupConfiguration,
        credentials: CloudBackupCredentialsRecord
    ) throws -> any CloudBackupObjectStore {
        if let storeFactory {
            return try storeFactory(provider, configuration, credentials)
        }

        switch provider {
        case .awsS3:
            return try S3CompatibleBackupProvider.awsS3(
                config: configuration.awsS3,
                credentials: credentials,
                httpClient: httpClient
            )
        case .cloudflareR2:
            return try S3CompatibleBackupProvider.cloudflareR2(
                config: configuration.cloudflareR2,
                credentials: credentials,
                httpClient: httpClient
            )
        case .dropbox:
            let appKey = configuration.dropbox.appKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let refreshToken = credentials.dropboxRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let refreshClosure: (@Sendable () async throws -> CloudBackupOAuthTokens)? = (!appKey.isEmpty && !refreshToken.isEmpty) ? { [weak self] in
                guard let self else { throw CloudBackupError.authenticationFailed(.dropbox) }
                let tokens = try await CloudBackupOAuthHelper.refreshDropboxToken(
                    refreshToken: refreshToken,
                    appKey: appKey,
                    httpClient: self.httpClient
                )
                let updated = await MainActor.run { () -> CloudBackupCredentialsRecord in
                    var copy = self.credentials
                    copy.dropboxAccessToken = tokens.accessToken
                    if let newRefresh = tokens.refreshToken, !newRefresh.isEmpty {
                        copy.dropboxRefreshToken = newRefresh
                    }
                    copy.dropboxExpiresAt = tokens.expiresAt
                    return copy
                }
                _ = await self.saveCredentials(updated)
                return tokens
            } : nil
            return try DropboxBackupProvider(
                config: configuration.dropbox,
                credentials: credentials,
                httpClient: httpClient,
                onTokenRefresh: refreshClosure
            )
        case .googleDrive:
            let clientID = configuration.googleDrive.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let clientSecret = credentials.googleDriveClientSecret
            let refreshToken = credentials.googleDriveRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let refreshClosure: (@Sendable () async throws -> CloudBackupOAuthTokens)? = (!clientID.isEmpty && !refreshToken.isEmpty) ? { [weak self] in
                guard let self else { throw CloudBackupError.authenticationFailed(.googleDrive) }
                let tokens = try await CloudBackupOAuthHelper.refreshGoogleToken(
                    refreshToken: refreshToken,
                    clientID: clientID,
                    clientSecret: clientSecret,
                    httpClient: self.httpClient
                )
                let updated = await MainActor.run { () -> CloudBackupCredentialsRecord in
                    var copy = self.credentials
                    copy.googleDriveAccessToken = tokens.accessToken
                    if let newRefresh = tokens.refreshToken, !newRefresh.isEmpty {
                        copy.googleDriveRefreshToken = newRefresh
                    }
                    copy.googleDriveExpiresAt = tokens.expiresAt
                    return copy
                }
                _ = await self.saveCredentials(updated)
                return tokens
            } : nil
            return try GoogleDriveBackupProvider(
                config: configuration.googleDrive,
                credentials: credentials,
                httpClient: httpClient,
                onTokenRefresh: refreshClosure
            )
        }
    }

    private func fetchRemoteIndex(from store: any CloudBackupObjectStore) async throws -> CloudBackupRemoteIndex? {
        do {
            let data = try await store.downloadData(from: "snapshots/index.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(CloudBackupRemoteIndex.self, from: data)
            guard decoded.schemaVersion == CloudBackupRemoteIndex.currentSchemaVersion else {
                throw CloudBackupError.invalidManifest
            }
            return decoded
        } catch CloudBackupError.objectNotFound {
            return nil
        }
    }

    private func pruneSnapshotsSafely(
        pruned: [CloudBackupRemoteSnapshotSummary],
        retained: [CloudBackupRemoteSnapshotSummary],
        currentManifest: CloudBackupManifest,
        remoteBlobs: [CloudBackupRemoteObject],
        store: any CloudBackupObjectStore
    ) async {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var retainedBlobKeys = Set(currentManifest.entries.map(\.blobKey))
        for item in retained where item.snapshotID != currentManifest.snapshotID {
            guard let data = try? await store.downloadData(from: item.manifestKey),
                  let manifest = try? decoder.decode(CloudBackupManifest.self, from: data) else {
                // If any retained manifest cannot be read, abort blob GC so we never delete live blobs.
                return
            }
            for entry in manifest.entries {
                retainedBlobKeys.insert(entry.blobKey)
            }
        }

        for old in pruned {
            try? await store.deleteObject(key: old.manifestKey)
        }

        for remote in remoteBlobs where !retainedBlobKeys.contains(remote.key) {
            try? await store.deleteObject(key: remote.key)
        }
    }

    private func runCredentialWork<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            credentialQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
