import AVFoundation
import Foundation

/// Exporta a gravação de uma reunião como um arquivo de áudio comum (`.m4a`, AAC), com o
/// microfone e o áudio do sistema mixados numa faixa só: o mesmo que o player da revisão toca.
///
/// Só lê os `.caf` da sessão; nada na pasta da reunião é alterado. O arquivo é escrito primeiro
/// numa pasta temporária e só vai para o destino quando está completo e fechado, para que uma
/// falha no meio não deixe no lugar escolhido um `.m4a` truncado com cara de inteiro.
enum MeetingAudioExporter {
    /// Extensão do arquivo exportado.
    nonisolated static let fileExtension = "m4a"

    /// Faixas da sessão que entram na exportação, com a mesma escolha do player da revisão: o
    /// microfone sem eco quando existe (senão o `microphone.caf` bruto) e o áudio do sistema.
    /// Só devolve arquivos que existem em disco.
    static func sourceURLs(
        for session: MeetingSession,
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        func existing(_ name: String?) -> URL? {
            guard let name else { return nil }
            let url = directory.appendingPathComponent(name)
            return fileManager.fileExists(atPath: url.path) ? url : nil
        }
        let microphone = existing(session.cleanMicFile) ?? existing(session.audioFiles[.microphone])
        let system = existing(session.audioFiles[.systemAudio])
        return [microphone, system].compactMap { $0 }
    }

    /// Nome sugerido para o arquivo, com extensão (ex.: "2026-06-21 Entrevista.m4a").
    static func suggestedFileName(for session: MeetingSession) -> String {
        MeetingExporter.suggestedFileName(for: session) + "." + fileExtension
    }

    /// Mixa `sources` e grava o resultado em `destination`, substituindo um arquivo que já esteja
    /// lá. Bloqueante e sem estado: chamar fora da main thread.
    nonisolated static func export(
        sources: [URL],
        to destination: URL,
        fileManager: FileManager = .default
    ) throws {
        // Pasta de trabalho no contêiner do app, no mesmo volume da biblioteca.
        let workspace = fileManager.temporaryDirectory
            .appendingPathComponent("voiz-audio-export-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workspace) }

        // A mixagem lê um retrato das faixas, não os arquivos da reunião. "Remover eco" e o
        // reprocessamento reescrevem o `microphone-clean.caf`, e podem ser disparados enquanto a
        // exportação roda; com o retrato, o que está sendo lido não muda no meio. No APFS a cópia
        // é um clone: instantânea e sem ocupar espaço.
        let snapshot = try sources.enumerated().map { index, source in
            let copy = workspace.appendingPathComponent("source-\(index)")
                .appendingPathExtension(source.pathExtension)
            try fileManager.copyItem(at: source, to: copy)
            return copy
        }

        // O arquivo novo nasce, quando o sistema oferece, na pasta de troca do volume do destino,
        // para a substituição ser uma troca atômica. Senão, fica na pasta de trabalho.
        let replacementDirectory = try? fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination,
            create: true
        )
        defer { if let replacementDirectory { try? fileManager.removeItem(at: replacementDirectory) } }
        let output = (replacementDirectory ?? workspace)
            .appendingPathComponent("voiz-audio-export")
            .appendingPathExtension(fileExtension)

        try mix(sources: snapshot, into: output)

        if fileManager.fileExists(atPath: destination.path) {
            // O painel de salvar já confirmou a substituição. A troca é atômica: se falhar (disco
            // cheio, volume diferente), o arquivo que estava no destino continua lá, inteiro.
            _ = try fileManager.replaceItemAt(destination, withItemAt: output)
        } else {
            try fileManager.moveItem(at: output, to: destination)
        }
    }

    /// Soma as faixas amostra a amostra e grava AAC mono na taxa das faixas. Faixas de duração
    /// diferente são completadas com silêncio até a mais longa, como no player.
    ///
    /// Lê em blocos de ~4 s em vez de carregar a reunião inteira: uma call de 80 min em Float32
    /// ocuparia ~300 MB por faixa.
    nonisolated static func mix(sources: [URL], into output: URL) throws {
        let blockFrames: AVAudioFrameCount = 65_536
        let readers = try sources.map { try TrackReader(url: $0, blockFrames: blockFrames) }

        let totalFrames = readers.map(\.length).max() ?? 0
        guard totalFrames > 0, let sampleRate = readers.first?.sampleRate else {
            throw MeetingAudioExportError.noAudio
        }
        guard readers.allSatisfy({ abs($0.sampleRate - sampleRate) < 1 }) else {
            throw MeetingAudioExportError.unsupportedFormat
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let file = try AVAudioFile(
            forWriting: output,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let block = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: blockFrames),
              let mixed = block.floatChannelData?[0] else {
            throw MeetingAudioExportError.unsupportedFormat
        }

        var written: AVAudioFramePosition = 0
        while written < totalFrames {
            let count = Int(min(AVAudioFramePosition(blockFrames), totalFrames - written))
            mixed.update(repeating: 0, count: count)
            for reader in readers {
                try reader.add(frames: count, into: mixed)
            }
            // A soma de duas faixas pode passar de 1.0 quando as duas falam alto juntas. Limita
            // aqui para o encoder receber amostras dentro da escala.
            for index in 0..<count {
                mixed[index] = min(1, max(-1, mixed[index]))
            }
            block.frameLength = AVAudioFrameCount(count)
            try file.write(from: block)
            written += AVAudioFramePosition(count)
        }
        // Fecha antes de mover: o AAC só fica válido depois que o contêiner é finalizado.
        file.close()
    }
}

nonisolated enum MeetingAudioExportError: Error, LocalizedError, Equatable, Sendable {
    /// Nenhuma faixa da sessão existe em disco, ou todas estão vazias.
    case noAudio
    /// As faixas não estão no formato canônico de reunião (PCM com a mesma taxa).
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .noAudio:
            String(localized: "Esta reunião não tem áudio gravado para salvar.")
        case .unsupportedFormat:
            String(localized: "O áudio desta reunião está num formato que não pode ser exportado.")
        }
    }
}

/// Lê uma faixa em blocos, já como Float32 mono, e soma no buffer de mixagem. Quando a faixa
/// acaba antes das outras, simplesmente não soma nada (silêncio).
private nonisolated final class TrackReader {
    let length: AVAudioFramePosition
    let sampleRate: Double

    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    private let channelCount: Int

    init(url: URL, blockFrames: AVAudioFrameCount) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
            throw MeetingAudioExportError.unsupportedFormat
        }
        self.file = file
        self.buffer = buffer
        self.length = file.length
        self.sampleRate = format.sampleRate
        self.channelCount = Int(format.channelCount)
    }

    /// Soma os próximos `frames` quadros da faixa em `target`. Uma leitura devolve *até* o pedido,
    /// então repete até completar; para quando o arquivo acaba ou quando uma leitura não avança.
    func add(frames: Int, into target: UnsafeMutablePointer<Float>) throws {
        var offset = 0
        while offset < frames, file.framePosition < file.length {
            let wanted = AVAudioFrameCount(frames - offset)
            try file.read(into: buffer, frameCount: wanted)
            let read = Int(buffer.frameLength)
            guard read > 0, let channels = buffer.floatChannelData else { break }

            // Faixas canônicas são mono. Se vier mais de um canal, entra a média deles.
            let scale = 1 / Float(channelCount)
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for index in 0..<read {
                    target[offset + index] += samples[index] * scale
                }
            }
            offset += read
        }
    }
}
