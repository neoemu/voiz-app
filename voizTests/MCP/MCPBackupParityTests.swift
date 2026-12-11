import Foundation
import Testing

/// O servidor MCP de backup (`mcp-server/`) não tem `MeetingSession`: ele decodifica o
/// `session.json` do backup com DTOs próprios em `MCPBackupLibrary`. Este teste garante que, para
/// os mesmos bytes, as tools somente leitura respondem igual ao MCP do app.
@Suite("MCP de backup — paridade com o MCP do app")
struct MCPBackupParityTests {
    private let planningID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let interviewID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let processingID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let folderID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    @Test("search, get_meeting e transcript iguais a partir do mesmo session.json")
    func readOnlyToolsMatchTheApp() throws {
        let (appHandler, backupHandler) = try makeHandlers()

        var requests: [[String: Any]] = [
            toolCall("search_meetings", ["include_processing": true, "limit": 50]),
            toolCall("search_meetings", ["query": "orion"]),
            toolCall("search_meetings", ["folder_id": folderID.uuidString, "include_processing": true]),
        ]
        for id in [planningID, interviewID, processingID] {
            requests.append(toolCall("get_meeting", ["meeting_id": id.uuidString]))
            requests.append(toolCall("get_meeting_transcript", ["meeting_id": id.uuidString, "allow_partial": true]))
        }

        for request in requests {
            let data = try JSONSerialization.data(withJSONObject: request)
            let appResponse = appHandler.handle(data)
            let backupResponse = backupHandler.handle(data)
            #expect(appResponse.statusCode == backupResponse.statusCode)
            let appObject = try JSONSerialization.jsonObject(with: try #require(appResponse.body)) as? NSDictionary
            let backupObject = try JSONSerialization.jsonObject(with: try #require(backupResponse.body)) as? NSDictionary
            #expect(appObject != nil)
            #expect(appObject == backupObject, "Resposta diferente para \(request["params"] ?? "")")
        }
    }

    // MARK: - Fixtures

    /// Grava as sessões como o `MeetingSessionStore`, relê como o store (decodifica e reconcilia
    /// falantes) para o lado do app e entrega os mesmos bytes ao `MCPBackupLibrary`.
    private func makeHandlers() throws -> (app: MCPProtocolHandler, backup: MCPProtocolHandler) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let sessionData = try makeSessions().map { try encoder.encode($0) }
        let foldersData = try encoder.encode([
            MeetingFolder(id: folderID, name: "Produto", details: "Time de produto", expectedParticipants: ["Ana", " ana ", "Participante 2"]),
        ])

        let appSessions = try sessionData.map { data -> MeetingSession in
            var session = try decoder.decode(MeetingSession.self, from: data)
            session.reconcileSpeakers()
            return session
        }.sorted { $0.startedAt > $1.startedAt }
        let appFolders = try decoder.decode([MeetingFolder].self, from: foldersData)
        let app = MCPProtocolHandler(
            snapshot: MCPMeetingSnapshot(sessions: appSessions, folders: appFolders),
            allowsParticipantUpdates: false
        )

        let (snapshot, report) = MCPBackupLibrary.makeSnapshot(
            from: .init(sessions: sessionData, folders: foldersData, syncState: nil)
        )
        #expect(report.meetings == 3)
        #expect(report.unreadableMeetings == 0)
        let backup = MCPProtocolHandler(snapshot: snapshot, allowsParticipantUpdates: false)
        return (app, backup)
    }

    private func makeSessions() -> [MeetingSession] {
        let planning = MeetingSession(
            id: planningID,
            title: "Planejamento semanal",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            endedAt: Date(timeIntervalSince1970: 1_800_003_600),
            pausedDuration: 120,
            notes: "Revisar o plano Orion amanhã.",
            speakers: [
                MeetingSpeaker(id: "ana", source: .microphone, name: "Ana"),
                MeetingSpeaker(id: "S1", source: .systemAudio, name: "Bruno"),
            ],
            turns: [
                MeetingTurn(source: .microphone, speakerId: "ana", speakerName: "Ana", text: "Vamos revisar o plano Orion.", startTime: 0, endTime: 4),
                // Sem speakerId: o store reconcilia pelo nome; o backup precisa fazer o mesmo.
                MeetingTurn(source: .systemAudio, speakerName: "Bruno", text: "Combinado para amanhã.", startTime: 5, endTime: 8),
                MeetingTurn(source: .systemAudio, speakerName: "Carla", text: "Eu mando o resumo.", startTime: 9, endTime: 11),
            ],
            summary: MeetingSummary(
                title: "Plano Orion",
                sections: [
                    .paragraph(id: "overview", title: "Resumo", text: "Revisão do plano Orion."),
                    .bullets(id: "decisions", title: "Decisões", items: ["Entrega em março"]),
                    .actions(id: "actions", title: "Ações", items: [MeetingActionItem(text: "Revisar plano", assignee: "Ana", dueDate: "2027-01-10")]),
                ]
            ),
            chapters: [MeetingChapter(title: "Abertura", startTime: 0), MeetingChapter(title: "Próximos passos", startTime: 9)],
            folderId: folderID,
            isProcessingCompleted: true,
            expectedParticipants: ["Ana", "Bruno", "Você"]
        )
        let interview = MeetingSession(
            id: interviewID,
            title: "Entrevista técnica",
            sessionType: .interview,
            startedAt: Date(timeIntervalSince1970: 1_800_100_000),
            endedAt: Date(timeIntervalSince1970: 1_800_102_700),
            turns: (0..<30).map { index in
                MeetingTurn(
                    source: index.isMultiple(of: 2) ? .microphone : .systemAudio,
                    speakerName: index.isMultiple(of: 2) ? "Você" : "Outros na chamada",
                    text: "Pergunta e resposta \(index)",
                    startTime: Double(index * 10),
                    endTime: Double(index * 10 + 8)
                )
            },
            isProcessingCompleted: true
        )
        let processing = MeetingSession(
            id: processingID,
            title: "Reunião ainda processando",
            startedAt: Date(timeIntervalSince1970: 1_800_200_000),
            endedAt: Date(timeIntervalSince1970: 1_800_200_300),
            turns: [MeetingTurn(source: .microphone, speakerName: "Você", text: "Trecho parcial", startTime: 0, endTime: 2)],
            folderId: folderID,
            isProcessingCompleted: false
        )
        return [planning, interview, processing]
    }

    private func toolCall(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": name, "arguments": arguments],
        ]
    }
}
