import Foundation
import Testing
@testable import VoizMCPCore
@testable import VoizMCPServerKit

@Suite struct BackupSnapshotStoreTests {
    @Test func loadsFromADirectoryAndSkipsUnchangedSnapshots() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Fixtures.write(Fixtures.standardBackup(), to: root)

        let store = BackupSnapshotStore(source: DirectoryBackupSource(root: root))
        let first = try await store.refresh()
        guard case .updated(let snapshotID, let report, let downloaded) = first else {
            Issue.record("esperava updated, veio \(first)")
            return
        }
        #expect(snapshotID == "snap-1")
        #expect(report.meetings == 2)
        #expect(downloaded == 6)
        #expect(await store.snapshot?.meetingCount == 2)

        #expect(try await store.refresh() == .unchanged(snapshotID: "snap-1"))
    }

    @Test func newSnapshotDownloadsOnlyChangedBlobs() async throws {
        let source = InMemoryBackupSource(Fixtures.standardBackup())
        let store = BackupSnapshotStore(source: source)
        _ = try await store.refresh()

        // Novo backup: uma reunião nova, o resto igual.
        let newMeeting = Fixtures.session(
            id: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!,
            title: "Retro",
            startedAt: "2026-12-09T10:00:00Z"
        )
        var objects = Fixtures.standardBackup(snapshotID: "snap-2")
        let extra = Fixtures.backup(snapshotID: "snap-2", sessions: [newMeeting])
        // Junta o manifest do snapshot 2 com a reunião nova.
        let manifestKey = "snapshots/snap-2/manifest.json"
        var manifest = try #require(try JSONSerialization.jsonObject(with: objects[manifestKey]!) as? [String: Any])
        let extraManifest = try #require(try JSONSerialization.jsonObject(with: extra[manifestKey]!) as? [String: Any])
        manifest["entries"] = (manifest["entries"] as! [Any]) + (extraManifest["entries"] as! [Any])
        objects[manifestKey] = Fixtures.json(manifest)
        objects[Fixtures.blobKey(newMeeting)] = newMeeting
        source.replace(objects)

        let outcome = try await store.refresh()
        guard case .updated(let snapshotID, let report, let downloaded) = outcome else {
            Issue.record("esperava updated, veio \(outcome)")
            return
        }
        #expect(snapshotID == "snap-2")
        #expect(report.meetings == 3)
        #expect(downloaded == 1)
        #expect(source.fetches.filter { $0.hasPrefix("blobs/") } == [Fixtures.blobKey(newMeeting)])
    }

    @Test func integrityFailureKeepsThePreviousSnapshot() async throws {
        let source = InMemoryBackupSource(Fixtures.standardBackup())
        let store = BackupSnapshotStore(source: source)
        _ = try await store.refresh()

        let tampered = Fixtures.session(id: Fixtures.meetingB, title: "Alterada", startedAt: "2026-12-05T15:00:00Z")
        var objects = Fixtures.backup(snapshotID: "snap-2", sessions: [tampered])
        objects[Fixtures.blobKey(tampered)] = Data("adulterado".utf8)
        source.replace(objects)

        await #expect(throws: BackupSnapshotStore.RefreshError.integrityMismatch(Fixtures.blobKey(tampered))) {
            try await store.refresh()
        }
        #expect(await store.snapshotID == "snap-1")
        #expect(await store.snapshot?.meetingCount == 2)
    }

    @Test func missingIndexManifestAndBlobAreReported() async throws {
        let store = BackupSnapshotStore(source: InMemoryBackupSource([:]))
        await #expect(throws: BackupSnapshotStore.RefreshError.indexMissing) { try await store.refresh() }

        var objects = Fixtures.standardBackup()
        objects["snapshots/snap-1/manifest.json"] = nil
        let withoutManifest = BackupSnapshotStore(source: InMemoryBackupSource(objects))
        await #expect(throws: BackupSnapshotStore.RefreshError.manifestMissing("snapshots/snap-1/manifest.json")) {
            try await withoutManifest.refresh()
        }

        let session = Fixtures.session(id: Fixtures.meetingA, title: "x", startedAt: "2026-12-01T13:00:00Z")
        var missingBlob = Fixtures.backup(snapshotID: "s", sessions: [session])
        missingBlob[Fixtures.blobKey(session)] = nil
        let withoutBlob = BackupSnapshotStore(source: InMemoryBackupSource(missingBlob))
        await #expect(throws: BackupSnapshotStore.RefreshError.blobMissing(Fixtures.blobKey(session))) {
            try await withoutBlob.refresh()
        }
        #expect(await withoutBlob.snapshot == nil)
    }

    @Test func manifestForAnotherSnapshotIsRejected() async throws {
        var objects = Fixtures.standardBackup()
        let other = Fixtures.standardBackup(snapshotID: "snap-other")
        objects["snapshots/snap-1/manifest.json"] = other["snapshots/snap-other/manifest.json"]
        let store = BackupSnapshotStore(source: InMemoryBackupSource(objects))
        await #expect(throws: BackupSnapshotStore.RefreshError.manifestMismatch) { try await store.refresh() }
    }

    @Test func directorySourceStaysInsideItsRoot() async throws {
        let parent = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("segredo".utf8).write(to: parent.appendingPathComponent("outside.txt"))

        let source = DirectoryBackupSource(root: root)
        await #expect(throws: MCPBackupLibrary.LoadError.unsafeKey("../outside.txt")) {
            try await source.fetch("../outside.txt")
        }
        #expect(try await source.fetch("snapshots/index.json") == nil)
    }
}
