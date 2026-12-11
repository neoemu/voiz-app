import Foundation
import VoizMCPServerKit

let configuration: ServerConfiguration
do {
    configuration = try ServerConfiguration.fromEnvironment()
} catch {
    ServerLog.error("configuração inválida: \(error)")
    exit(78) // EX_CONFIG
}

let runtime = ServerRuntime(configuration: configuration)
let signalSources = runtime.shutdownOnSignals()

do {
    try await runtime.run()
    await runtime.shutdown()
    withExtendedLifetime(signalSources) {}
    ServerLog.info("encerrado")
    exit(0)
} catch {
    ServerLog.error("não foi possível iniciar o servidor: \(error)")
    exit(1)
}
