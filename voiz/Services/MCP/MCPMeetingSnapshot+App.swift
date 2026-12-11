import Foundation

/// Mapeamento do modelo do app para o snapshot allowlisted do MCP. Fica fora de `Core/` porque
/// depende de `MeetingSession`, `MeetingFolder` e `MeetingParticipantMemory`, que só existem no
/// app; o núcleo em `Core/` também compila no servidor Linux (`mcp-server/`).
extension MCPMeetingSnapshot {
    /// A captura acontece no MainActor, onde vive o store. O snapshot resultante contém somente
    /// DTOs Sendable em allowlist e pode ser pesquisado/serializado numa tarefa de utility.
    @MainActor
    init(sessions: [MeetingSession], folders: [MeetingFolder]) {
        let mappedFolders = folders.map {
            Folder(
                id: $0.id,
                name: $0.name,
                details: $0.details,
                expectedParticipants: MeetingParticipantMemory.normalizeExpectedParticipants($0.expectedParticipants ?? [])
            )
        }
        let knownPeople = MeetingParticipantMemory.knownPeople(from: sessions, folders: folders, limit: nil)
        let mappedSessions = sessions.map { session in
            Session(
                id: session.id,
                title: session.title,
                type: session.sessionType.rawValue,
                startedAt: session.startedAt,
                endedAt: session.endedAt,
                duration: session.duration,
                notes: session.notes,
                speakers: session.speakers.map {
                    Speaker(id: $0.id, name: $0.name, source: $0.source.rawValue)
                },
                turns: session.turns.map {
                    Turn(
                        id: $0.id,
                        speakerID: $0.speakerId,
                        speakerName: $0.speakerName,
                        source: $0.source.rawValue,
                        text: $0.text,
                        startTime: $0.startTime,
                        endTime: $0.endTime
                    )
                },
                summary: session.summary.map { summary in
                    Summary(
                        title: summary.title,
                        sections: summary.sections.map { section in
                            let kind: SummarySection.Kind
                            switch section.kind {
                            case .paragraph: kind = .paragraph
                            case .bullets: kind = .bullets
                            case .actionItems: kind = .actionItems
                            }
                            return SummarySection(
                                id: section.id,
                                title: section.title,
                                kind: kind,
                                paragraph: section.paragraph,
                                bullets: section.bullets,
                                actionItems: section.actionItems.map {
                                    ActionItem(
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
                chapters: (session.chapters ?? []).map {
                    Chapter(id: $0.id, title: $0.title, startTime: $0.startTime)
                },
                talkTime: session.talkTimeStats.map {
                    TalkTime(speakerName: $0.speakerName, seconds: $0.duration, fraction: $0.fraction)
                },
                folderID: session.folderId,
                isProcessingCompleted: session.isProcessingCompleted,
                expectedParticipants: MeetingParticipantMemory.normalizeExpectedParticipants(session.expectedParticipants ?? [])
            )
        }
        self.init(mappedSessions: mappedSessions, mappedFolders: mappedFolders, knownPeople: knownPeople)
    }

    /// Captura cooperativa para o servidor. Diferente do initializer síncrono usado em testes,
    /// esta versão cede o MainActor durante históricos grandes e observa cancelamento. Assim uma
    /// primeira consulta não congela a interface enquanto transforma a allowlist.
    @MainActor
    static func capture(
        sessions: [MeetingSession],
        folders: [MeetingFolder],
        isCurrent: @MainActor () -> Bool = { true }
    ) async throws -> MCPMeetingSnapshot {
        func checkCaptureState() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }

        var mappedFolders: [Folder] = []
        mappedFolders.reserveCapacity(folders.count)
        for (index, folder) in folders.enumerated() {
            if index.isMultiple(of: 128) {
                try checkCaptureState()
                await Task.yield()
            }
            mappedFolders.append(
                Folder(
                    id: folder.id,
                    name: folder.name,
                    details: folder.details,
                    expectedParticipants: MeetingParticipantMemory.normalizeExpectedParticipants(folder.expectedParticipants ?? [])
                )
            )
        }

        var mappedSessions: [Session] = []
        mappedSessions.reserveCapacity(sessions.count)
        for (sessionIndex, session) in sessions.enumerated() {
            if sessionIndex.isMultiple(of: 8) {
                try checkCaptureState()
                await Task.yield()
            }

            var mappedSpeakers: [Speaker] = []
            mappedSpeakers.reserveCapacity(session.speakers.count)
            for speaker in session.speakers {
                mappedSpeakers.append(
                    Speaker(id: speaker.id, name: speaker.name, source: speaker.source.rawValue)
                )
            }

            var mappedTurns: [Turn] = []
            mappedTurns.reserveCapacity(session.turns.count)
            for (turnIndex, turn) in session.turns.enumerated() {
                if turnIndex.isMultiple(of: 256) {
                    try checkCaptureState()
                    await Task.yield()
                }
                mappedTurns.append(
                    Turn(
                        id: turn.id,
                        speakerID: turn.speakerId,
                        speakerName: turn.speakerName,
                        source: turn.source.rawValue,
                        text: turn.text,
                        startTime: turn.startTime,
                        endTime: turn.endTime
                    )
                )
            }

            var mappedSummary: Summary?
            if let summary = session.summary {
                var mappedSections: [SummarySection] = []
                mappedSections.reserveCapacity(summary.sections.count)
                for (sectionIndex, section) in summary.sections.enumerated() {
                    if sectionIndex.isMultiple(of: 64) {
                        try checkCaptureState()
                        await Task.yield()
                    }
                    let kind: SummarySection.Kind
                    switch section.kind {
                    case .paragraph: kind = .paragraph
                    case .bullets: kind = .bullets
                    case .actionItems: kind = .actionItems
                    }

                    var mappedActions: [ActionItem] = []
                    mappedActions.reserveCapacity(section.actionItems.count)
                    for (actionIndex, item) in section.actionItems.enumerated() {
                        if actionIndex.isMultiple(of: 256) {
                            try checkCaptureState()
                            await Task.yield()
                        }
                        mappedActions.append(
                            ActionItem(
                                id: item.id,
                                text: item.text,
                                assignee: item.assignee,
                                dueDate: item.dueDate,
                                done: item.done
                            )
                        )
                    }
                    mappedSections.append(
                        SummarySection(
                            id: section.id,
                            title: section.title,
                            kind: kind,
                            paragraph: section.paragraph,
                            bullets: section.bullets,
                            actionItems: mappedActions
                        )
                    )
                }
                mappedSummary = Summary(title: summary.title, sections: mappedSections)
            }

            var mappedChapters: [Chapter] = []
            mappedChapters.reserveCapacity(session.chapters?.count ?? 0)
            for chapter in session.chapters ?? [] {
                mappedChapters.append(
                    Chapter(id: chapter.id, title: chapter.title, startTime: chapter.startTime)
                )
            }

            mappedSessions.append(
                Session(
                    id: session.id,
                    title: session.title,
                    type: session.sessionType.rawValue,
                    startedAt: session.startedAt,
                    endedAt: session.endedAt,
                    duration: session.duration,
                    notes: session.notes,
                    speakers: mappedSpeakers,
                    turns: mappedTurns,
                    summary: mappedSummary,
                    chapters: mappedChapters,
                    talkTime: session.talkTimeStats.map {
                        TalkTime(speakerName: $0.speakerName, seconds: $0.duration, fraction: $0.fraction)
                    },
                    folderID: session.folderId,
                    isProcessingCompleted: session.isProcessingCompleted,
                    expectedParticipants: MeetingParticipantMemory.normalizeExpectedParticipants(session.expectedParticipants ?? [])
                )
            )
        }
        try checkCaptureState()
        let knownPeople = MeetingParticipantMemory.knownPeople(from: sessions, folders: folders, limit: nil)
        return MCPMeetingSnapshot(
            mappedSessions: mappedSessions,
            mappedFolders: mappedFolders,
            knownPeople: knownPeople
        )
    }
}
