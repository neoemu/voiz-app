import Dispatch
import Foundation
import VoizMCPCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// Log de uma linha em stderr. Nunca recebe token, chave nem conteúdo de reunião.
public enum ServerLog {
    public static func info(_ message: String) {
        write("info", message)
    }

    public static func error(_ message: String) {
        write("erro", message)
    }

    private static func write(_ level: String, _ message: String) {
        let line = "\(Date().formatted(.iso8601)) [\(level)] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}

extension ServerConfiguration.Source {
    public func makeBackupSource() -> any BackupSource {
        switch self {
        case .directory(let url):
            return DirectoryBackupSource(root: url)
        case .s3(let location):
            return S3BackupSource(location: location)
        }
    }
}

/// Liga o store, o processador e o listener e mantém o snapshot atualizado em segundo plano.
public final class ServerRuntime: Sendable {
    public let configuration: ServerConfiguration
    public let store: BackupSnapshotStore
    public let server: MCPHTTPServer

    public init(configuration: ServerConfiguration, source: (any BackupSource)? = nil) {
        self.configuration = configuration
        self.store = BackupSnapshotStore(source: source ?? configuration.source.makeBackupSource())
        self.server = MCPHTTPServer(processor: MCPRequestProcessor(
            allowedHosts: configuration.allowedHosts,
            token: configuration.token,
            store: store
        ))
    }

    /// Abre a porta antes do primeiro download: enquanto o snapshot não carrega, as tools respondem
    /// 503 com Retry-After e `initialize`/`tools/list` já funcionam.
    public func run() async throws {
        ServerLog.info("voiz-mcp-server \(MCPRequestProcessor.identity.version): \(configuration.summary)")
        try await server.start(host: configuration.host, port: configuration.port)
        let refresher = Task { await refreshLoop() }
        defer { refresher.cancel() }
        try await server.waitUntilClosed()
    }

    public func shutdown() async {
        await server.shutdown()
    }

    /// SIGTERM (systemd, `docker stop`) e SIGINT fecham o listener; `run()` então retorna. Guarde as
    /// fontes devolvidas enquanto o servidor roda.
    public func shutdownOnSignals(_ numbers: [Int32] = [SIGTERM, SIGINT]) -> [any DispatchSourceSignal] {
        numbers.map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in
                ServerLog.info("sinal \(number) recebido, encerrando")
                Task { await self.shutdown() }
            }
            source.resume()
            return source
        }
    }

    /// Primeira carga com espera crescente (5s, 10s, 20s... até o intervalo configurado); depois,
    /// uma checagem do índice a cada intervalo.
    func refreshLoop() async {
        var retryDelay: TimeInterval = 5
        while !Task.isCancelled {
            let loaded = await refreshOnce()
            let delay: TimeInterval
            if loaded {
                retryDelay = 5
                delay = configuration.refreshInterval
            } else {
                delay = min(retryDelay, configuration.refreshInterval)
                retryDelay = min(retryDelay * 2, configuration.refreshInterval)
            }
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    /// Devolve `true` quando há um snapshot no ar depois da tentativa.
    func refreshOnce() async -> Bool {
        do {
            switch try await store.refresh() {
            case .unchanged:
                break
            case .updated(let snapshotID, let report, let downloadedBlobs):
                ServerLog.info(
                    "snapshot \(snapshotID) carregado: \(report.meetings) reuniões, \(report.folders) pastas, "
                        + "\(report.hiddenMeetings) ocultas, \(report.unreadableMeetings) ilegíveis, "
                        + "\(downloadedBlobs) arquivos baixados"
                )
            }
        } catch {
            let keeping = await store.snapshotID.map { " (mantendo o snapshot \($0))" } ?? ""
            ServerLog.error("falha ao atualizar o backup: \(Self.describe(error))\(keeping)")
        }
        return await store.snapshot != nil
    }

    /// Só os erros do próprio servidor têm texto conhecido; para os demais (rede, decodificação),
    /// basta o tipo e a descrição curta, que não carregam token nem conteúdo do backup.
    static func describe(_ error: Error) -> String {
        if let error = error as? BackupSnapshotStore.RefreshError { return error.description }
        if let error = error as? BackupSourceError { return error.description }
        if let error = error as? MCPBackupLibrary.LoadError { return String(describing: error) }
        if let error = error as? URLError { return "erro de rede (\(error.code.rawValue))" }
        return String(describing: type(of: error))
    }
}
