import Foundation
import Testing

private nonisolated final class InMemoryBackupObjectStore: CloudBackupObjectStore, @unchecked Sendable {
    let providerKind: CloudBackupProviderKind
    private let lock = NSLock()
    private var objects: [String: Data] = [:]

    init(providerKind: CloudBackupProviderKind = .awsS3) {
        self.providerKind = providerKind
    }

    func allKeys() -> [String] {
        lock.withLock { objects.keys.sorted() }
    }

    func allData() -> [Data] {
        lock.withLock { Array(objects.values) }
    }

    func corruptObject(at key: String) {
        lock.withLock {
            guard var data = objects[key], !data.isEmpty else { return }
            data[0] ^= 0xFF
            objects[key] = data
        }
    }

    func testConnection() async throws -> CloudBackupConnectionInfo {
        CloudBackupConnectionInfo(provider: providerKind, accountDisplayName: "Synthetic", accountEmail: nil, destinationSummary: "memory://test")
    }

    func objectExists(key: String) async throws -> Bool {
        lock.withLock { objects[key] != nil }
    }

    func listKeys(prefix: String) async throws -> [CloudBackupRemoteObject] {
        lock.withLock {
            objects.keys.sorted().filter { prefix.isEmpty || $0.hasPrefix(prefix) }.map {
                CloudBackupRemoteObject(key: $0, size: Int64(objects[$0]!.count), modifiedAt: Date())
            }
        }
    }

    func uploadData(_ data: Data, to key: String, contentType: String) async throws {
        lock.withLock { objects[key] = data }
    }

    func uploadFile(at fileURL: URL, to key: String, contentType: String, progress: (@Sendable (Int64) -> Void)?) async throws {
        let data = try Data(contentsOf: fileURL)
        lock.withLock { objects[key] = data }
        progress?(Int64(data.count))
    }

    func downloadData(from key: String) async throws -> Data {
        guard let data = lock.withLock({ objects[key] }) else {
            throw CloudBackupError.objectNotFound(key)
        }
        return data
    }

    func downloadFile(from key: String, to destinationURL: URL, progress: (@Sendable (Int64) -> Void)?) async throws {
        guard let data = lock.withLock({ objects[key] }) else {
            throw CloudBackupError.objectNotFound(key)
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destinationURL, options: .atomic)
        progress?(Int64(data.count))
    }

    func deleteObject(key: String) async throws {
        lock.withLock { _ = objects.removeValue(forKey: key) }
    }
}

@MainActor
@Suite("CloudBackupSnapshotRestore — backup completo (áudio+texto / só texto) e restore")
struct CloudBackupSnapshotRestoreTests {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiz-backup-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDefaults(suiteName: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("Roundtrip Áudio + Texto para nova biblioteca restaura 100% dos dados sem vazar chaves de API")
    func fullAudioAndTextRoundtripToNewLibrary() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteA = "voiz.backup.test.a.\(UUID().uuidString)"
        let defaultsA = makeDefaults(suiteName: suiteA)
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        let sourceRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("src-root", isDirectory: true))
        let sourcePersistence = try #require(sourceRuntime.persistence)
        let sourceContext = try #require(sourceRuntime.context)

        // Populate folders, meetings + embeddings + chapters + summary + audio
        let folder = MeetingFolder(name: "Produto", details: "Reuniões semanais", expectedParticipants: ["Alice", "Bruno"])
        try sourcePersistence.saveFolders([folder], changed: [folder])

