import Foundation

/// Pessoa conhecida pelo histórico de reuniões, exposta pela tool `list_known_people`.
nonisolated struct MeetingKnownPerson: Equatable, Sendable {
    var name: String
    var meetingCount: Int
    var hasVoiceProfile: Bool
}

/// Normalização de nomes de participantes compartilhada pelo app e pelo servidor MCP de backup.
///
/// Mora em `Core/` porque o protocolo MCP valida nomes de falantes e listas de participantes
/// esperados com as mesmas regras do app. `MeetingParticipantMemory` delega para cá, então existe
/// uma única fonte para o que conta como rótulo genérico ("Você", "Participante 2", "S1"...).
nonisolated enum MeetingParticipantNames {
    private static let exactGenericLabels: Set<String> = [
        // "Você" across supported locales
        "voce", "you", "tu", "vous", "du", "あなた", "你",
        // "Outros na chamada" across supported locales
        "outros na chamada",
        "others on the call",
        "otros en la llamada",
        "autres participants a l'appel",
        "andere im anruf",
        "通話中の他の参加者",
        "通话中的其他人",
        // Generic group / unassigned labels
        "outros", "others", "otros", "autres", "andere",
        "eles", "them", "ellos",
        "participantes", "participante",
        "participants", "participant",
        "teilnehmende", "teilnehmer", "teilnehmerin",
        "参加者", "参与者", "参会人", "参会者",
        "speaker", "falante", "hablante",
        "intervenant", "intervenante", "locuteur", "locutrice",
        "sprecher", "sprecherin",
        "話者", "发言人", "说话人",
        "desconhecido", "unknown", "desconocido",
        "inconnu", "inconnue", "unbekannt", "不明", "未知"
    ]

    static func canonicalKey(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func isGenericSpeakerLabel(_ name: String) -> Bool {
        let key = name
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !key.isEmpty else { return true }
        if exactGenericLabels.contains(key) { return true }
        if key.range(of: #"^s\d{1,3}$"#, options: .regularExpression) != nil { return true }
        if key.range(
            of: #"^(participante|participant|speaker|falante|teilnehmer|teilnehmerin|teilnehmende|sprecher|sprecherin|hablante|intervenant|intervenante|locuteur|locutrice|参加者|話者|参与者|参会人|参会者|发言人|说话人)[\s_-]*\d+$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return false
    }

    static func normalizeExpectedParticipants(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in names {
            let cleaned = raw
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= 120 else { continue }
            guard !isGenericSpeakerLabel(cleaned) else { continue }
            let key = canonicalKey(cleaned)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(cleaned)
        }
        return result
    }
}
