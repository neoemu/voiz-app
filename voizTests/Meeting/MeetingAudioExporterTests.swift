import AVFoundation
import Foundation
import Testing

/// "Salvar áudio…" da reunião: mixa microfone e áudio do sistema num `.m4a` só.
///
/// Áudio sintético e determinístico: um tom em cada faixa, em trechos diferentes, para dar para
/// ver no arquivo exportado que as duas entraram e que a mais curta foi completada com silêncio.
/// O AAC é com perdas, então as checagens são de energia por trecho, com margem nas bordas por
/// causa do atraso do encoder.
@Suite("Reunião — salvar o áudio da gravação")
struct MeetingAudioExporterTests {

    private static let sampleRate: Double = 16_000

    private static func makeDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("voiz-audio-export-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Tom de 440 Hz com amplitude 0.3 dentro de `range` (segundos) e silêncio fora.
    private static func tone(seconds: Double, in range: Range<Double>) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { index in
            let t = Double(index) / sampleRate
            guard range.contains(t) else { return 0 }
            return Float(sin(2 * Double.pi * 440 * t) * 0.3)
        }
    }

    /// Escreve no formato canônico das reuniões: Float32, mono, 16 kHz.
    private static func writeCaf(_ samples: [Float], to url: URL, sampleRate: Double = sampleRate) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer {
            buffer.floatChannelData!.pointee.update(from: $0.baseAddress!, count: samples.count)
        }
        try file.write(from: buffer)
    }

    /// Lê o arquivo exportado inteiro, em laço (uma leitura devolve *até* a capacidade).
    private static func read(_ url: URL) throws -> (samples: [Float], format: AVAudioFormat) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536)!
        var samples: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let read = Int(buffer.frameLength)
            guard read > 0 else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: read))
        }
        return (samples, file.processingFormat)
    }

    private static func rms(_ samples: [Float], from: Double, to: Double) -> Float {
        let a = min(samples.count, Int(from * sampleRate))
        let b = min(samples.count, Int(to * sampleRate))
        guard b > a else { return 0 }
        let sum = samples[a..<b].reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(b - a)).squareRoot()
    }

    @Test("Mixa microfone e sistema num m4a mono com a duração da faixa mais longa")
    func mixesBothTracksIntoOneFile() throws {
        let dir = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Microfone: fala de 0 a 1 s e acaba em 2 s. Sistema: fala de 2 a 3 s e vai até 4 s.
        let micURL = dir.appendingPathComponent("microphone.caf")
        let systemURL = dir.appendingPathComponent("system-audio.caf")
        try Self.writeCaf(Self.tone(seconds: 2, in: 0..<1), to: micURL)
        try Self.writeCaf(Self.tone(seconds: 4, in: 2..<3), to: systemURL)

        let destination = dir.appendingPathComponent("Reunião.m4a")
        try MeetingAudioExporter.export(sources: [micURL, systemURL], to: destination)

        let (samples, format) = try Self.read(destination)
        #expect(format.channelCount == 1)
        #expect(abs(format.sampleRate - Self.sampleRate) < 1)
        // O AAC trabalha em quadros de 1024 amostras; a duração bate com a faixa mais longa.
        let seconds = Double(samples.count) / Self.sampleRate
        #expect(abs(seconds - 4) < 0.2)

        // As duas falas estão no arquivo, cada uma no seu tempo…
        #expect(Self.rms(samples, from: 0.3, to: 0.7) > 0.1)
        #expect(Self.rms(samples, from: 2.3, to: 2.7) > 0.1)
        // …e entre elas, e depois da última, é silêncio.
        #expect(Self.rms(samples, from: 1.3, to: 1.7) < 0.02)
        #expect(Self.rms(samples, from: 3.3, to: 3.7) < 0.02)

        // Só leitura: as faixas da reunião continuam lá, e nada sobra além do exportado.
        #expect(FileManager.default.fileExists(atPath: micURL.path))
        #expect(FileManager.default.fileExists(atPath: systemURL.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(leftovers == ["Reunião.m4a", "microphone.caf", "system-audio.caf"])
    }

    @Test("Substitui um arquivo que já estava no destino")
    func replacesExistingDestination() throws {
        let dir = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let micURL = dir.appendingPathComponent("microphone.caf")
        try Self.writeCaf(Self.tone(seconds: 1, in: 0..<1), to: micURL)
        let destination = dir.appendingPathComponent("saida.m4a")
        try Data("antigo".utf8).write(to: destination)

        try MeetingAudioExporter.export(sources: [micURL], to: destination)

        let (samples, _) = try Self.read(destination)
        #expect(Self.rms(samples, from: 0.3, to: 0.7) > 0.1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(leftovers == ["microphone.caf", "saida.m4a"])
    }

    @Test("Sem faixas não cria arquivo nenhum")
    func noSourcesThrowsAndWritesNothing() throws {
        let dir = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let destination = dir.appendingPathComponent("saida.m4a")
        #expect(throws: MeetingAudioExportError.noAudio) {
            try MeetingAudioExporter.export(sources: [], to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("Falha na mixagem preserva o arquivo que já estava no destino")
    func failurePreservesExistingDestination() throws {
        let dir = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Taxas diferentes não são somáveis amostra a amostra: a exportação recusa.
        let micURL = dir.appendingPathComponent("microphone.caf")
        let systemURL = dir.appendingPathComponent("system-audio.caf")
        try Self.writeCaf(Self.tone(seconds: 1, in: 0..<1), to: micURL)
        try Self.writeCaf([Float](repeating: 0, count: 48_000), to: systemURL, sampleRate: 48_000)

        let destination = dir.appendingPathComponent("saida.m4a")
        let previous = Data("antigo".utf8)
        try previous.write(to: destination)

        #expect(throws: MeetingAudioExportError.unsupportedFormat) {
            try MeetingAudioExporter.export(sources: [micURL, systemURL], to: destination)
        }
        #expect(try Data(contentsOf: destination) == previous)
    }

    @Test("Usa a faixa de microfone sem eco quando existe, como o player")
    func prefersCleanMicrophoneTrack() throws {
        let dir = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = MeetingSession(
            audioFiles: [.microphone: "microphone.caf", .systemAudio: "system-audio.caf"],
            cleanMicFile: "microphone-clean.caf"
        )
        let silence = [Float](repeating: 0, count: 1_600)
        try Self.writeCaf(silence, to: dir.appendingPathComponent("microphone.caf"))
        try Self.writeCaf(silence, to: dir.appendingPathComponent("system-audio.caf"))

        // Sem a faixa limpa em disco, cai no microfone bruto.
        #expect(MeetingAudioExporter.sourceURLs(for: session, in: dir).map(\.lastPathComponent)
                == ["microphone.caf", "system-audio.caf"])

        try Self.writeCaf(silence, to: dir.appendingPathComponent("microphone-clean.caf"))
        #expect(MeetingAudioExporter.sourceURLs(for: session, in: dir).map(\.lastPathComponent)
                == ["microphone-clean.caf", "system-audio.caf"])

        // Faixa ausente fica de fora em vez de quebrar a exportação.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("system-audio.caf"))
        #expect(MeetingAudioExporter.sourceURLs(for: session, in: dir).map(\.lastPathComponent)
                == ["microphone-clean.caf"])
    }

    @Test("Nome sugerido segue o do Markdown, com extensão m4a")
    func suggestedFileNameUsesMarkdownStem() {
        let session = MeetingSession(title: "Entrevista: candidato/vaga")
        let name = MeetingAudioExporter.suggestedFileName(for: session)
        #expect(name == MeetingExporter.suggestedFileName(for: session) + ".m4a")
        #expect(!name.contains("/"))
        #expect(!name.contains(":"))
    }
}