        let meetingID = UUID()
        let speaker1 = MeetingSpeaker(id: "S1", source: .systemAudio, name: "Alice", embedding: [0.1, 0.2, 0.3, 0.4])
        let turn1 = MeetingTurn(source: .microphone, speakerId: "microphone", speakerName: "Você", text: "Bom dia equipe", startTime: 0, endTime: 2.5, confidence: 0.95)
        let turn2 = MeetingTurn(source: .systemAudio, speakerId: "S1", speakerName: "Alice", text: "Vamos revisar a arquitetura", startTime: 2.6, endTime: 6.2, confidence: 0.91)
        let summary = MeetingSummary(
            title: "Alinhamento de Produto",
            sections: [
                .paragraph(id: "summary", title: "Resumo", text: "Revisão da arquitetura."),
                .bullets(id: "keyPoints", title: "Pontos-chave", items: ["Backup multi-provedor"]),
                .actions(id: "actions", title: "Ações", items: [
                    MeetingActionItem(text: "Validar restore completo", assignee: "Alice", dueDate: "Amanhã", done: false, followed: true)
                ])
            ]
        )
        let meeting = MeetingSession(
            id: meetingID,
            title: "Weekly Produto",
            sessionType: .meeting,
            startedAt: Date(timeIntervalSince1970: 1_780_000_000),
            endedAt: Date(timeIntervalSince1970: 1_780_001_800),
            pausedDuration: 12,
            notes: "Nota manual importante",
            includeNotesInSummary: true,
            speakers: [MeetingSpeaker(source: .microphone), speaker1],
            turns: [turn1, turn2],
            summary: summary,
            audioFiles: [.microphone: "microphone.caf", .systemAudio: "system-audio.caf"],
            templateId: "daily",
            chapters: [MeetingChapter(title: "Abertura", startTime: 0)],
            cleanMicFile: "microphone-clean.caf",
            folderId: folder.id,
            summaryModel: "GPT-6 Luna",
            summaryEffort: "medium",
            meetingMode: .quality,
            isProcessingCompleted: true,
            expectedParticipants: ["Alice"]
        )
        try sourcePersistence.saveMeeting(meeting)

        let meetingDir = sourcePersistence.meetingsURL.appendingPathComponent(meetingID.uuidString, isDirectory: true)
        let micBytes = Data("SYNTHETIC_CAF_MIC_AUDIO_01".utf8)
        let sysBytes = Data("SYNTHETIC_CAF_SYS_AUDIO_02".utf8)
        let cleanBytes = Data("SYNTHETIC_CAF_CLEAN_AUDIO_03".utf8)
        try micBytes.write(to: meetingDir.appendingPathComponent("microphone.caf"))
        try sysBytes.write(to: meetingDir.appendingPathComponent("system-audio.caf"))
        try cleanBytes.write(to: meetingDir.appendingPathComponent("microphone-clean.caf"))

        // Trashed meeting preserved in Sync index
        let trashedMeeting = MeetingSession(id: UUID(), title: "Reunião na lixeira")
        try sourcePersistence.saveMeeting(trashedMeeting)
        try sourcePersistence.trash(type: .meeting, id: trashedMeeting.id)

        // Conflict preserved in Sync index
        let conflictDoc = try SyncDTOAdapter.folder(MeetingFolder(id: folder.id, name: "Produto Conflito"))
        try sourcePersistence.index.preserveConflict(conflictDoc, cursor: 42)

