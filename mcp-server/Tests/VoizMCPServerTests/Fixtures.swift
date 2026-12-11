import Crypto
import Foundation
import NIOConcurrencyHelpers
@testable import VoizMCPServerKit

/// Dados sintéticos no formato que o app grava no backup. Nenhum dado real.
enum Fixtures {
    static let meetingA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let meetingB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let meetingTrashed = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    static let meetingHidden = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    static let folderA = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    static let folderB = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!
    static let folderTrashed = UUID(uuidString: "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC")!

    static func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func turn(_ id: Int, speaker: String, speakerID: String? = nil, source: String = "systemAudio", text: String, start: Double, end: Double) -> [String: Any] {
        var turn: [String: Any] = [
            "id": String(format: "00000000-0000-4000-8000-%012d", id),
            "source": source,
            "speakerName": speaker,
            "text": text,
            "startTime": start,
            "endTime": end,
        ]
        if let speakerID { turn["speakerId"] = speakerID }
        return turn
    }

    static func session(
        id: UUID,
        title: String,
        startedAt: String,
        endedAt: String? = nil,
        speakers: [[String: Any]] = [],
        turns: [[String: Any]] = [],
        summary: [String: Any]? = nil,
        folderID: UUID? = nil,
        completed: Bool = true,
        extra: [String: Any] = [:]
    ) -> Data {
        var object: [String: Any] = [
            "id": id.uuidString,
            "title": title,
            "sessionType": "meeting",
            "startedAt": startedAt,
            "notes": "",
            "speakers": speakers,
            "turns": turns,
            "isProcessingCompleted": completed,
            // Campos que o servidor ignora, como o app grava.
            "language": "pt-BR",
            "audioFileName": "audio.m4a",
        ]
        if let endedAt { object["endedAt"] = endedAt }
        if let summary { object["summary"] = summary }
        if let folderID { object["folderId"] = folderID.uuidString }
        for (key, value) in extra { object[key] = value }
        return json(object)
    }

    static func folders(_ folders: [(UUID, String, [String])]) -> Data {
        json(folders.map { id, name, participants in
            ["id": id.uuidString, "name": name, "details": "", "expectedParticipants": participants] as [String: Any]
        })
    }

