import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import VoizMCPCore

/// Servidor TCP mínimo para o Streamable HTTP do MCP, com as mesmas regras do listener do app:
/// uma requisição por conexão (sem keep-alive nem pipelining), parser e limites de
/// `MCPHTTPTransport`, prazos absolutos de leitura, processamento e escrita e no máximo 16
/// conexões simultâneas.
public final class MCPHTTPServer: Sendable {
    public static let maximumClients = 16
    static let readDeadline: TimeAmount = .seconds(10)
    static let processingTimeout: TimeAmount = .seconds(30)
    static let writeTimeout: TimeAmount = .seconds(10)

    private let processor: MCPRequestProcessor
    private let group: MultiThreadedEventLoopGroup
    private let activeClients = NIOLockedValueBox(0)
    private let channel: NIOLockedValueBox<Channel?> = NIOLockedValueBox(nil)
    private let isShutDown = NIOLockedValueBox(false)

    public init(processor: MCPRequestProcessor, threads: Int = 2) {
        self.processor = processor
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: max(1, threads))
    }

    /// Abre a porta e devolve o endereço efetivo (útil com porta 0 nos testes).
    @discardableResult
    public func start(host: String, port: Int) async throws -> SocketAddress? {
        let processor = self.processor
        let activeClients = self.activeClients
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.maxMessagesPerRead, value: 4)
            // Um cliente que fecha só o envio (shutdown de escrita) ainda recebe a resposta; se fechar
            // antes de completar a requisição, recebe 400 em vez de um fechamento mudo.
            .childChannelOption(.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                let admitted = activeClients.withLockedValue { count -> Bool in
                    guard count < Self.maximumClients else { return false }
                    count += 1
                    return true
                }
                guard admitted else {
                    return channel.close()
                }
                channel.closeFuture.whenComplete { _ in
                    activeClients.withLockedValue { $0 -= 1 }
                }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(MCPConnectionHandler(processor: processor))
                }
            }
        let bound = try await bootstrap.bind(host: host, port: port).get()
        channel.withLockedValue { $0 = bound }
        return bound.localAddress
    }

    /// Fica bloqueado até o canal do servidor fechar.
    public func waitUntilClosed() async throws {
        guard let bound = channel.withLockedValue({ $0 }) else { return }
        try await bound.closeFuture.get()
    }

    /// Pode ser chamado mais de uma vez (sinal e fim de `run()`); só a primeira chamada age.
    public func shutdown() async {
        let first = isShutDown.withLockedValue { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        if let bound = channel.withLockedValue({ $0 }) {
            try? await bound.close().get()
        }
        try? await group.shutdownGracefully()
    }
}

/// Uma conexão: acumula bytes até `MCPHTTPTransport.parseRequest` reconhecer a requisição,
/// processa fora do event loop e responde com `Connection: close`.
final class MCPConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Phase {
        case reading
        case processing
        case writing
    }

    private let processor: MCPRequestProcessor
    private var buffer = Data()
    private var phase = Phase.reading
    private var deadline: Scheduled<Void>?
    private var processingTask: Task<Void, Never>?

    init(processor: MCPRequestProcessor) {
        self.processor = processor
    }

    func handlerAdded(context: ChannelHandlerContext) {
        arm(MCPHTTPServer.readDeadline, context: context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        deadline?.cancel()
        processingTask?.cancel()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard phase == .reading else { return }
        var incoming = unwrapInboundIn(data)
        if let bytes = incoming.readBytes(length: incoming.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        if buffer.count > MCPHTTPTransport.maximumRequestBytes + MCPHTTPTransport.maximumHeaderBytes {
            respond(MCPHTTPTransport.errorResponse(MCPHTTPFailure(status: 413, message: "Request too large")), context: context)
            return
        }
        switch MCPHTTPTransport.parseRequest(buffer) {
        case .incomplete:
            return
        case .failure(let failure):
            respond(MCPHTTPTransport.errorResponse(failure), context: context)
        case .request(let request):
            phase = .processing
            buffer = Data()
            arm(MCPHTTPServer.processingTimeout, context: context)
            let processor = self.processor
            let loopBound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
            let eventLoop = context.eventLoop
            processingTask = Task {
                let response = await processor.process(request)
                guard !Task.isCancelled else { return }
                eventLoop.execute {
                    let (handler, context) = loopBound.value
                    handler.respond(response, context: context)
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        deadline?.cancel()
        processingTask?.cancel()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // O cliente fechou o envio antes de completar a requisição.
        if let event = event as? ChannelEvent, event == .inputClosed, phase == .reading {
            respond(MCPHTTPTransport.errorResponse(MCPHTTPFailure(status: 400, message: "Incomplete request")), context: context)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func respond(_ data: Data, context: ChannelHandlerContext) {
        guard phase != .writing, context.channel.isActive else { return }
        phase = .writing
        processingTask = nil
        arm(MCPHTTPServer.writeTimeout, context: context)
        var out = context.channel.allocator.buffer(capacity: data.count)
        out.writeBytes(data)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
            channel.close(promise: nil)
        }
    }

    /// Prazo absoluto por fase: um cliente que envia bytes devagar, para de ler ou trava o
    /// processamento não segura uma das 16 vagas para sempre.
    private func arm(_ amount: TimeAmount, context: ChannelHandlerContext) {
        deadline?.cancel()
        let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)
        deadline = context.eventLoop.scheduleTask(in: amount) { [weak self] in
            self?.processingTask?.cancel()
            loopBound.value.close(promise: nil)
        }
    }
}