        // Dictations (visible + hidden + audio)
        let dictationAudioID = UUID()
        let visibleDictation = TranscriptionEntry(
            text: "Texto ditado completo",
            language: .portuguese,
            timestamp: Date(timeIntervalSince1970: 1_780_002_000),
            duration: 5.5,
            title: "Nota rápida",
            audioID: dictationAudioID,
            rawText: "texto ditado completo",
            previousText: "texto anterior"
        )
        let hiddenDictation = TranscriptionEntry(text: "Ditado oculto na lixeira", language: .english, timestamp: Date(timeIntervalSince1970: 1_780_002_100))
        try sourcePersistence.saveDictation(visibleDictation)
        try sourcePersistence.saveDictation(hiddenDictation)
        try sourcePersistence.trash(type: .dictation, id: hiddenDictation.id)
        let dictAudioBytes = Data("SYNTHETIC_DICTATION_CAF_04".utf8)
        let dictAudioDir = sourceContext.rootURL.appendingPathComponent("DictationAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: dictAudioDir, withIntermediateDirectories: true)
        try dictAudioBytes.write(to: dictAudioDir.appendingPathComponent("\(dictationAudioID.uuidString).caf"))

        // Translations
        let translation = TranslationEntry(
            sourceText: "Hello world",
            translatedText: "Olá mundo",
            sourceLanguage: .english,
            targetLanguage: .portuguese,
            timestamp: Date(timeIntervalSince1970: 1_780_003_000),
            title: "Saudação"
        )
        try sourcePersistence.saveTranslation(translation)

        // Chats
        let chat = ChatSession(
            title: "Dúvida arquitetura",
            messages: [
                ChatMessage(role: .user, content: "Como fica o backup?"),
                ChatMessage(role: .assistant, content: "Suporta S3, R2, Dropbox e Drive.")
            ],
            createdAt: Date(timeIntervalSince1970: 1_780_004_000),
            updatedAt: Date(timeIntervalSince1970: 1_780_004_100),
            isPinned: true
        )
        try sourcePersistence.saveChats([chat], changed: [chat], removed: [])

        // Workspace
        let workspaceStore = MeetingWorkspaceStore(context: sourceContext, defaults: defaultsA)
        workspaceStore.saveRecipes([MeetingAIRecipe(command: "customcmd", title: "Custom", instruction: "Resuma tudo")])
        #expect(workspaceStore.savePreparation(MeetingPreparation(
            eventID: "evt-1",
            title: "Sync Prep",
            eventDate: Date(timeIntervalSince1970: 1_780_010_000),
            selectedSessionIDs: [meetingID],
            text: "Briefing salvo",
            generatedAt: Date(timeIntervalSince1970: 1_780_005_000)
        )))
        #expect(workspaceStore.saveScheduledDraft(ScheduledMeetingDraft(eventID: "evt-1", notes: "Pauta", messages: [], contextSessionIDs: [meetingID])))
        #expect(workspaceStore.saveAssistantAnswer(scope: "meeting:\(meetingID.uuidString)", question: "Resumo?", text: "Tudo ok."))

        // Templates, Profile, and Settings (with synthetic secret to assert stripping)
        let customTemplate = MeetingTemplate(id: "tpl-custom-1", name: "Minha Pauta", instructions: "Instruções", sections: [.init(title: "Notas", kind: .paragraph, hint: "")], isBuiltIn: false)
        defaultsA.set(try JSONEncoder().encode([customTemplate]), forKey: "voiz.meeting.templates")

        let profile = VoizUserProfile(displayName: "Usuário Teste", usagePreference: .local, onboardingVersion: 1)
        defaultsA.set(try JSONEncoder().encode(profile), forKey: UserProfileStore.storageKey)

        var settingsA = AppSettings()
        settingsA.notesLanguage = .english
        settingsA.openAIKey = "SYNTHETIC_SECRET_OPENAI_NEVER_EXPORTED"
        settingsA.geminiKey = "SYNTHETIC_SECRET_GEMINI_NEVER_EXPORTED"
        let settingsDataA = try JSONEncoder().encode(settingsA)
        defaultsA.set(settingsDataA, forKey: SettingsStore.legacyKey)

        // Run incremental backup via CloudBackupCoordinator
        let objectStore = InMemoryBackupObjectStore(providerKind: .awsS3)
        let configStore = CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg-a"))
        let coordinator = CloudBackupCoordinator(
            configStore: configStore,
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: sourceRuntime,
            defaults: defaultsA,
            hasActiveWork: { false },
            storeFactory: { _, _, _ in objectStore }
        )
        coordinator.updateConfiguration {
            $0.activeProvider = .awsS3
            $0.contentMode = .audioAndText
            $0.includeTemplatesAndPreferences = true
        }

        let firstRun = try #require(await coordinator.runBackup(trigger: .manual))
        #expect(firstRun.status == .succeeded)
        #expect(firstRun.uploadedFiles > 0)

        // Assert zero AI provider API keys leaked into any uploaded remote blob
        for blob in objectStore.allData() {
            let text = String(data: blob, encoding: .utf8) ?? ""
            #expect(!text.contains("SYNTHETIC_SECRET_OPENAI_NEVER_EXPORTED"))
            #expect(!text.contains("SYNTHETIC_SECRET_GEMINI_NEVER_EXPORTED"))
        }

        // Second identical backup must skip 100% of blobs via content-addressing
        let secondRun = try #require(await coordinator.runBackup(trigger: .manual))
        #expect(secondRun.status == .succeeded)
        #expect(secondRun.uploadedFiles == 0)
        #expect(secondRun.skippedFiles == firstRun.uploadedFiles)

        // Restore into a completely fresh target runtime & defaults
        let suiteB = "voiz.backup.test.b.\(UUID().uuidString)"
        let defaultsB = makeDefaults(suiteName: suiteB)
        defer { defaultsB.removePersistentDomain(forName: suiteB) }

        let targetRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("dest-root", isDirectory: true))
        let restoreConfigStore = CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg-b"))
        let restoreCoordinator = CloudBackupCoordinator(
            configStore: restoreConfigStore,
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: targetRuntime,
            defaults: defaultsB,
            hasActiveWork: { false },
            storeFactory: { _, _, _ in objectStore }
        )

        let snapshots = try await restoreCoordinator.listRemoteSnapshots(for: .awsS3)
        #expect(snapshots.count == 2)
        let report = try await restoreCoordinator.restore(
            snapshotID: firstRun.snapshotID!,
            from: .awsS3,
            options: CloudBackupRestoreOptions(
                destination: .newLocalLibrary,
                restoreTemplatesAndPreferences: true,
                restoreProfile: true,
                restoreAudioIfAvailable: true
            )
        )

        #expect(report.meetingsRestored == 2)
        #expect(report.foldersRestored == 1)
        #expect(report.dictationsRestored == 1)
        #expect(report.translationsRestored == 1)
        #expect(report.chatsRestored == 1)
        #expect(report.templatesRestored == 1)
        #expect(report.audioFilesRestored == 4)
        #expect(report.workspaceRestored == true)

        let restoredPersistence = try #require(targetRuntime.persistence)
        let restoredContext = try #require(targetRuntime.context)

        // Verify visible meetings, speakers (with embeddings!), chapters, summary, and audio bytes
        let restoredMeetingStore = MeetingSessionStore(sync: restoredPersistence)
        #expect(restoredMeetingStore.sessions.count == 1) // trashed meeting stays in trash
        let restoredMeeting = try #require(restoredMeetingStore.sessions.first)
        #expect(restoredMeeting.id == meetingID)
        #expect(restoredMeeting.title == "Weekly Produto")
        #expect(restoredMeeting.notes == "Nota manual importante")
        #expect(restoredMeeting.summary?.title == "Alinhamento de Produto")
        #expect(restoredMeeting.chapters?.first?.title == "Abertura")
        #expect(restoredMeeting.speakers.first(where: { $0.id == "S1" })?.embedding == [0.1, 0.2, 0.3, 0.4])
        #expect(restoredMeetingStore.folders.map(\.name) == ["Produto"])

        let restoredMeetingDir = restoredPersistence.meetingsURL.appendingPathComponent(meetingID.uuidString)
        #expect(try Data(contentsOf: restoredMeetingDir.appendingPathComponent("microphone.caf")) == micBytes)
        #expect(try Data(contentsOf: restoredMeetingDir.appendingPathComponent("system-audio.caf")) == sysBytes)
        #expect(try Data(contentsOf: restoredMeetingDir.appendingPathComponent("microphone-clean.caf")) == cleanBytes)

        // Verify trashed meeting & conflict are still in SyncLocalDocumentStore
        #expect(try restoredPersistence.index.isVisible(type: .meeting, id: trashedMeeting.id) == false)
        #expect(try restoredPersistence.index.hasUnresolvedConflicts() == true)

        // Verify dictations (visible + hidden) & dictation audio
        let dArchive = try TextHistoryArchive<TranscriptionEntry>(databaseURL: restoredPersistence.historyURL, kind: "dictation")
        #expect(try dArchive.count == 1)
        #expect(try dArchive.allRecordsIncludingHidden().count == 2)
        #expect(try dArchive.entry(id: visibleDictation.id)?.rawText == "texto ditado completo")
        let restoredDictAudio = restoredContext.rootURL.appendingPathComponent("DictationAudio/\(dictationAudioID.uuidString).caf")
        #expect(try Data(contentsOf: restoredDictAudio) == dictAudioBytes)

        // Verify translations & chats
        let tArchive = try TextHistoryArchive<TranslationEntry>(databaseURL: restoredPersistence.historyURL, kind: "translation")
        #expect(try tArchive.entry(id: translation.id)?.translatedText == "Olá mundo")
        let restoredChats = ChatHistoryStore(sync: restoredPersistence).load()
        #expect(restoredChats.count == 1)
        #expect(restoredChats.first?.isPinned == true)
        #expect(restoredChats.first?.messages.count == 2)

        // Verify workspace
        let restoredWorkspace = MeetingWorkspaceStore(context: restoredContext, defaults: defaultsB)
        #expect(restoredWorkspace.recipes.map(\.command) == ["customcmd"])
        #expect(restoredWorkspace.preparations["evt-1"]?.text == "Briefing salvo")
        #expect(restoredWorkspace.scheduledDrafts["evt-1"]?.notes == "Pauta")
        #expect(restoredWorkspace.assistantAnswers["meeting:\(meetingID.uuidString)"]?.text == "Tudo ok.")

        // Verify templates, profile, and sanitized preferences
        let restoredTemplates = try JSONDecoder().decode([MeetingTemplate].self, from: #require(defaultsB.data(forKey: "voiz.meeting.templates")))
        #expect(restoredTemplates.map(\.id) == ["tpl-custom-1"])
        let restoredProfile = try JSONDecoder().decode(VoizUserProfile.self, from: #require(defaultsB.data(forKey: UserProfileStore.storageKey)))
        #expect(restoredProfile.displayName == "Usuário Teste")
        let restoredSettings = SettingsStore(defaults: defaultsB).load()
        #expect(restoredSettings.notesLanguage == .english)
        #expect(restoredSettings.openAIKey.isEmpty)
    }

    @Test("Backup Apenas textos não envia áudios e Merge preserva áudios e itens locais")
    func textOnlyBackupAndMergePreservesLocalAudio() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteA = "voiz.backup.textonly.a.\(UUID().uuidString)"
        let defaultsA = makeDefaults(suiteName: suiteA)
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        let srcRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("src"))
        let srcPersistence = try #require(srcRuntime.persistence)
        let meetingID = UUID()
        let meeting = MeetingSession(id: meetingID, title: "Reunião Texto Apenas", notes: "Notas remotas", audioFiles: [.microphone: "microphone.caf"])
        try srcPersistence.saveMeeting(meeting)
        let srcAudioDir = srcPersistence.meetingsURL.appendingPathComponent(meetingID.uuidString, isDirectory: true)
        try Data("DO_NOT_UPLOAD".utf8).write(to: srcAudioDir.appendingPathComponent("microphone.caf"))

        let objectStore = InMemoryBackupObjectStore(providerKind: .cloudflareR2)
        let coordinator = CloudBackupCoordinator(
            configStore: CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg-src")),
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: srcRuntime,
            defaults: defaultsA,
            hasActiveWork: { false },
            storeFactory: { _, _, _ in objectStore }
        )
        coordinator.updateConfiguration {
            $0.activeProvider = .cloudflareR2
            $0.contentMode = .textOnly
        }

        let run = try #require(await coordinator.runBackup(trigger: .manual))
        #expect(run.status == .succeeded)
        for blob in objectStore.allData() {
            #expect(blob != Data("DO_NOT_UPLOAD".utf8))
        }

        let snapshots = try await coordinator.listRemoteSnapshots(for: .cloudflareR2)
        #expect(snapshots.first?.contentMode == .textOnly)
        #expect(snapshots.first?.counts.audioFiles == 0)

        // Merge into destination that already has a local-only recording & audio file
        let suiteB = "voiz.backup.textonly.b.\(UUID().uuidString)"
        let defaultsB = makeDefaults(suiteName: suiteB)
        defer { defaultsB.removePersistentDomain(forName: suiteB) }

        let destRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("dest"))
        let destPersistence = try #require(destRuntime.persistence)
        let localOnlyMeeting = MeetingSession(id: UUID(), title: "Local Existente")
        try destPersistence.saveMeeting(localOnlyMeeting)
        let localAudioDir = destPersistence.meetingsURL.appendingPathComponent(meetingID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: localAudioDir, withIntermediateDirectories: true)
        let localAudioBytes = Data("EXISTING_LOCAL_CAF".utf8)
        try localAudioBytes.write(to: localAudioDir.appendingPathComponent("microphone.caf"))

        let report = try await VoizLibraryRestoreEngine.restore(
            snapshotID: run.snapshotID!,
            from: objectStore,
            options: CloudBackupRestoreOptions(destination: .mergeCurrentLibrary, restoreTemplatesAndPreferences: false, restoreProfile: false, restoreAudioIfAvailable: true),
            runtime: destRuntime,
            defaults: defaultsB,
            hasActiveWork: { false }
        )
        #expect(report.meetingsRestored == 1)
        #expect(report.audioFilesRestored == 0)
        let destStore = MeetingSessionStore(sync: try #require(destRuntime.persistence))
        #expect(destStore.sessions.count == 2)
        #expect(try Data(contentsOf: localAudioDir.appendingPathComponent("microphone.caf")) == localAudioBytes)
    }

    @Test("Substituir biblioteca cria cópia de segurança; hash adulterado falha sem alterar destino; trabalho ativo bloqueia restore")
    func replaceCreatesSafetyCopyTamperFailsAndActiveWorkGuards() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suite = "voiz.backup.safety.\(UUID().uuidString)"
        let defaults = makeDefaults(suiteName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let srcRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("src"))
        try srcRuntime.persistence?.saveMeeting(MeetingSession(id: UUID(), title: "Do Backup"))

        let objectStore = InMemoryBackupObjectStore()
        let coordinator = CloudBackupCoordinator(
            configStore: CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg")),
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: srcRuntime,
            defaults: defaults,
            hasActiveWork: { false },
            storeFactory: { _, _, _ in objectStore }
        )
        let run = try #require(await coordinator.runBackup(trigger: .manual))
        let snapshotID = try #require(run.snapshotID)

        let destRuntime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("dest"))
        try destRuntime.persistence?.saveMeeting(MeetingSession(id: UUID(), title: "Local Antigo"))

        // 1. Active work guard blocks restore
        await #expect(throws: CloudBackupError.activeWorkInProgress) {
            _ = try await VoizLibraryRestoreEngine.restore(
                snapshotID: snapshotID,
                from: objectStore,
                options: CloudBackupRestoreOptions(destination: .replaceCurrentLibrary),
                runtime: destRuntime,
                defaults: defaults,
                hasActiveWork: { true }
            )
        }

        // 2. Replace current library succeeds and creates PreRestoreSafety copy
        let report = try await VoizLibraryRestoreEngine.restore(
            snapshotID: snapshotID,
            from: objectStore,
            options: CloudBackupRestoreOptions(destination: .replaceCurrentLibrary, restoreTemplatesAndPreferences: false, restoreProfile: false),
            runtime: destRuntime,
            defaults: defaults,
            hasActiveWork: { false }
        )
        let safetyPath = try #require(report.safetyCopyPath)
        #expect(FileManager.default.fileExists(atPath: safetyPath))
        let sessionsAfterReplace = MeetingSessionStore(sync: try #require(destRuntime.persistence)).sessions
        #expect(sessionsAfterReplace.map(\.title) == ["Do Backup"])

        // 3. Tamper detection aborts without mutating library
        if let firstBlobKey = objectStore.allKeys().first(where: { $0.hasPrefix("blobs/") }) {
            objectStore.corruptObject(at: firstBlobKey)
        }
        await #expect {
            _ = try await VoizLibraryRestoreEngine.restore(
                snapshotID: snapshotID,
                from: objectStore,
                options: CloudBackupRestoreOptions(destination: .newLocalLibrary),
                runtime: destRuntime,
                defaults: defaults,
                hasActiveWork: { false }
            )
        } throws: { error in
            if case CloudBackupError.integrityMismatch = error { return true }
            return false
        }
    }
}
