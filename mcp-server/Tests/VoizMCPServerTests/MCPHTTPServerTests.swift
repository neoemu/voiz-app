import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing
@testable import VoizMCPServerKit

/// Cliente TCP cru: manda bytes exatos e lê até o servidor fechar.
enum RawClient {
    final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let received = NIOLockedValueBox(Data())
        let closed: EventLoopPromise<Void>

        init(closed: EventLoopPromise<Void>) {
            self.closed = closed
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                received.withLockedValue { $0.append(contentsOf: bytes) }
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            closed.succeed(())
        }
    }

    static func exchange(
        _ payload: Data,
        port: Int,
        halfClose: Bool = false,
        group: EventLoopGroup
    ) async throws -> Data {
        try await exchange(chunks: [payload], port: port, halfClose: halfClose, group: group)
    }

    static func exchange(
        chunks: [Data],
        port: Int,
        halfClose: Bool = false,
        group: EventLoopGroup
    ) async throws -> Data {
        let closed = group.next().makePromise(of: Void.self)
        let collector = Collector(closed: closed)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(collector)
                }
            }
            .connect(host: "127.0.0.1", port: port)
            .get()
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { try await Task.sleep(for: .milliseconds(50)) }
            var buffer = channel.allocator.buffer(capacity: chunk.count)
            buffer.writeBytes(chunk)
            try? await channel.writeAndFlush(buffer).get()
        }
        if halfClose {
            try? await channel.close(mode: .output).get()
        }
        try await closed.futureResult.get()
        return collector.received.withLockedValue { $0 }
    }

    static func request(body: Data, port: Int, token: String = Requests.token, host: String? = nil) -> Data {
        var head = "POST /mcp HTTP/1.1\r\n"
        head += "Host: \(host ?? "127.0.0.1:\(port)")\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Accept: application/json, text/event-stream\r\n"
        head += "Authorization: Bearer \(token)\r\n"
        head += "Content-Length: \(body.count)\r\n\r\n"
        return Data(head.utf8) + body
    }
}

@Suite(.serialized) struct MCPHTTPServerTests {
    private func withServer(_ body: (Int, EventLoopGroup) async throws -> Void) async throws {
        let store = BackupSnapshotStore(source: InMemoryBackupSource(Fixtures.standardBackup()))
        _ = try await store.refresh()
        // A porta só é conhecida depois do bind, então a allowlist aceita qualquer porta local do teste
        // por meio de um Host fixo enviado pelo cliente.
        let processor = MCPRequestProcessor(allowedHosts: ["voiz-test:1"], token: Requests.token, store: store)
        let server = MCPHTTPServer(processor: processor, threads: 1)
        let address = try await server.start(host: "127.0.0.1", port: 0)
        let port = try #require(address?.port)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            try await body(port, clientGroup)
        } catch {
            try? await clientGroup.shutdownGracefully()
            await server.shutdown()
            throw error
        }
        try? await clientGroup.shutdownGracefully()
        await server.shutdown()
    }

    @Test func servesInitializeOverTCPAndClosesTheConnection() async throws {
        try await withServer { port, group in
            let raw = try await RawClient.exchange(
                RawClient.request(body: Fixtures.json(Requests.initialize), port: port, host: "voiz-test:1"),
                port: port,
                group: group
            )
            let response = try ParsedResponse(raw)
            #expect(response.status == 200)
            #expect(response.headers["connection"] == "close")
            #expect(response.headers["content-type"] == "application/json")
            let result = response.json["result"] as? [String: Any]
            #expect((result?["serverInfo"] as? [String: Any])?["name"] as? String == "voiz-backup")
        }
    }

    @Test func requestSplitAcrossWritesIsAssembled() async throws {
        try await withServer { port, group in
            let body = Fixtures.json(Requests.call("search_meetings", ["query": "Aurora"]))
            let request = RawClient.request(body: body, port: port, host: "voiz-test:1")
            let chunks = [request.prefix(20), request.dropFirst(20).prefix(100), request.dropFirst(120)].map { Data($0) }
            let raw = try await RawClient.exchange(chunks: chunks, port: port, group: group)
            let response = try ParsedResponse(raw)
            #expect(response.status == 200)
            #expect(response.toolText?.contains("Planejamento trimestral") == true)
        }
    }

    @Test func wrongHostIsRejectedBeforeAuthentication() async throws {
        try await withServer { port, group in
            let raw = try await RawClient.exchange(
                RawClient.request(body: Fixtures.json(Requests.initialize), port: port, token: "wrong"),
                port: port,
                group: group
            )
            #expect(try ParsedResponse(raw).status == 403)
        }
    }

    @Test func oversizedBodyIsRefused() async throws {
        try await withServer { port, group in
            var head = "POST /mcp HTTP/1.1\r\nHost: voiz-test:1\r\nContent-Type: application/json\r\n"
            head += "Content-Length: \(10_000_000)\r\n\r\n"
            let raw = try await RawClient.exchange(Data(head.utf8), port: port, group: group)
            #expect(try ParsedResponse(raw).status == 413)
        }
    }

    @Test func truncatedRequestGets400WhenTheClientStopsSending() async throws {
        try await withServer { port, group in
            let head = "POST /mcp HTTP/1.1\r\nHost: voiz-test:1\r\nContent-Length: 50\r\n\r\n{\"jsonrpc\""
            let raw = try await RawClient.exchange(Data(head.utf8), port: port, halfClose: true, group: group)
            #expect(try ParsedResponse(raw).status == 400)
        }
    }

    @Test func runtimeLogsNoSecrets() {
        let error = BackupSourceError.accessDenied(403)
        #expect(ServerRuntime.describe(error) == error.description)
        // Erros desconhecidos viram só o nome do tipo, sem a descrição (que pode citar caminhos).
        struct UnexpectedFailure: Error, CustomStringConvertible {
            var description: String { "segredo-que-nao-pode-aparecer" }
        }
        #expect(ServerRuntime.describe(UnexpectedFailure()) == "UnexpectedFailure")
    }
}
