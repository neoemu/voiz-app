import Foundation

/// Leitura somente leitura de um snapshot do backup na nuvem para o servidor MCP de backup.
///
/// O servidor (`mcp-server/`) roda fora do Mac, sem `MeetingSession`, `MeetingSessionStore` nem o
/// índice SQLite da biblioteca. Por isso este arquivo decodifica do backup apenas o que o MCP expõe
/// e reproduz as regras que o app aplica ao carregar a biblioteca:
///
/// - reuniões e pastas na lixeira (tombstone ou entidade não visível no `index/sync-state.json`)
///   ficam de fora, como em `MeetingSessionStore.loadSessions()`;
/// - falantes são reconciliados como em `MeetingSession.reconcileSpeakers()`;
/// - o tempo de fala segue `MeetingSession.talkTimeStats`;
/// - resumos no formato antigo de campos fixos migram para seções como em `MeetingSummary`.
///
/// `MCPBackupParityTests`, no alvo de testes do app, compara este caminho com o mapeamento a partir
/// do modelo do app para que os dois não se afastem.
public nonisolated enum MCPBackupLibrary {
    public static let indexKey = "snapshots/index.json"

    public static func manifestKey(forSnapshotID snapshotID: String) -> String {
        "snapshots/\(snapshotID)/manifest.json"
    }

    public enum LoadError: Error, Equatable, Sendable {
        case invalidIndex
        case emptyIndex
        case invalidManifest
        case unsupportedSchema(Int)
        case unsafeKey(String)
    }

    public struct Index: Sendable, Equatable {
        public let latestSnapshotID: String
        public let manifestKey: String
    }

    public struct ManifestEntry: Sendable, Equatable {
        public let logicalPath: String
        public let category: String
        public let sha256: String
        public let byteSize: Int64
        public let blobKey: String
        public let isAudio: Bool
    }

    public struct Manifest: Sendable, Equatable {
        public let snapshotID: String
        public let entries: [ManifestEntry]

        /// Somente os documentos de texto que o MCP precisa: as reuniões, as pastas e o estado de
        /// visibilidade. Áudio, ditados, chats e preferências nunca são baixados pelo servidor.
        public var entriesNeededForMCP: [ManifestEntry] {
            entries.filter { entry in
                guard !entry.isAudio else { return false }
                switch entry.category {
                case "meeting":
                    return entry.logicalPath.hasSuffix("/session.json")
                case "folders", "syncIndex":
                    return true
                default:
                    return false
                }
            }
        }
    }

    /// Documentos já baixados e conferidos de um snapshot.
    public struct Documents: Sendable {
        public var sessions: [Data]
        public var folders: Data?
        public var syncState: Data?

        public init(sessions: [Data] = [], folders: Data? = nil, syncState: Data? = nil) {
            self.sessions = sessions
            self.folders = folders
            self.syncState = syncState
        }
    }

    public struct BuildReport: Sendable, Equatable {
        public var meetings = 0
        public var hiddenMeetings = 0
        public var unreadableMeetings = 0
        public var folders = 0
    }

    // MARK: - Index and manifest

    public static func decodeIndex(_ data: Data) throws -> Index {
        guard let document = try? JSONDecoder().decode(IndexDocument.self, from: data) else {
            throw LoadError.invalidIndex
        }
        guard document.schemaVersion == nil || document.schemaVersion == 1 else {
            throw LoadError.unsupportedSchema(document.schemaVersion ?? 0)
        }
        guard let latest = document.latestSnapshotID, !latest.isEmpty else {
            throw LoadError.emptyIndex
        }
        let key = document.snapshots?.first { $0.snapshotID == latest }?.manifestKey
            ?? manifestKey(forSnapshotID: latest)
        try validateKey(key)
        return Index(latestSnapshotID: latest, manifestKey: key)
    }

    public static func decodeManifest(_ data: Data) throws -> Manifest {
        guard let document = try? JSONDecoder().decode(ManifestDocument.self, from: data) else {
            throw LoadError.invalidManifest
        }
        guard document.schemaVersion == 1 else {
            throw LoadError.unsupportedSchema(document.schemaVersion)
        }
        let entries = try document.entries.map { entry in
            try validateKey(entry.blobKey)
            return ManifestEntry(
                logicalPath: entry.logicalPath,
                category: entry.category,
                sha256: entry.sha256.lowercased(),
                byteSize: entry.byteSize,
                blobKey: entry.blobKey,
                isAudio: entry.isAudio
            )
        }
        return Manifest(snapshotID: document.snapshotID, entries: entries)
    }

    /// Chaves vêm do bucket. Recusar caminhos absolutos ou com `..` impede que um manifest adulterado
    /// faça o leitor de diretório sair da pasta do backup.
    public static func validateKey(_ key: String) throws {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !key.isEmpty, !key.hasPrefix("/"), !key.contains("\\"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw LoadError.unsafeKey(key)
        }
    }

    // MARK: - Snapshot

    public static func makeSnapshot(
        from documents: Documents,
        now: Date = Date()
    ) -> (snapshot: MCPMeetingSnapshot, report: BuildReport) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var report = BuildReport()

        let visibility = documents.syncState
            .flatMap { try? JSONDecoder().decode(SyncStateDocument.self, from: $0) }
            .map(VisibilityRules.init) ?? VisibilityRules()

        var sessions: [StoredSession] = []
        for data in documents.sessions {
            guard let session = try? decoder.decode(StoredSession.self, from: data) else {
                report.unreadableMeetings += 1
                continue
            }
            guard visibility.isVisible(type: "meeting", id: session.id) else {
                report.hiddenMeetings += 1
                continue
            }
            sessions.append(session)
        }
        sessions.sort { $0.startedAt > $1.startedAt }
        report.meetings = sessions.count

        let folders = (documents.folders.flatMap { try? decoder.decode([StoredFolder].self, from: $0) } ?? [])
            .filter { visibility.isVisible(type: "folder", id: $0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        report.folders = folders.count

        let mappedFolders = folders.map {
            MCPMeetingSnapshot.Folder(
                id: $0.id,
                name: $0.name,
                details: $0.details ?? "",
                expectedParticipants: MeetingParticipantNames.normalizeExpectedParticipants($0.expectedParticipants ?? [])
            )
        }
        let mappedSessions = sessions.map { $0.reconciled().snapshotSession(now: now) }
        // `list_known_people` só existe com edição de participantes ligada, o que o servidor de
        // backup nunca permite. A lista fica vazia em vez de reimplementar a memória de vozes.
        let snapshot = MCPMeetingSnapshot(
            mappedSessions: mappedSessions,
            mappedFolders: mappedFolders,
            knownPeople: []
        )
        return (snapshot, report)
    }

    // MARK: - Documents

    private struct IndexDocument: Decodable {
        struct Summary: Decodable {
            let snapshotID: String
            let manifestKey: String?
        }

        let schemaVersion: Int?
        let latestSnapshotID: String?
        let snapshots: [Summary]?
    }

    private struct ManifestDocument: Decodable {
        struct Entry: Decodable {
            let logicalPath: String
            let category: String
            let sha256: String
            let byteSize: Int64
            let blobKey: String
            let isAudio: Bool
        }

        let schemaVersion: Int
        let snapshotID: String
        let entries: [Entry]
    }

    private struct SyncStateDocument: Decodable {
        struct Entity: Decodable {
            let entityType: String
            let entityID: String
            let visibility: String
        }

        struct Tombstone: Decodable {
            let entityKey: String
        }

        let entities: [Entity]?
        let tombstones: [Tombstone]?
    }

    /// Mesma regra de `SyncLocalDocumentStore.isVisible`: tombstone esconde; entidade registrada
    /// precisa estar `visible`; sem registro, o item é visível.
    private struct VisibilityRules {
        var tombstoneKeys: Set<String> = []
        var entityVisibility: [String: String] = [:]

        init() {}

        init(_ document: SyncStateDocument) {
            tombstoneKeys = Set((document.tombstones ?? []).map { $0.entityKey.lowercased() })
            for entity in document.entities ?? [] {
                entityVisibility[entity.entityType + "/" + entity.entityID.lowercased()] = entity.visibility
            }
        }

        func isVisible(type: String, id: UUID) -> Bool {
            let key = type + "/" + id.uuidString.lowercased()
            if tombstoneKeys.contains(key) { return false }
            guard let visibility = entityVisibility[key] else { return true }
            return visibility == "visible"
        }
    }

    private enum CaptureSource: String, Decodable {
        case microphone
        case systemAudio
    }

    private enum SessionType: String, Decodable {
        case meeting
        case interview
    }

    private enum SectionKind: String, Decodable {
        case paragraph
        case bullets
        case actionItems
    }

    private struct StoredSpeaker: Decodable {
        var id: String
        var source: CaptureSource
        var name: String
    }

    private struct StoredTurn: Decodable {
        var id: UUID
        var source: CaptureSource
        var speakerId: String?
        var speakerName: String
        var text: String
        var startTime: TimeInterval
        var endTime: TimeInterval
    }

    private struct StoredChapter: Decodable {
        var id: UUID
        var title: String
        var startTime: TimeInterval
    }

    private struct StoredActionItem: Decodable {
        var id: UUID
        var text: String
        var assignee: String?
        var dueDate: String?
        var done: Bool

        init(id: UUID = UUID(), text: String) {
            self.id = id
            self.text = text
            self.assignee = nil
            self.dueDate = nil
            self.done = false
        }
    }

    private struct StoredSection: Decodable {
        var id: String
        var title: String
        var kind: SectionKind
        var paragraph: String
        var bullets: [String]
        var actionItems: [StoredActionItem]

        init(id: String, title: String, kind: SectionKind, paragraph: String = "", bullets: [String] = [], actionItems: [StoredActionItem] = []) {
            self.id = id
            self.title = title
            self.kind = kind
            self.paragraph = paragraph
            self.bullets = bullets
            self.actionItems = actionItems
        }
    }

    /// Espelha `MeetingSummary.init(from:)`, inclusive a migração do formato antigo. Os títulos
    /// das seções migradas usam o texto-fonte em português, porque o servidor não tem o catálogo
    /// de localização do app.
    private struct StoredSummary: Decodable {
        var title: String
        var sections: [StoredSection]

        private enum CodingKeys: String, CodingKey {
            case title, sections, summary, keyPoints, decisions, actionItems, followUps, interviewSignals
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            if let sections = try container.decodeIfPresent([StoredSection].self, forKey: .sections) {
                self.sections = sections
                return
            }
            var migrated: [StoredSection] = []
            let summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
            if !summary.isEmpty {
                migrated.append(StoredSection(id: "summary", title: "Resumo", kind: .paragraph, paragraph: summary))
            }
            let keyPoints = try container.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
            if !keyPoints.isEmpty {
                migrated.append(StoredSection(id: "keyPoints", title: "Pontos-chave", kind: .bullets, bullets: keyPoints))
            }
            let decisions = try container.decodeIfPresent([String].self, forKey: .decisions) ?? []
            if !decisions.isEmpty {
                migrated.append(StoredSection(id: "decisions", title: "Decisões", kind: .bullets, bullets: decisions))
            }
            let actionItems = try container.decodeIfPresent([String].self, forKey: .actionItems) ?? []
            if !actionItems.isEmpty {
                migrated.append(StoredSection(
                    id: "actionItems",
                    title: "Ações",
                    kind: .actionItems,
                    actionItems: actionItems.map { StoredActionItem(text: $0) }
                ))
            }
            let followUps = try container.decodeIfPresent([String].self, forKey: .followUps) ?? []
            if !followUps.isEmpty {
                migrated.append(StoredSection(id: "followUps", title: "Follow-ups", kind: .bullets, bullets: followUps))
            }
            let interviewSignals = try container.decodeIfPresent([String].self, forKey: .interviewSignals) ?? []
            if !interviewSignals.isEmpty {
                migrated.append(StoredSection(id: "interviewSignals", title: "Sinais da entrevista", kind: .bullets, bullets: interviewSignals))
            }
            sections = migrated
        }
    }

    private struct StoredFolder: Decodable {
        var id: UUID
        var name: String
        var details: String?
        var expectedParticipants: [String]?
    }

    private struct StoredSession: Decodable {
        var id: UUID
        var title: String
        var sessionType: SessionType
        var startedAt: Date
        var endedAt: Date?
        var pausedDuration: TimeInterval?
        var notes: String
        var speakers: [StoredSpeaker]
        var turns: [StoredTurn]
        var summary: StoredSummary?
        var chapters: [StoredChapter]?
        var folderId: UUID?
        var isProcessingCompleted: Bool?
        var expectedParticipants: [String]?

        /// Port de `MeetingSession.reconcileSpeakers()`.
        func reconciled() -> StoredSession {
            var result = self
            let originalSpeakers = speakers
            for index in result.turns.indices {
                let turn = result.turns[index]
                let matches = originalSpeakers.filter { $0.source == turn.source && $0.name == turn.speakerName }
                let id = turn.speakerId ?? (matches.count == 1 ? matches[0].id :
                    "unidentified:\(turn.source.rawValue):\(turn.speakerName)")
                result.turns[index].speakerId = id
                if let speaker = result.speakers.first(where: { $0.id == id && $0.source == turn.source }) {
                    result.turns[index].speakerName = speaker.name
                } else {
                    result.speakers.append(StoredSpeaker(id: id, source: turn.source, name: turn.speakerName))
                }
            }
            return result
        }

        /// Port de `MeetingSession.talkTimeStats` (que reconcilia antes de somar).
        var talkTime: [MCPMeetingSnapshot.TalkTime] {
            struct Stat {
                var id: String
                var speakerName: String
                var duration: TimeInterval
            }
            var stats: [String: Stat] = [:]
            for turn in reconciled().turns {
                guard let speakerID = turn.speakerId else { continue }
                let key = "\(turn.source.rawValue):\(speakerID)"
                if stats[key] == nil {
                    stats[key] = Stat(id: key, speakerName: turn.speakerName, duration: 0)
                }
                stats[key]?.duration += max(0, turn.endTime - turn.startTime)
            }
            let total = stats.values.reduce(0) { $0 + $1.duration }
            guard total > 0 else { return [] }
            return stats.values.sorted {
                $0.duration == $1.duration ? $0.id < $1.id : $0.duration > $1.duration
            }.map {
                MCPMeetingSnapshot.TalkTime(speakerName: $0.speakerName, seconds: $0.duration, fraction: $0.duration / total)
            }
        }

        func snapshotSession(now: Date) -> MCPMeetingSnapshot.Session {
            MCPMeetingSnapshot.Session(
                id: id,
                title: title,
                type: sessionType.rawValue,
                startedAt: startedAt,
                endedAt: endedAt,
                duration: max(0, (endedAt ?? now).timeIntervalSince(startedAt) - (pausedDuration ?? 0)),
                notes: notes,
                speakers: speakers.map {
                    MCPMeetingSnapshot.Speaker(id: $0.id, name: $0.name, source: $0.source.rawValue)
                },
                turns: turns.map {
                    MCPMeetingSnapshot.Turn(
                        id: $0.id,
                        speakerID: $0.speakerId,
                        speakerName: $0.speakerName,
                        source: $0.source.rawValue,
                        text: $0.text,
                        startTime: $0.startTime,
                        endTime: $0.endTime
                    )
                },
                summary: summary.map { summary in
                    MCPMeetingSnapshot.Summary(
                        title: summary.title,
                        sections: summary.sections.map { section in
                            let kind: MCPMeetingSnapshot.SummarySection.Kind
                            switch section.kind {
                            case .paragraph: kind = .paragraph
                            case .bullets: kind = .bullets
                            case .actionItems: kind = .actionItems
                            }
                            return MCPMeetingSnapshot.SummarySection(
                                id: section.id,
                                title: section.title,
                                kind: kind,
                                paragraph: section.paragraph,
                                bullets: section.bullets,
                                actionItems: section.actionItems.map {
                                    MCPMeetingSnapshot.ActionItem(
                                        id: $0.id,
                                        text: $0.text,
                                        assignee: $0.assignee,
                                        dueDate: $0.dueDate,
                                        done: $0.done
                                    )
                                }
                            )
                        }
                    )
                },
                chapters: (chapters ?? []).map {
                    MCPMeetingSnapshot.Chapter(id: $0.id, title: $0.title, startTime: $0.startTime)
                },
                talkTime: talkTime,
                folderID: folderId,
                isProcessingCompleted: isProcessingCompleted,
                expectedParticipants: MeetingParticipantNames.normalizeExpectedParticipants(expectedParticipants ?? [])
            )
        }
    }
}
