import Foundation

nonisolated struct StagedBackupEntry: Sendable {
    let manifestEntry: CloudBackupManifestEntry
    let localFileURL: URL
}

nonisolated struct StagedBackupSnapshot: Sendable {
    let manifest: CloudBackupManifest
    let entries: [StagedBackupEntry]
    let stagingDirectory: URL

    func cleanup() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }
}

/// Builds a read-only, content-addressed backup snapshot of a Voiz library.
/// Source files and audio remain untouched; API keys and backup tokens are never included.
enum VoizLibrarySnapshotBuilder {
    @MainActor
    static func buildSnapshot(
        context: SyncLibraryContext,
        persistence: SyncLibraryPersistence,
        contentMode: CloudBackupContentMode,
        includeTemplatesAndPreferences: Bool,
        defaults: UserDefaults = .standard,
        bundleIdentifier: String = AppEnvironment.current.bundleIdentifier,
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
        deviceLabel: String = Host.current().localizedName ?? "Mac",
        createdAt: Date = Date(),
        snapshotID: String? = nil
    ) throws -> StagedBackupSnapshot {
        let resolvedSnapshotID = snapshotID ?? makeSnapshotID(date: createdAt)
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("voiz-backup-stage-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        do {
            let isoEncoder = JSONEncoder()
            isoEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            isoEncoder.dateEncodingStrategy = .iso8601

            let isoDecoder = JSONDecoder()
            isoDecoder.dateDecodingStrategy = .iso8601

            var stagedEntries: [StagedBackupEntry] = []
            var audioReferences: [CloudBackupAudioReference] = []
            var counts = CloudBackupSummaryCounts()

            func stageBytes(
                _ data: Data,
                logicalPath: String,
                category: CloudBackupEntryCategory,
                entityID: String? = nil
            ) throws {
                let target = stagingDir.appendingPathComponent(logicalPath)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                let hash = CloudBackupHashing.sha256(data: data)
                let size = Int64(data.count)
                counts.totalBytes += size
                stagedEntries.append(StagedBackupEntry(
                    manifestEntry: CloudBackupManifestEntry(
                        logicalPath: logicalPath,
                        category: category,
                        sha256: hash,
                        byteSize: size,
                        blobKey: blobKey(forSHA256: hash),
                        isAudio: false,
                        entityID: entityID
                    ),
                    localFileURL: target
                ))
            }

            func referenceExistingAudio(
                at fileURL: URL,
                logicalPath: String,
                category: CloudBackupEntryCategory,
                entityID: String,
                fileName: String
            ) throws {
                try Task.checkCancellation()
                guard fm.fileExists(atPath: fileURL.path) else { return }
                let attrs = try fm.attributesOfItem(atPath: fileURL.path)
                let byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard byteSize > 0 else { return }

                let included = contentMode == .audioAndText
                audioReferences.append(CloudBackupAudioReference(
                    logicalPath: logicalPath,
                    category: category,
                    entityID: entityID,
                    fileName: fileName,
                    byteSize: byteSize,
                    includedInSnapshot: included
                ))

                if included {
                    let digest = try CloudBackupHashing.sha256(fileURL: fileURL)
                    counts.audioFiles += 1
                    counts.audioBytes += digest.byteSize
                    counts.totalBytes += digest.byteSize
                    stagedEntries.append(StagedBackupEntry(
                        manifestEntry: CloudBackupManifestEntry(
                            logicalPath: logicalPath,
                            category: category,
                            sha256: digest.sha256,
                            byteSize: digest.byteSize,
                            blobKey: blobKey(forSHA256: digest.sha256),
                            isAudio: true,
                            entityID: entityID
                        ),
                        localFileURL: fileURL
                    ))
                }
            }

            // 1. Meetings and meeting audio files
            let meetingsDir = persistence.meetingsURL
            if fm.fileExists(atPath: meetingsDir.path) {
                let contents = try fm.contentsOfDirectory(
                    at: meetingsDir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ).sorted { $0.lastPathComponent < $1.lastPathComponent }

                for dir in contents {
                    try Task.checkCancellation()
                    guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
                    let sessionURL = dir.appendingPathComponent("session.json")
                    guard fm.fileExists(atPath: sessionURL.path) else { continue }
                    let rawData = try Data(contentsOf: sessionURL)
                    let session = try isoDecoder.decode(MeetingSession.self, from: rawData)
                    let normalizedID = id.uuidString
                    counts.meetings += 1

                    try stageBytes(
                        rawData,
                        logicalPath: "meetings/\(normalizedID)/session.json",
                        category: .meeting,
                        entityID: normalizedID.lowercased()
                    )

                    var audioFileNames = Set<String>()
                    let dirFiles = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    for file in dirFiles where file.pathExtension.lowercased() == "caf" {
                        audioFileNames.insert(file.lastPathComponent)
                    }
                    for name in session.audioFiles.values {
                        audioFileNames.insert(name)
                    }
                    if let cleanMic = session.cleanMicFile {
                        audioFileNames.insert(cleanMic)
                    }

                    for fileName in audioFileNames.sorted() {
                        guard isSafeSingleFileName(fileName) else { continue }
                        let audioURL = dir.appendingPathComponent(fileName)
                        try referenceExistingAudio(
                            at: audioURL,
                            logicalPath: "meetings/\(normalizedID)/\(fileName)",
                            category: .meetingAudio,
                            entityID: normalizedID.lowercased(),
                            fileName: fileName
                        )
                    }
                }
            }

            // 2. Meeting folders
            let foldersURL = meetingsDir.appendingPathComponent("folders.json")
            if fm.fileExists(atPath: foldersURL.path) {
                let foldersData = try Data(contentsOf: foldersURL)
                let folders = (try? isoDecoder.decode([MeetingFolder].self, from: foldersData)) ?? []
                counts.folders = folders.count
                try stageBytes(foldersData, logicalPath: "meetings/folders.json", category: .folders)
            }

            // 3. Dictations & translations (including hidden/trashed rows for faithful restore)
            let historyURL = persistence.historyURL
            if fm.fileExists(atPath: historyURL.path) {
                let dictationArchive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: historyURL, kind: "dictation")
                let dictationRecords = try dictationArchive.allRecordsIncludingHidden().map {
                    BackupHistoryRecord(id: $0.entry.id, timestampMs: $0.timestampMs, hidden: $0.hidden, entry: $0.entry)
                }
                counts.dictations = dictationRecords.filter { !$0.hidden }.count
                let dictationsData = try isoEncoder.encode(dictationRecords)
                try stageBytes(dictationsData, logicalPath: "history/dictations.json", category: .dictations)

                let translationArchive = try TextHistoryArchive<TranslationEntry>(databaseURL: historyURL, kind: "translation")
                let translationRecords = try translationArchive.allRecordsIncludingHidden().map {
                    BackupHistoryRecord(id: $0.entry.id, timestampMs: $0.timestampMs, hidden: $0.hidden, entry: $0.entry)
                }
                counts.translations = translationRecords.filter { !$0.hidden }.count
                let translationsData = try isoEncoder.encode(translationRecords)
                try stageBytes(translationsData, logicalPath: "history/translations.json", category: .translations)
            }

            // 4. Dictation audio (.caf)
            let dictationAudioDir = context.rootURL.appendingPathComponent("DictationAudio", isDirectory: true)
            if fm.fileExists(atPath: dictationAudioDir.path) {
                let files = try fm.contentsOfDirectory(
                    at: dictationAudioDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ).sorted { $0.lastPathComponent < $1.lastPathComponent }

                for file in files where file.pathExtension.lowercased() == "caf" {
                    let fileName = file.lastPathComponent
                    guard isSafeSingleFileName(fileName) else { continue }
                    let audioID = file.deletingPathExtension().lastPathComponent
                    try referenceExistingAudio(
                        at: file,
                        logicalPath: "dictation-audio/\(fileName)",
                        category: .dictationAudio,
                        entityID: audioID.lowercased(),
                        fileName: fileName
                    )
                }
            }

            // 5. Chat sessions
            if fm.fileExists(atPath: persistence.chatURL.path) {
                let chatData = try Data(contentsOf: persistence.chatURL)
                let chats = (try? isoDecoder.decode([ChatSession].self, from: chatData)) ?? []
                counts.chats = chats.count
                try stageBytes(chatData, logicalPath: "chat/sessions.json", category: .chats)
            }

            // 6. Meeting workspace (AI recipes, preparations, scheduled drafts, assistant answers)
            let workspaceURL = context.rootURL
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
                .appendingPathComponent("MeetingWorkspace/workspace-v2.json")
            if fm.fileExists(atPath: workspaceURL.path) {
                let workspaceData = try Data(contentsOf: workspaceURL)
                if let snapshot = try? JSONDecoder().decode(BackupWorkspacePayload.self, from: workspaceData) {
                    counts.workspaceRecords = snapshot.recipes.count
                        + snapshot.preparations.count
                        + snapshot.scheduledDrafts.count
                        + snapshot.assistantAnswers.count
                }
                try stageBytes(workspaceData, logicalPath: "workspace/workspace-v2.json", category: .workspace)
            }

            // 7. Sync index state (visibility, tombstones, conflicts, local cascade children)
            let syncState = try persistence.index.exportBackupState()
            counts.trashItems = syncState.tombstones.count
            counts.conflicts = syncState.conflicts.count
            let syncStateData = try isoEncoder.encode(syncState)
            try stageBytes(syncStateData, logicalPath: "index/sync-state.json", category: .syncIndex)

            // 8. Templates, local user profile, and non-secret preferences
            if includeTemplatesAndPreferences {
                if let templatesData = defaults.data(forKey: "voiz.meeting.templates"),
                   let templates = try? JSONDecoder().decode([MeetingTemplate].self, from: templatesData) {
                    counts.templates = templates.count
                    try stageBytes(templatesData, logicalPath: "metadata/templates.json", category: .templates)
                }

                if let profileData = defaults.data(forKey: UserProfileStore.storageKey),
                   let profile = try? JSONDecoder().decode(VoizUserProfile.self, from: profileData) {
                    let encodedProfile = try isoEncoder.encode(profile)
                    try stageBytes(encodedProfile, logicalPath: "metadata/profile.json", category: .profile)
                }

                let loadedSettings = SettingsStore(defaults: defaults).load()
                let sanitizedPrefs = try sanitizedPreferencesData(from: loadedSettings)
                try stageBytes(sanitizedPrefs, logicalPath: "metadata/preferences.json", category: .preferences)

                if let modelChoiceData = defaults.data(forKey: "chatModelChoice") {
                    try stageBytes(modelChoiceData, logicalPath: "metadata/chat-model-choice.json", category: .chatModelChoice)
                }
            }

            let manifest = CloudBackupManifest(
                schemaVersion: CloudBackupManifest.currentSchemaVersion,
                snapshotID: resolvedSnapshotID,
                createdAt: createdAt,
                appVersion: appVersion,
                sourceBundleIdentifier: bundleIdentifier,
                sourceLibraryID: context.libraryID,
                deviceLabel: deviceLabel,
                contentMode: contentMode,
                counts: counts,
                entries: stagedEntries.map(\.manifestEntry),
                audioReferences: audioReferences
            )

            return StagedBackupSnapshot(
                manifest: manifest,
                entries: stagedEntries,
                stagingDirectory: stagingDir
            )
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    static func makeSnapshotID(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let prefix = formatter.string(from: date)
        let suffix = UUID().uuidString.lowercased().prefix(8)
        return "\(prefix)-\(suffix)"
    }

    private static func blobKey(forSHA256 hash: String) -> String {
        "blobs/\(hash.prefix(2))/\(hash).bin"
    }

    private static func isSafeSingleFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\") && name != "." && name != ".."
    }

    private static func sanitizedPreferencesData(from settings: AppSettings) throws -> Data {
        let encoded = try JSONEncoder().encode(settings)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw CloudBackupError.invalidManifest
        }
        for field in SettingsCredentialField.allCases {
            object.removeValue(forKey: field.rawValue)
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}

private nonisolated struct BackupWorkspacePayload: Codable {
    var recipes: [MeetingAIRecipe]
    var preparations: [String: MeetingPreparation]
    var scheduledDrafts: [String: ScheduledMeetingDraft]
    var assistantAnswers: [String: MeetingWorkspaceAnswer]
}
