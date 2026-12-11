import Foundation
import Testing
@testable import VoizMCPCore

@Suite struct BackupLibraryTests {
    private func documents(from objects: [String: Data]) throws -> MCPBackupLibrary.Documents {
        let index = try MCPBackupLibrary.decodeIndex(try #require(objects[MCPBackupLibrary.indexKey]))
        let manifest = try MCPBackupLibrary.decodeManifest(try #require(objects[index.manifestKey]))
        var documents = MCPBackupLibrary.Documents()
        for entry in manifest.entriesNeededForMCP {
            let data = try #require(objects[entry.blobKey])
            switch entry.category {
            case "meeting": documents.sessions.append(data)
            case "folders": documents.folders = data
            case "syncIndex": documents.syncState = data
            default: Issue.record("categoria inesperada \(entry.category)")
            }
        }
        return documents
    }

    @Test func indexUsesManifestKeyFromSnapshotSummary() throws {
        let data = Fixtures.json([
            "schemaVersion": 1,
            "latestSnapshotID": "abc",
            "snapshots": [["snapshotID": "abc", "manifestKey": "snapshots/abc/manifest.json"]],
        ] as [String: Any])
        let index = try MCPBackupLibrary.decodeIndex(data)
        #expect(index.latestSnapshotID == "abc")
        #expect(index.manifestKey == "snapshots/abc/manifest.json")

        let withoutSummary = try MCPBackupLibrary.decodeIndex(Fixtures.json(["latestSnapshotID": "xyz"]))
        #expect(withoutSummary.manifestKey == "snapshots/xyz/manifest.json")
    }

    @Test func indexRejectsEmptyUnsafeAndNewerSchemas() {
        #expect(throws: MCPBackupLibrary.LoadError.emptyIndex) {
            try MCPBackupLibrary.decodeIndex(Fixtures.json(["schemaVersion": 1, "snapshots": []] as [String: Any]))
        }
        #expect(throws: MCPBackupLibrary.LoadError.unsupportedSchema(2)) {
            try MCPBackupLibrary.decodeIndex(Fixtures.json(["schemaVersion": 2, "latestSnapshotID": "a"] as [String: Any]))
        }
        #expect(throws: MCPBackupLibrary.LoadError.unsafeKey("../../etc/passwd")) {
            try MCPBackupLibrary.decodeIndex(Fixtures.json([
                "latestSnapshotID": "a",
                "snapshots": [["snapshotID": "a", "manifestKey": "../../etc/passwd"]],
            ] as [String: Any]))
        }
        #expect(throws: MCPBackupLibrary.LoadError.invalidIndex) {
            try MCPBackupLibrary.decodeIndex(Data("not json".utf8))
        }
    }

    @Test(arguments: ["", "/abs", "a//b", "a/./b", "a/../b", "..", "a\\b"])
    func unsafeKeysAreRejected(_ key: String) {
        #expect(throws: MCPBackupLibrary.LoadError.unsafeKey(key)) {
            try MCPBackupLibrary.validateKey(key)
        }
    }

    @Test func manifestRejectsUnsafeBlobKeys() {
        let manifest = Fixtures.json([
            "schemaVersion": 1,
            "snapshotID": "a",
            "entries": [[
                "logicalPath": "meetings/x/session.json", "category": "meeting", "sha256": "00",
                "byteSize": 1, "blobKey": "blobs/../../secret", "isAudio": false,
            ] as [String: Any]],
        ] as [String: Any])
        #expect(throws: MCPBackupLibrary.LoadError.unsafeKey("blobs/../../secret")) {
            try MCPBackupLibrary.decodeManifest(manifest)
        }
    }

    @Test func onlyTextDocumentsNeededByMCPAreSelected() throws {
        let objects = Fixtures.standardBackup()
        let index = try MCPBackupLibrary.decodeIndex(try #require(objects[MCPBackupLibrary.indexKey]))
        let manifest = try MCPBackupLibrary.decodeManifest(try #require(objects[index.manifestKey]))
        #expect(manifest.entries.count == 8)
        let selected = manifest.entriesNeededForMCP.map(\.logicalPath)
        #expect(selected.count == 6)
        #expect(!selected.contains { $0.hasSuffix(".m4a") || $0.hasPrefix("chats/") })
        #expect(selected.contains("index/sync-state.json"))
        #expect(selected.contains("meetings/folders.json"))
    }

    @Test func trashedAndHiddenItemsAreLeftOut() throws {
        let (snapshot, report) = MCPBackupLibrary.makeSnapshot(from: try documents(from: Fixtures.standardBackup()))
        #expect(report == MCPBackupLibrary.BuildReport(meetings: 2, hiddenMeetings: 2, unreadableMeetings: 0, folders: 2))
        #expect(snapshot.sessions.map(\.id) == [Fixtures.meetingB, Fixtures.meetingA])
        #expect(snapshot.folders.map(\.name) == ["Produto", "vendas"])
        #expect(snapshot.folders.first?.expectedParticipants == ["Ana", "Bruno"])
        #expect(snapshot.knownPeople.isEmpty)
    }

    @Test func speakersAreReconciledAndTalkTimeMatchesTheApp() throws {
        let (snapshot, _) = MCPBackupLibrary.makeSnapshot(from: try documents(from: Fixtures.standardBackup()))
        let meeting = try #require(snapshot.sessions.first { $0.id == Fixtures.meetingA })
        #expect(meeting.duration == 1_800)
        #expect(meeting.folderID == Fixtures.folderA)
        #expect(meeting.turns.map(\.speakerID) == ["s1", "unidentified:systemAudio:Bruno"])
        #expect(meeting.speakers.map(\.name) == ["Ana", "Bruno"])
        #expect(meeting.talkTime.map(\.speakerName) == ["Ana", "Bruno"])
        #expect(meeting.talkTime.map(\.seconds) == [30, 10])
        #expect(meeting.talkTime.map(\.fraction) == [0.75, 0.25])
    }

    @Test func legacySummaryIsMigratedToSections() throws {
        let (snapshot, _) = MCPBackupLibrary.makeSnapshot(from: try documents(from: Fixtures.standardBackup()))
        let summary = try #require(snapshot.sessions.first { $0.id == Fixtures.meetingA }?.summary)
        #expect(summary.title == "Planejamento")
        #expect(summary.sections.map(\.id) == ["summary", "decisions"])
        #expect(summary.sections.map(\.title) == ["Resumo", "Decisões"])
        #expect(summary.sections[0].paragraph == "Orçamento revisado.")
        #expect(summary.sections[1].bullets == ["Prazo em março"])
    }

    @Test func modernSummarySectionsAreKept() throws {
        let session = Fixtures.session(
            id: Fixtures.meetingA,
            title: "x",
            startedAt: "2026-12-01T13:00:00Z",
            summary: [
                "title": "Resumo",
                "sections": [[
                    "id": "tasks", "title": "Tarefas", "kind": "actionItems", "paragraph": "", "bullets": [],
                    "actionItems": [[
                        "id": "99999999-9999-4999-8999-999999999999", "text": "Enviar proposta",
                        "assignee": "Ana", "done": false,
                    ] as [String: Any]],
                ] as [String: Any]],
            ] as [String: Any]
        )
        let (snapshot, _) = MCPBackupLibrary.makeSnapshot(from: .init(sessions: [session]))
        let section = try #require(snapshot.sessions.first?.summary?.sections.first)
        #expect(section.kind == .actionItems)
        #expect(section.actionItems.map(\.text) == ["Enviar proposta"])
        #expect(section.actionItems.first?.assignee == "Ana")
    }

    @Test func unreadableSessionsAreCountedAndSkipped() {
        let (snapshot, report) = MCPBackupLibrary.makeSnapshot(from: .init(sessions: [
            Data("{".utf8),
            Fixtures.json(["id": "not-a-uuid"]),
            Fixtures.session(id: Fixtures.meetingB, title: "ok", startedAt: "2026-12-05T15:00:00Z"),
        ]))
        #expect(report.unreadableMeetings == 2)
        #expect(report.meetings == 1)
        #expect(snapshot.meetingCount == 1)
    }

    @Test func meetingInProgressUsesNowForDuration() throws {
        let session = Fixtures.session(
            id: Fixtures.meetingA,
            title: "ao vivo",
            startedAt: "2026-12-01T13:00:00Z",
            completed: false,
            extra: ["pausedDuration": 60]
        )
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-01T13:10:00Z"))
        let (snapshot, _) = MCPBackupLibrary.makeSnapshot(from: .init(sessions: [session]), now: now)
        #expect(snapshot.sessions.first?.duration == 540)
    }
}
