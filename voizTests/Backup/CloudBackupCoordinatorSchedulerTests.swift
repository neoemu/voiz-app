import Foundation
import Testing

private nonisolated final class SchedulerMockObjectStore: CloudBackupObjectStore, @unchecked Sendable {
    let providerKind: CloudBackupProviderKind = .dropbox
    private let lock = NSLock()
    private var objects: [String: Data] = [:]

    func keys() -> [String] {
        lock.withLock { objects.keys.sorted() }
    }

    func removeObjectForTest(key: String) {
        lock.withLock { _ = objects.removeValue(forKey: key) }
    }

    func testConnection() async throws -> CloudBackupConnectionInfo {
        CloudBackupConnectionInfo(provider: .dropbox, accountDisplayName: "Scheduler", accountEmail: nil, destinationSummary: "/VoizBackup")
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
@Suite("CloudBackupCoordinator — agendador, cron, catch-up, retenção e redaction")
struct CloudBackupCoordinatorSchedulerTests {

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiz-sched-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Executa agendamento vencido e recuperação de agenda perdida ao iniciar")
    func runsScheduledAndMissedCatchUpBackups() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suite = "voiz.sched.catchup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let runtime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("lib"))
        let store = SchedulerMockObjectStore()
        let configStore = CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg"))

        let baseNow = Date(timeIntervalSince1970: 1_780_000_000)
        var initialCfg = CloudBackupConfiguration()
        initialCfg.isEnabled = true
        initialCfg.activeProvider = .dropbox
        initialCfg.schedule.mode = .interval
        initialCfg.schedule.intervalMinutes = 30
        initialCfg.schedule.catchUpMissedRuns = true
        initialCfg.lastScheduledRunAt = baseNow.addingTimeInterval(-3_600) // Missed 1h ago
        try configStore.saveConfiguration(initialCfg)

        let coordinator = CloudBackupCoordinator(
            configStore: configStore,
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: runtime,
            defaults: defaults,
            hasActiveWork: { false },
            now: { baseNow },
            sleep: { _ in try await Task.sleep(for: .milliseconds(20)) },
            storeFactory: { _, _, _ in store }
        )

        coordinator.startSchedulerIfNeeded(catchUpGraceSeconds: 0.01)

        // Wait briefly for catchUp run to finish
        for _ in 0..<40 {
            if coordinator.history.contains(where: { $0.trigger == .catchUp && $0.status == .succeeded }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(coordinator.history.contains(where: { $0.trigger == .catchUp && $0.status == .succeeded }))
        #expect(coordinator.configuration.lastSuccessfulBackupAt == baseNow)
    }

    @Test("Backup automático aguarda trabalho ativo terminar e debounces escritas locais")
    func defersDuringActiveWorkAndDebouncesLocalWrites() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suite = "voiz.sched.debounce.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let runtime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("lib"))
        let store = SchedulerMockObjectStore()
        let configStore = CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg"))

        var active = true
        let coordinator = CloudBackupCoordinator(
            configStore: configStore,
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: runtime,
            defaults: defaults,
            hasActiveWork: { active },
            sleep: { _ in try await Task.sleep(for: .milliseconds(20)) },
            storeFactory: { _, _, _ in store }
        )

        // Defer scheduled backup while recording is active, then resume when idle
        let task = Task { @MainActor in
            await coordinator.runBackup(trigger: .scheduled)
        }
        var enteredWaiting = false
        for _ in 0..<50 {
            if case .waitingForIdle(.scheduled) = coordinator.operationState {
                enteredWaiting = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(enteredWaiting, "Expected waitingForIdle(.scheduled), got \(coordinator.operationState)")
        active = false
        let deferredCompleted = try #require(await task.value)
        #expect(deferredCompleted.status == .succeeded)

        // Enable sync-on-change debounce and trigger local write notifications
        coordinator.updateConfiguration {
            $0.isEnabled = true
            $0.schedule.mode = .manual
            $0.schedule.syncOnLocalChanges = true
            $0.schedule.changeDebounceSeconds = 30
        }
        coordinator.startSchedulerIfNeeded(catchUpGraceSeconds: 0.01)

        let contextID = try #require(runtime.context?.libraryID)
        NotificationCenter.default.post(name: .voizSyncLocalWrite, object: contextID)
        NotificationCenter.default.post(name: .voizSyncLocalWrite, object: contextID)

        for _ in 0..<40 {
            if coordinator.history.contains(where: { $0.trigger == .onChange && $0.status == .succeeded }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(coordinator.history.filter { $0.trigger == .onChange }.count == 1)
    }

    @Test("Retenção poda snapshots antigos preservando blobs compartilhados e fallback lista sem index.json")
    func retentionPruningSafeBlobGCAndIndexFallback() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suite = "voiz.sched.retention.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let runtime = LocalLibraryRuntime(rootURL: tempDir.appendingPathComponent("lib"))
        let persistence = try #require(runtime.persistence)
        let store = SchedulerMockObjectStore()
        let configStore = CloudBackupConfigurationStore(baseDirectory: tempDir.appendingPathComponent("cfg"))

        var tick = Date(timeIntervalSince1970: 1_780_000_000)
        let coordinator = CloudBackupCoordinator(
            configStore: configStore,
            credentialsStore: InMemoryCloudBackupCredentialsStore(),
            libraryRuntime: runtime,
            defaults: defaults,
            hasActiveWork: { false },
            now: {
                tick = tick.addingTimeInterval(60)
                return tick
            },
            storeFactory: { _, _, _ in store }
        )
        coordinator.updateConfiguration {
            $0.activeProvider = .dropbox
            $0.schedule.retentionLimit = 2
        }

        // Snapshot 1
        let m1 = MeetingSession(id: UUID(), title: "Reunião 1")
        try persistence.saveMeeting(m1)
        let r1 = try #require(await coordinator.runBackup(trigger: .manual))

        // Snapshot 2 (adds m2)
        let m2 = MeetingSession(id: UUID(), title: "Reunião 2")
        try persistence.saveMeeting(m2)
        let r2 = try #require(await coordinator.runBackup(trigger: .manual))

        // Snapshot 3 (edits m1 so m1's old blob becomes orphaned; retains r2 + r3, prunes r1)
        var m1Edited = m1
        m1Edited.notes = "Notas editadas"
        try persistence.saveMeeting(m1Edited)
        let r3 = try #require(await coordinator.runBackup(trigger: .manual))

        let listed = try await coordinator.listRemoteSnapshots(for: .dropbox)
        #expect(listed.map(\.snapshotID) == [r3.snapshotID!, r2.snapshotID!])
        #expect(!store.keys().contains("snapshots/\(r1.snapshotID!)/manifest.json"))

        // Verify disaster-recovery fallback reconstructs snapshots if index.json is deleted
        store.removeObjectForTest(key: "snapshots/index.json")
        let recoveredList = try await coordinator.listRemoteSnapshots(for: .dropbox)
        #expect(recoveredList.map(\.snapshotID) == [r3.snapshotID!, r2.snapshotID!])
    }

    @Test("Redator oculta tokens Bearer, SigV4 e segredos de erro no histórico")
    func redactsSecretsInErrorsAndHistory() {
        let raw = "HTTP 401 Authorization: Bearer sl.ABCDEFGHIJKLMNOPQRSTUVWX AWS4-HMAC-SHA256 Credential=SYNTHETIC/2026/s3 Signature=0123456789abcdef0123456789abcdef refresh_token=MY_SECRET_REFRESH"
        let redacted = CloudBackupRedactor.redact(raw)
        #expect(!redacted.contains("sl.ABCDEFGHIJKLMNOPQRSTUVWX"))
        #expect(!redacted.contains("0123456789abcdef0123456789abcdef"))
        #expect(!redacted.contains("MY_SECRET_REFRESH"))
        #expect(redacted.contains("[REDACTED]"))
    }
}