    static func syncState(tombstones: [String] = [], entities: [(type: String, id: UUID, visibility: String)] = []) -> Data {
        json([
            "schemaVersion": 1,
            "entities": entities.map {
                [
                    "entityKey": "\($0.type)/\($0.id.uuidString.lowercased())",
                    "entityType": $0.type,
                    "entityID": $0.id.uuidString.lowercased(),
                    "documentData": "",
                    "visibility": $0.visibility,
                    "revision": 1,
                ] as [String: Any]
            },
            "tombstones": tombstones.map { ["entityKey": $0, "visibility": "deleted", "revision": 2] as [String: Any] },
            "conflicts": [],
            "localTrashChildren": [],
        ] as [String: Any])
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func blobKey(_ data: Data) -> String {
        let hash = sha256(data)
        return "blobs/\(hash.prefix(2))/\(hash).bin"
    }

    /// Um snapshot completo: devolve os objetos do bucket (chave -> bytes).
    static func backup(
        snapshotID: String,
        sessions: [Data],
        folders: Data? = nil,
        syncState: Data? = nil,
        extraEntries: [(logicalPath: String, category: String, data: Data, isAudio: Bool)] = []
    ) -> [String: Data] {
        var objects: [String: Data] = [:]
        var entries: [[String: Any]] = []
        func add(_ logicalPath: String, _ category: String, _ data: Data, isAudio: Bool = false) {
            let key = blobKey(data)
            objects[key] = data
            entries.append([
                "logicalPath": logicalPath,
                "category": category,
                "sha256": sha256(data),
                "byteSize": data.count,
                "blobKey": key,
                "isAudio": isAudio,
            ])
        }
        for (index, session) in sessions.enumerated() {
            let id = (try? JSONSerialization.jsonObject(with: session) as? [String: Any])?["id"] as? String
                ?? "unreadable-\(index)"
            add("meetings/\(id)/session.json", "meeting", session)
        }
        if let folders { add("meetings/folders.json", "folders", folders) }
        if let syncState { add("index/sync-state.json", "syncIndex", syncState) }
        for entry in extraEntries { add(entry.logicalPath, entry.category, entry.data, isAudio: entry.isAudio) }

        let manifestKey = "snapshots/\(snapshotID)/manifest.json"
        objects[manifestKey] = json([
            "schemaVersion": 1,
            "snapshotID": snapshotID,
            "createdAt": "2026-12-10T12:00:00Z",
            "appVersion": "1.0",
            "sourceBundleIdentifier": "com.example.voiz",
            "sourceLibraryID": UUID().uuidString,
            "deviceLabel": "Mac de teste",
            "contentMode": "textOnly",
            "counts": [:] as [String: Any],
            "entries": entries,
            "audioReferences": [],
        ] as [String: Any])
        objects["snapshots/index.json"] = json([
            "schemaVersion": 1,
            "updatedAt": "2026-12-10T12:00:00Z",
            "latestSnapshotID": snapshotID,
            "snapshots": [["snapshotID": snapshotID, "manifestKey": manifestKey, "createdAt": "2026-12-10T12:00:00Z"]],
        ] as [String: Any])
        return objects
    }

    static func write(_ objects: [String: Data], to root: URL) throws {
        for (key, data) in objects {
            let url = root.appendingPathComponent(key)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voiz-mcp-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Duas reuniões visíveis, uma na lixeira, uma oculta, pastas e estado de visibilidade.
    static func standardBackup(snapshotID: String = "snap-1") -> [String: Data] {
        backup(
            snapshotID: snapshotID,
            sessions: [
                session(
                    id: meetingA,
                    title: "Planejamento trimestral",
                    startedAt: "2026-12-01T13:00:00Z",
                    endedAt: "2026-12-01T13:30:00Z",
                    speakers: [["id": "s1", "source": "systemAudio", "name": "Ana"]],
                    turns: [
                        turn(1, speaker: "Ana", speakerID: "s1", text: "Vamos revisar o orçamento do projeto Aurora.", start: 0, end: 30),
                        turn(2, speaker: "Bruno", text: "Concordo, e o prazo é março.", start: 30, end: 40),
                    ],
                    summary: ["title": "Planejamento", "summary": "Orçamento revisado.", "decisions": ["Prazo em março"]],
                    folderID: folderA
                ),
                session(
                    id: meetingB,
                    title: "Entrevista com candidato",
                    startedAt: "2026-12-05T15:00:00Z",
                    endedAt: "2026-12-05T15:45:00Z",
                    turns: [turn(3, speaker: "Você", source: "microphone", text: "Conte sobre sua experiência.", start: 0, end: 5)]
                ),
                session(id: meetingTrashed, title: "Reunião apagada", startedAt: "2026-12-06T10:00:00Z", endedAt: "2026-12-06T10:10:00Z"),
                session(id: meetingHidden, title: "Reunião oculta", startedAt: "2026-12-07T10:00:00Z", endedAt: "2026-12-07T10:10:00Z"),
            ],
            folders: folders([(folderB, "vendas", []), (folderA, "Produto", ["  Ana ", "ana", "Bruno"]), (folderTrashed, "Lixo", [])]),
            syncState: syncState(
                tombstones: ["meeting/\(meetingTrashed.uuidString.lowercased())", "folder/\(folderTrashed.uuidString.lowercased())"],
                entities: [("meeting", meetingHidden, "trashed"), ("meeting", meetingA, "visible")]
            ),
            extraEntries: [
                ("meetings/\(meetingA.uuidString)/audio.m4a", "meetingAudio", Data("not-audio".utf8), true),
                ("chats/history.json", "chats", Data("[]".utf8), false),
            ]
        )
    }
}

/// Bucket em memória que conta os GETs e permite trocar objetos entre atualizações.
final class InMemoryBackupSource: BackupSource, Sendable {
    private let state: NIOLockedValueBox<(objects: [String: Data], fetches: [String])>

    init(_ objects: [String: Data]) {
        state = NIOLockedValueBox((objects, []))
    }

    var fetches: [String] { state.withLockedValue { $0.fetches } }

    func replace(_ objects: [String: Data]) {
        state.withLockedValue { $0 = (objects, []) }
    }

    func set(_ key: String, _ data: Data?) {
        state.withLockedValue { $0.objects[key] = data }
    }

    func fetch(_ key: String) async throws -> Data? {
        state.withLockedValue { state in
            state.fetches.append(key)
            return state.objects[key]
        }
    }
}
