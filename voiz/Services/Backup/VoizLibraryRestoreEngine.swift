import Foundation

enum VoizLibraryRestoreEngine {
    private struct WorkspacePayload: Codable {
        var recipes: [MeetingAIRecipe]
        var preparations: [String: MeetingPreparation]
        var scheduledDrafts: [String: ScheduledMeetingDraft]
        var assistantAnswers: [String: MeetingWorkspaceAnswer]
    }

    @MainActor
    static func restore(
        snapshotID: String,
        from store: any CloudBackupObjectStore,
        options: CloudBackupRestoreOptions,
        runtime: LocalLibraryRuntime = .shared,
        defaults: UserDefaults = .standard,
        bundleIdentifier: String = AppEnvironment.current.bundleIdentifier,
        hasActiveWork: @MainActor () -> Bool = { VoizWorkTracker.shared.hasActiveWork },
        applyProfile: (@MainActor (VoizUserProfile) throws -> Void)? = nil,
        progress: (@MainActor (CloudBackupProgress) -> Void)? = nil
    ) async throws -> CloudBackupRestoreReport {
        try Task.checkCancellation()
        guard !hasActiveWork() else {
            throw CloudBackupError.activeWorkInProgress
        }

        let workActivity = VoizWorkTracker.shared.beginActivity()
        defer { workActivity.finish() }

        let manifestKey = "snapshots/\(snapshotID)/manifest.json"
        let manifestData = try await store.downloadData(from: manifestKey)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: CloudBackupManifest
        do {
            manifest = try decoder.decode(CloudBackupManifest.self, from: manifestData)
        } catch {
            throw CloudBackupError.invalidManifest
        }

        try validateManifest(manifest)

        let entriesToDownload = manifest.entries.filter { entry in
            !entry.isAudio || options.restoreAudioIfAvailable
        }

        let fm = FileManager.default
        let restoreRoot = fm.temporaryDirectory
            .appendingPathComponent("voiz-restore-" + UUID().uuidString, isDirectory: true)
        let blobsDir = restoreRoot.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: restoreRoot) }

        let totalBytes = entriesToDownload.reduce(Int64(0)) { $0 + $1.byteSize }
        var completedBytes: Int64 = 0
        var downloadedByLogicalPath: [String: URL] = [:]

        for (index, entry) in entriesToDownload.enumerated() {
            try Task.checkCancellation()
            guard !hasActiveWork() || workActivityActiveOnlyCheck(hasActiveWork: hasActiveWork) else {
                throw CloudBackupError.activeWorkInProgress
            }

            let safePath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            let localFile = blobsDir.appendingPathComponent(safePath)
            try fm.createDirectory(at: localFile.deletingLastPathComponent(), withIntermediateDirectories: true)

            progress?(CloudBackupProgress(
                phaseDescription: String(localized: "Baixando e verificando arquivos…"),
                completedUnits: index,
                totalUnits: entriesToDownload.count,
                completedBytes: completedBytes,
                totalBytes: totalBytes
            ))

            try await store.downloadFile(from: entry.blobKey, to: localFile, progress: nil)

            let verified = try CloudBackupHashing.sha256(fileURL: localFile)
            guard verified.sha256 == entry.sha256, verified.byteSize == entry.byteSize else {
                throw CloudBackupError.integrityMismatch(path: safePath)
            }

            downloadedByLogicalPath[safePath] = localFile
            completedBytes += entry.byteSize
            progress?(CloudBackupProgress(
                phaseDescription: String(localized: "Verificando integridade…"),
                completedUnits: index + 1,
                totalUnits: entriesToDownload.count,
                completedBytes: completedBytes,
                totalBytes: totalBytes
            ))
        }

        try Task.checkCancellation()

        var report: CloudBackupRestoreReport

        switch options.destination {
        case .newLocalLibrary:
            let newID = UUID()
            let stagedTree = restoreRoot.appendingPathComponent("staged-library", isDirectory: true)
            try fm.createDirectory(at: stagedTree, withIntermediateDirectories: true)
            let counts = try populateNewLibraryTree(
                at: stagedTree,
                libraryID: newID,
                manifest: manifest,
                files: downloadedByLogicalPath,
                bundleIdentifier: bundleIdentifier
            )

            // Verify persistence and indexing in temp staging before committing to registry.
            do {
                let verifyContext = SyncLibraryContext(
                    libraryID: newID,
                    ownerAccountID: nil,
                    collectionGeneration: nil,
                    rootURL: stagedTree,
                    journal: nil,
                    localOnly: true
                )
                let verifyPersistence = try SyncLibraryPersistence(context: verifyContext)
                try verifyPersistence.prepareLocalLibrary()
            }

            let created = try runtime.createRestoredLocalLibrary(id: newID, bypassingTracker: true) { targetRoot in
                try self.copyDirectoryContents(from: stagedTree, to: targetRoot)
                // Remove marker written with staged root so `reloadAfterRestore` validates cleanly on targetRoot.
                let marker = targetRoot.appendingPathComponent("Local/library-v1.json")
                if fm.fileExists(atPath: marker.path) {
                    try fm.removeItem(at: marker)
                }
            }
            try runtime.reloadAfterRestore(selectingLibraryID: created.libraryID, bypassingTracker: true)

            report = CloudBackupRestoreReport(
                snapshotID: manifest.snapshotID,
                destination: .newLocalLibrary,
                targetLibraryID: created.libraryID,
                meetingsRestored: counts.meetings,
                foldersRestored: counts.folders,
                dictationsRestored: counts.dictations,
                translationsRestored: counts.translations,
                chatsRestored: counts.chats,
                templatesRestored: 0,
                workspaceRestored: counts.workspace,
                audioFilesRestored: counts.audioFiles,
                syncEntitiesRestored: counts.syncEntities,
                conflictsRestored: counts.conflicts,
                safetyCopyPath: nil
            )

        case .mergeCurrentLibrary:
            guard let context = runtime.context, let persistence = runtime.persistence else {
                throw CloudBackupError.libraryUnavailable
            }
            let counts = try mergeIntoCurrentLibrary(
                context: context,
                persistence: persistence,
                manifest: manifest,
                files: downloadedByLogicalPath,
                bundleIdentifier: bundleIdentifier
            )
            try runtime.reloadAfterRestore(selectingLibraryID: nil, bypassingTracker: true)
            report = CloudBackupRestoreReport(
                snapshotID: manifest.snapshotID,
                destination: .mergeCurrentLibrary,
                targetLibraryID: context.libraryID,
                meetingsRestored: counts.meetings,
                foldersRestored: counts.folders,
                dictationsRestored: counts.dictations,
                translationsRestored: counts.translations,
                chatsRestored: counts.chats,
                templatesRestored: 0,
                workspaceRestored: counts.workspace,
                audioFilesRestored: counts.audioFiles,
                syncEntitiesRestored: counts.syncEntities,
                conflictsRestored: counts.conflicts,
                safetyCopyPath: nil
            )

        case .replaceCurrentLibrary:
            guard let context = runtime.context, let persistence = runtime.persistence else {
                throw CloudBackupError.libraryUnavailable
            }
            let safetyURL = try createPreRestoreSafetyCopy(
                context: context,
                persistence: persistence,
                bundleIdentifier: bundleIdentifier
            )
            do {
                let counts = try replaceCurrentLibrary(
                    context: context,
                    persistence: persistence,
                    manifest: manifest,
                    files: downloadedByLogicalPath,
                    bundleIdentifier: bundleIdentifier
                )
                try runtime.reloadAfterRestore(selectingLibraryID: nil, bypassingTracker: true)
                report = CloudBackupRestoreReport(
                    snapshotID: manifest.snapshotID,
                    destination: .replaceCurrentLibrary,
                    targetLibraryID: context.libraryID,
                    meetingsRestored: counts.meetings,
                    foldersRestored: counts.folders,
                    dictationsRestored: counts.dictations,
                    translationsRestored: counts.translations,
                    chatsRestored: counts.chats,
                    templatesRestored: 0,
                    workspaceRestored: counts.workspace,
                    audioFilesRestored: counts.audioFiles,
                    syncEntitiesRestored: counts.syncEntities,
                    conflictsRestored: counts.conflicts,
                    safetyCopyPath: safetyURL.path
                )
            } catch {
                try? restoreFromSafetyCopy(safetyURL: safetyURL, context: context, bundleIdentifier: bundleIdentifier)
                throw CloudBackupError.restoreFailed(error.localizedDescription)
            }
        }

        // Apply optional global metadata (never touching Keychain API keys or backup credentials)
        if options.restoreTemplatesAndPreferences {
            if let templatesURL = downloadedByLogicalPath["metadata/templates.json"],
               let data = try? Data(contentsOf: templatesURL),
               let templates = try? JSONDecoder().decode([MeetingTemplate].self, from: data),
               !templates.isEmpty {
                defaults.set(data, forKey: "voiz.meeting.templates")
                report.templatesRestored = templates.count
            }

            if let prefsURL = downloadedByLogicalPath["metadata/preferences.json"],
               let data = try? Data(contentsOf: prefsURL),
               let restoredPrefs = try? JSONDecoder().decode(AppSettings.self, from: data) {
                let settingsStore = SettingsStore(defaults: defaults)
                _ = settingsStore.save(restoredPrefs)
                NotificationCenter.default.post(name: Notification.Name("SettingsChanged"), object: nil)
            }

            if let modelChoiceURL = downloadedByLogicalPath["metadata/chat-model-choice.json"],
               let data = try? Data(contentsOf: modelChoiceURL),
               (try? JSONDecoder().decode(AppSettings.ModelChoice.self, from: data)) != nil {
                defaults.set(data, forKey: "chatModelChoice")
            }
        }

        if options.restoreProfile,
           let profileURL = downloadedByLogicalPath["metadata/profile.json"],
           let data = try? Data(contentsOf: profileURL) {
            let isoDecoder = JSONDecoder()
            isoDecoder.dateDecodingStrategy = .iso8601
            if let restoredProfile = try? isoDecoder.decode(VoizUserProfile.self, from: data) {
                if let applyProfile {
                    try applyProfile(restoredProfile)
                } else if defaults === UserDefaults.standard {
                    try UserProfileStore.shared.applyRestoredProfile(restoredProfile)
                } else {
                    try UserProfileStore(defaults: defaults).applyRestoredProfile(restoredProfile)
                }
            }
        }

        NotificationCenter.default.post(name: .voizBackupRestored, object: report.targetLibraryID)

        progress?(CloudBackupProgress(
            phaseDescription: String(localized: "Restauração concluída"),
            completedUnits: entriesToDownload.count,
            totalUnits: entriesToDownload.count,
            completedBytes: totalBytes,
            totalBytes: totalBytes
        ))

        return report
    }

    private static func workActivityActiveOnlyCheck(hasActiveWork: @MainActor () -> Bool) -> Bool {
        // The restore engine itself holds a single VoizWorkTracker activity; external checks can still override.
        true
    }

    private static func validateManifest(_ manifest: CloudBackupManifest) throws {
        guard manifest.schemaVersion == CloudBackupManifest.currentSchemaVersion else {
            throw CloudBackupError.invalidManifest
        }
        var seenPaths = Set<String>()
        for entry in manifest.entries {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard seenPaths.insert(cleanPath).inserted else {
                throw CloudBackupError.invalidManifest
            }
            _ = try CloudBackupKeyPath.validateRelativeKey(entry.blobKey)
            try SyncIdentifier.validateHash(entry.sha256)
            guard entry.byteSize >= 0 else {
                throw CloudBackupError.invalidManifest
            }
        }
    }

    private struct AppliedCounts {
        var meetings = 0
        var folders = 0
        var dictations = 0
        var translations = 0
        var chats = 0
        var workspace = false
        var audioFiles = 0
        var syncEntities = 0
        var conflicts = 0
    }

    @MainActor
    private static func populateNewLibraryTree(
        at rootURL: URL,
        libraryID: UUID,
        manifest: CloudBackupManifest,
        files: [String: URL],
        bundleIdentifier: String
    ) throws -> AppliedCounts {
        let fm = FileManager.default
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        var counts = AppliedCounts()

        let meetingsDir = rootURL.appendingPathComponent("Meetings", isDirectory: true)
        let dictationAudioDir = rootURL.appendingPathComponent("DictationAudio", isDirectory: true)
        let chatURL = rootURL.appendingPathComponent("Chat/sessions.json")
        let historyURL = rootURL.appendingPathComponent("History/text-history.sqlite")
        let workspaceURL = rootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("MeetingWorkspace/workspace-v2.json")
        let indexURL = rootURL.appendingPathComponent("Sync/local-index.sqlite")

        try fm.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dictationAudioDir, withIntermediateDirectories: true)

        for entry in manifest.entries {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard let sourceURL = files[cleanPath] else { continue }

            switch entry.category {
            case .meeting:
                let raw = try Data(contentsOf: sourceURL)
                let session = try isoDecoder.decode(MeetingSession.self, from: raw)
                let dest = meetingsDir.appendingPathComponent(session.id.uuidString, isDirectory: true)
                    .appendingPathComponent("session.json")
                try DurableLocalFile.write(raw, to: dest)
                counts.meetings += 1

            case .meetingAudio:
                let parts = cleanPath.split(separator: "/").map(String.init)
                guard parts.count == 3 else { throw CloudBackupError.invalidManifest }
                let sessionID = parts[1]
                let fileName = parts[2]
                let dest = meetingsDir.appendingPathComponent(sessionID, isDirectory: true)
                    .appendingPathComponent(fileName)
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1

            case .folders:
                let raw = try Data(contentsOf: sourceURL)
                let folders = try isoDecoder.decode([MeetingFolder].self, from: raw)
                try DurableLocalFile.write(raw, to: meetingsDir.appendingPathComponent("folders.json"))
                counts.folders = folders.count

            case .dictations:
                let raw = try Data(contentsOf: sourceURL)
                let records = try isoDecoder.decode([BackupHistoryRecord<TranscriptionEntry>].self, from: raw)
                let archive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: historyURL, kind: "dictation")
                for record in records {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                }
                counts.dictations = records.filter { !$0.hidden }.count

            case .translations:
                let raw = try Data(contentsOf: sourceURL)
                let records = try isoDecoder.decode([BackupHistoryRecord<TranslationEntry>].self, from: raw)
                let archive = try TextHistoryArchive<TranslationEntry>(databaseURL: historyURL, kind: "translation")
                for record in records {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                }
                counts.translations = records.filter { !$0.hidden }.count

            case .dictationAudio:
                let fileName = URL(fileURLWithPath: cleanPath).lastPathComponent
                let dest = dictationAudioDir.appendingPathComponent(fileName)
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1

            case .chats:
                let raw = try Data(contentsOf: sourceURL)
                let chats = try isoDecoder.decode([ChatSession].self, from: raw)
                try DurableLocalFile.write(raw, to: chatURL)
                counts.chats = chats.count

            case .workspace:
                let raw = try Data(contentsOf: sourceURL)
                _ = try JSONDecoder().decode(WorkspacePayload.self, from: raw)
                try DurableLocalFile.write(raw, to: workspaceURL)
                counts.workspace = true

            case .syncIndex:
                let raw = try Data(contentsOf: sourceURL)
                let syncState = try isoDecoder.decode(BackupSyncIndexState.self, from: raw)
                let index = try SyncLocalDocumentStore(url: indexURL)
                try index.importBackupState(syncState, replaceExisting: true)
                counts.syncEntities = syncState.entities.count
                counts.conflicts = syncState.conflicts.count

            case .templates, .profile, .preferences, .chatModelChoice:
                break
            }
        }

        _ = libraryID
        return counts
    }

    @MainActor
    private static func mergeIntoCurrentLibrary(
        context: SyncLibraryContext,
        persistence: SyncLibraryPersistence,
        manifest: CloudBackupManifest,
        files: [String: URL],
        bundleIdentifier: String
    ) throws -> AppliedCounts {
        let fm = FileManager.default
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let isoEncoder = JSONEncoder()
        isoEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        isoEncoder.dateEncodingStrategy = .iso8601
        var counts = AppliedCounts()

        // 1. Meetings & audio
        for entry in manifest.entries where entry.category == .meeting {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard let sourceURL = files[cleanPath] else { continue }
            let raw = try Data(contentsOf: sourceURL)
            var restoredMeeting = try isoDecoder.decode(MeetingSession.self, from: raw)
            let sessionDir = persistence.meetingsURL.appendingPathComponent(restoredMeeting.id.uuidString, isDirectory: true)
            let targetSessionURL = sessionDir.appendingPathComponent("session.json")

            if fm.fileExists(atPath: targetSessionURL.path),
               let existingData = try? Data(contentsOf: targetSessionURL),
               let existingMeeting = try? isoDecoder.decode(MeetingSession.self, from: existingData) {
                // Preserve local audio references if they exist on disk.
                for (source, name) in existingMeeting.audioFiles where restoredMeeting.audioFiles[source] == nil {
                    restoredMeeting.audioFiles[source] = name
                }
                if restoredMeeting.cleanMicFile == nil, let cleanMic = existingMeeting.cleanMicFile {
                    restoredMeeting.cleanMicFile = cleanMic
                }
                let shouldReplace = restoredMeeting.turns.count >= existingMeeting.turns.count
                    && (restoredMeeting.endedAt ?? restoredMeeting.startedAt) >= (existingMeeting.endedAt ?? existingMeeting.startedAt)
                if shouldReplace {
                    try DurableLocalFile.write(try isoEncoder.encode(restoredMeeting), to: targetSessionURL)
                    counts.meetings += 1
                }
            } else {
                try DurableLocalFile.write(raw, to: targetSessionURL)
                counts.meetings += 1
            }
        }

        for entry in manifest.entries where entry.category == .meetingAudio {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard let sourceURL = files[cleanPath] else { continue }
            let parts = cleanPath.split(separator: "/").map(String.init)
            guard parts.count == 3 else { throw CloudBackupError.invalidManifest }
            let dest = persistence.meetingsURL.appendingPathComponent(parts[1], isDirectory: true)
                .appendingPathComponent(parts[2])
            if !fm.fileExists(atPath: dest.path) {
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1
            }
        }

        // 2. Folders
        if let foldersURL = files["meetings/folders.json"] {
            let restoredFolders = try isoDecoder.decode([MeetingFolder].self, from: Data(contentsOf: foldersURL))
            let targetURL = persistence.meetingsURL.appendingPathComponent("folders.json")
            var merged = ((try? Data(contentsOf: targetURL)).flatMap { try? isoDecoder.decode([MeetingFolder].self, from: $0) }) ?? []
            let existingIDs = Set(merged.map(\.id))
            for folder in restoredFolders where !existingIDs.contains(folder.id) {
                merged.append(folder)
                counts.folders += 1
            }
            try DurableLocalFile.write(try isoEncoder.encode(merged), to: targetURL)
        }

        // 3. Dictations & translations
        if let dictationsURL = files["history/dictations.json"] {
            let records = try isoDecoder.decode([BackupHistoryRecord<TranscriptionEntry>].self, from: Data(contentsOf: dictationsURL))
            let archive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: persistence.historyURL, kind: "dictation")
            for record in records {
                if try archive.entry(id: record.id) == nil {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                    counts.dictations += 1
                }
            }
        }

        if let translationsURL = files["history/translations.json"] {
            let records = try isoDecoder.decode([BackupHistoryRecord<TranslationEntry>].self, from: Data(contentsOf: translationsURL))
            let archive = try TextHistoryArchive<TranslationEntry>(databaseURL: persistence.historyURL, kind: "translation")
            for record in records {
                if try archive.entry(id: record.id) == nil {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                    counts.translations += 1
                }
            }
        }

        // 4. Dictation audio (additive only)
        let dictationAudioDir = context.rootURL.appendingPathComponent("DictationAudio", isDirectory: true)
        try fm.createDirectory(at: dictationAudioDir, withIntermediateDirectories: true)
        for entry in manifest.entries where entry.category == .dictationAudio {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard let sourceURL = files[cleanPath] else { continue }
            let dest = dictationAudioDir.appendingPathComponent(URL(fileURLWithPath: cleanPath).lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1
            }
        }

        // 5. Chats
        if let chatURL = files["chat/sessions.json"] {
            let restoredChats = try isoDecoder.decode([ChatSession].self, from: Data(contentsOf: chatURL))
            var merged = ((try? Data(contentsOf: persistence.chatURL)).flatMap { try? isoDecoder.decode([ChatSession].self, from: $0) }) ?? []
            for chat in restoredChats {
                if let idx = merged.firstIndex(where: { $0.id == chat.id }) {
                    if chat.messages.count > merged[idx].messages.count || chat.updatedAt > merged[idx].updatedAt {
                        merged[idx] = chat
                        counts.chats += 1
                    }
                } else {
                    merged.append(chat)
                    counts.chats += 1
                }
            }
            try DurableLocalFile.write(try isoEncoder.encode(merged), to: persistence.chatURL)
        }

        // 6. Workspace
        if let workspaceSource = files["workspace/workspace-v2.json"] {
            let restored = try JSONDecoder().decode(WorkspacePayload.self, from: Data(contentsOf: workspaceSource))
            let targetURL = context.rootURL
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
                .appendingPathComponent("MeetingWorkspace/workspace-v2.json")
            var current = ((try? Data(contentsOf: targetURL)).flatMap { try? JSONDecoder().decode(WorkspacePayload.self, from: $0) })
                ?? WorkspacePayload(recipes: MeetingAIRecipe.defaults, preparations: [:], scheduledDrafts: [:], assistantAnswers: [:])
            let existingCommands = Set(current.recipes.map(\.command))
            for recipe in restored.recipes where !existingCommands.contains(recipe.command) {
                current.recipes.append(recipe)
            }
            for (k, v) in restored.preparations where current.preparations[k] == nil {
                current.preparations[k] = v
            }
            for (k, v) in restored.scheduledDrafts where current.scheduledDrafts[k] == nil {
                current.scheduledDrafts[k] = v
            }
            for (k, v) in restored.assistantAnswers where current.assistantAnswers[k] == nil {
                current.assistantAnswers[k] = v
            }
            try DurableLocalFile.write(try JSONEncoder().encode(current), to: targetURL)
            counts.workspace = true
        }

        // 7. Sync index (merge without erasing local state)
        if let syncURL = files["index/sync-state.json"] {
            let restoredState = try isoDecoder.decode(BackupSyncIndexState.self, from: Data(contentsOf: syncURL))
            let currentState = try persistence.index.exportBackupState()
            let existingEntityKeys = Set(currentState.entities.map(\.entityKey))
            let existingTombstoneKeys = Set(currentState.tombstones.map(\.entityKey))
            let filtered = BackupSyncIndexState(
                schemaVersion: 1,
                entities: restoredState.entities.filter { !existingEntityKeys.contains($0.entityKey) },
                tombstones: restoredState.tombstones.filter { !existingTombstoneKeys.contains($0.entityKey) && !existingEntityKeys.contains($0.entityKey) },
                conflicts: restoredState.conflicts,
                localTrashChildren: restoredState.localTrashChildren
            )
            try persistence.index.importBackupState(filtered, replaceExisting: false)
            counts.syncEntities = filtered.entities.count
            counts.conflicts = filtered.conflicts.count
        }

        return counts
    }

    @MainActor
    private static func replaceCurrentLibrary(
        context: SyncLibraryContext,
        persistence: SyncLibraryPersistence,
        manifest: CloudBackupManifest,
        files: [String: URL],
        bundleIdentifier: String
    ) throws -> AppliedCounts {
        let fm = FileManager.default
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        var counts = AppliedCounts()

        // Preserve existing local `.caf` audio files when restoring a `.textOnly` snapshot.
        let preservedMeetingIDsWithAudio: Set<String>
        if fm.fileExists(atPath: persistence.meetingsURL.path) {
            let dirs = (try? fm.contentsOfDirectory(at: persistence.meetingsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            var keepIDs = Set<String>()
            for dir in dirs {
                guard UUID(uuidString: dir.lastPathComponent) != nil else { continue }
                let sessionFile = dir.appendingPathComponent("session.json")
                if fm.fileExists(atPath: sessionFile.path) {
                    try? fm.removeItem(at: sessionFile)
                }
                let remaining = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                if remaining.contains(where: { $0.pathExtension.lowercased() == "caf" }) {
                    keepIDs.insert(dir.lastPathComponent)
                } else {
                    try? fm.removeItem(at: dir)
                }
            }
            preservedMeetingIDsWithAudio = keepIDs
        } else {
            preservedMeetingIDsWithAudio = []
        }
        _ = preservedMeetingIDsWithAudio

        let foldersURL = persistence.meetingsURL.appendingPathComponent("folders.json")
        if fm.fileExists(atPath: foldersURL.path) { try? fm.removeItem(at: foldersURL) }
        if fm.fileExists(atPath: persistence.chatURL.path) { try? fm.removeItem(at: persistence.chatURL) }

        if fm.fileExists(atPath: persistence.historyURL.path) {
            let dArchive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: persistence.historyURL, kind: "dictation")
            for rec in try dArchive.allRecordsIncludingHidden() { try dArchive.remove(id: rec.entry.id) }
            let tArchive = try TextHistoryArchive<TranslationEntry>(databaseURL: persistence.historyURL, kind: "translation")
            for rec in try tArchive.allRecordsIncludingHidden() { try tArchive.remove(id: rec.entry.id) }
        }

        let workspaceURL = context.rootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("MeetingWorkspace/workspace-v2.json")

        for entry in manifest.entries {
            let cleanPath = try CloudBackupKeyPath.validateRelativeKey(entry.logicalPath)
            guard let sourceURL = files[cleanPath] else { continue }

            switch entry.category {
            case .meeting:
                let raw = try Data(contentsOf: sourceURL)
                let session = try isoDecoder.decode(MeetingSession.self, from: raw)
                let dest = persistence.meetingsURL.appendingPathComponent(session.id.uuidString, isDirectory: true)
                    .appendingPathComponent("session.json")
                try DurableLocalFile.write(raw, to: dest)
                counts.meetings += 1

            case .meetingAudio:
                let parts = cleanPath.split(separator: "/").map(String.init)
                guard parts.count == 3 else { throw CloudBackupError.invalidManifest }
                let dest = persistence.meetingsURL.appendingPathComponent(parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1

            case .folders:
                let raw = try Data(contentsOf: sourceURL)
                let folders = try isoDecoder.decode([MeetingFolder].self, from: raw)
                try DurableLocalFile.write(raw, to: foldersURL)
                counts.folders = folders.count

            case .dictations:
                let raw = try Data(contentsOf: sourceURL)
                let records = try isoDecoder.decode([BackupHistoryRecord<TranscriptionEntry>].self, from: raw)
                let archive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: persistence.historyURL, kind: "dictation")
                for record in records {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                }
                counts.dictations = records.filter { !$0.hidden }.count

            case .translations:
                let raw = try Data(contentsOf: sourceURL)
                let records = try isoDecoder.decode([BackupHistoryRecord<TranslationEntry>].self, from: raw)
                let archive = try TextHistoryArchive<TranslationEntry>(databaseURL: persistence.historyURL, kind: "translation")
                for record in records {
                    try archive.restoreRecord(record.entry, timestampMs: record.timestampMs, hidden: record.hidden)
                }
                counts.translations = records.filter { !$0.hidden }.count

            case .dictationAudio:
                let audioDir = context.rootURL.appendingPathComponent("DictationAudio", isDirectory: true)
                try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                let dest = audioDir.appendingPathComponent(URL(fileURLWithPath: cleanPath).lastPathComponent)
                try copyVerifiedFile(from: sourceURL, to: dest)
                counts.audioFiles += 1

            case .chats:
                let raw = try Data(contentsOf: sourceURL)
                let chats = try isoDecoder.decode([ChatSession].self, from: raw)
                try DurableLocalFile.write(raw, to: persistence.chatURL)
                counts.chats = chats.count

            case .workspace:
                let raw = try Data(contentsOf: sourceURL)
                _ = try JSONDecoder().decode(WorkspacePayload.self, from: raw)
                try DurableLocalFile.write(raw, to: workspaceURL)
                counts.workspace = true

            case .syncIndex:
                let raw = try Data(contentsOf: sourceURL)
                let syncState = try isoDecoder.decode(BackupSyncIndexState.self, from: raw)
                try persistence.index.importBackupState(syncState, replaceExisting: true)
                counts.syncEntities = syncState.entities.count
                counts.conflicts = syncState.conflicts.count

            case .templates, .profile, .preferences, .chatModelChoice:
                break
            }
        }

        return counts
    }

    @MainActor
    private static func createPreRestoreSafetyCopy(
        context: SyncLibraryContext,
        persistence: SyncLibraryPersistence,
        bundleIdentifier: String
    ) throws -> URL {
        let fm = FileManager.default
        let stamp = VoizLibrarySnapshotBuilder.makeSnapshotID()
        let safetyRoot = context.rootURL
            .appendingPathComponent("PreRestoreSafety", isDirectory: true)
            .appendingPathComponent(stamp, isDirectory: true)
        try fm.createDirectory(at: safetyRoot, withIntermediateDirectories: true)

        if fm.fileExists(atPath: persistence.meetingsURL.path) {
            let destMeetings = safetyRoot.appendingPathComponent("Meetings", isDirectory: true)
            try copyTextFilesOnly(from: persistence.meetingsURL, to: destMeetings, excludingExtensions: ["caf"])
        }
        if fm.fileExists(atPath: persistence.chatURL.path) {
            try copyVerifiedFile(from: persistence.chatURL, to: safetyRoot.appendingPathComponent("Chat/sessions.json"))
        }
        if fm.fileExists(atPath: persistence.historyURL.path) {
            try copyVerifiedFile(from: persistence.historyURL, to: safetyRoot.appendingPathComponent("History/text-history.sqlite"))
        }
        let syncDB = context.rootURL.appendingPathComponent("Sync/local-index.sqlite")
        if fm.fileExists(atPath: syncDB.path) {
            try copyVerifiedFile(from: syncDB, to: safetyRoot.appendingPathComponent("Sync/local-index.sqlite"))
        }
        let syncBlobs = context.rootURL.appendingPathComponent("Sync/local-index.sqlite.blobs", isDirectory: true)
        if fm.fileExists(atPath: syncBlobs.path) {
            try copyDirectoryContents(from: syncBlobs, to: safetyRoot.appendingPathComponent("Sync/local-index.sqlite.blobs", isDirectory: true))
        }
        let workspaceURL = context.rootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("MeetingWorkspace/workspace-v2.json")
        if fm.fileExists(atPath: workspaceURL.path) {
            try copyVerifiedFile(from: workspaceURL, to: safetyRoot.appendingPathComponent("Workspace/workspace-v2.json"))
        }

        return safetyRoot
    }

    @MainActor
    private static func restoreFromSafetyCopy(
        safetyURL: URL,
        context: SyncLibraryContext,
        bundleIdentifier: String
    ) throws {
        let fm = FileManager.default
        let safetyMeetings = safetyURL.appendingPathComponent("Meetings", isDirectory: true)
        if fm.fileExists(atPath: safetyMeetings.path) {
            try copyDirectoryContents(from: safetyMeetings, to: context.rootURL.appendingPathComponent("Meetings", isDirectory: true))
        }
        let safetyChat = safetyURL.appendingPathComponent("Chat/sessions.json")
        if fm.fileExists(atPath: safetyChat.path) {
            try copyVerifiedFile(from: safetyChat, to: context.rootURL.appendingPathComponent("Chat/sessions.json"))
        }
        let safetyHistory = safetyURL.appendingPathComponent("History/text-history.sqlite")
        if fm.fileExists(atPath: safetyHistory.path) {
            try copyVerifiedFile(from: safetyHistory, to: context.rootURL.appendingPathComponent("History/text-history.sqlite"))
        }
        let safetySync = safetyURL.appendingPathComponent("Sync/local-index.sqlite")
        if fm.fileExists(atPath: safetySync.path) {
            try copyVerifiedFile(from: safetySync, to: context.rootURL.appendingPathComponent("Sync/local-index.sqlite"))
        }
        let safetySyncBlobs = safetyURL.appendingPathComponent("Sync/local-index.sqlite.blobs", isDirectory: true)
        if fm.fileExists(atPath: safetySyncBlobs.path) {
            try copyDirectoryContents(from: safetySyncBlobs, to: context.rootURL.appendingPathComponent("Sync/local-index.sqlite.blobs", isDirectory: true))
        }
        let safetyWorkspace = safetyURL.appendingPathComponent("Workspace/workspace-v2.json")
        if fm.fileExists(atPath: safetyWorkspace.path) {
            let dest = context.rootURL
                .appendingPathComponent(bundleIdentifier, isDirectory: true)
                .appendingPathComponent("MeetingWorkspace/workspace-v2.json")
            try copyVerifiedFile(from: safetyWorkspace, to: dest)
        }
    }

    private static func copyTextFilesOnly(from source: URL, to destination: URL, excludingExtensions: Set<String>) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let target = destination.appendingPathComponent(child.lastPathComponent, isDirectory: isDir)
            if isDir {
                try copyTextFilesOnly(from: child, to: target, excludingExtensions: excludingExtensions)
            } else if !excludingExtensions.contains(child.pathExtension.lowercased()) {
                try copyVerifiedFile(from: child, to: target)
            }
        }
    }

    private static func copyDirectoryContents(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let target = destination.appendingPathComponent(child.lastPathComponent, isDirectory: isDir)
            if isDir {
                try copyDirectoryContents(from: child, to: target)
            } else {
                try copyVerifiedFile(from: child, to: target)
            }
        }
    }

    private static func copyVerifiedFile(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }
}
