import Foundation
import NIOConcurrencyHelpers
import VoizMCPCore

/// Pipeline de uma requisição HTTP já decodificada, na mesma ordem do servidor local do app:
/// política estrutural (Host, Origin, método, path, Content-Type), limite de tentativas de
/// autenticação, Bearer em tempo constante, limite de requisições e só então o protocolo MCP.
///
/// O servidor de backup é somente leitura: a edição de participantes nunca é anunciada e, se pedida
/// mesmo assim, responde com erro de tool.
public final class MCPRequestProcessor: Sendable {
    public static let identity = MCPServerIdentity(name: "voiz-backup", title: "Voiz Backup", version: "1.0.0")

    private static let requestBurst = 20
    private static let requestRefillRate = 5.0
    private static let credentialLookupBurst = 20
    private static let credentialLookupRefillRate = 5.0

    private let allowedHosts: Set<String>
    private let token: String
    private let store: BackupSnapshotStore
    private let now: @Sendable () -> TimeInterval
    private let limiters: NIOLockedValueBox<Limiters>

    private struct Limiters {
        var credentialLookup: MCPTokenBucket
        var requests: MCPTokenBucket
    }

    public init(
        allowedHosts: Set<String>,
        token: String,
        store: BackupSnapshotStore,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.token = token
        self.store = store
        self.now = now
        let start = now()
        self.limiters = NIOLockedValueBox(Limiters(
            credentialLookup: MCPTokenBucket(
                capacity: Self.credentialLookupBurst,
                refillRatePerSecond: Self.credentialLookupRefillRate,
                now: start
            ),
            requests: MCPTokenBucket(
                capacity: Self.requestBurst,
                refillRatePerSecond: Self.requestRefillRate,
                now: start
            )
        ))
    }

    public func process(_ request: MCPHTTPRequest) async -> Data {
        if let failure = MCPHTTPTransport.validateRequestPolicy(
            request,
            endpointPath: ServerConfiguration.endpointPath,
            allowedHosts: allowedHosts,
            supportedProtocolVersions: MCPProtocolHandler.supportedProtocolVersions
        ) {
            return MCPHTTPTransport.errorResponse(failure)
        }

        let timestamp = now()
        if let retryAfter = limiters.withLockedValue({ $0.credentialLookup.retryAfter(now: timestamp) }) {
            return Self.tooManyRequests("Too many authentication attempts", retryAfter: retryAfter)
        }
        if let failure = MCPHTTPTransport.validateAuthorization(request, expectedBearerToken: token) {
            return MCPHTTPTransport.errorResponse(failure)
        }
        if let retryAfter = limiters.withLockedValue({ $0.requests.retryAfter(now: timestamp) }) {
            return Self.tooManyRequests("Too many requests", retryAfter: retryAfter)
        }

        switch MCPProtocolHandler.preflight(request.body, allowsParticipantUpdates: false, identity: Self.identity) {
        case .response(let response):
            return MCPHTTPTransport.response(for: response)
        case .requiresParticipantWrite(let write):
            return MCPHTTPTransport.response(for: MCPProtocolHandler.encodeToolError(
                id: write.requestID,
                message: "This Voiz server reads from a backup and is read-only."
            ))
        case .requiresMeetingSnapshot:
            guard let snapshot = await store.snapshot else {
                return MCPHTTPTransport.errorResponse(MCPHTTPFailure(
                    status: 503,
                    message: "Backup snapshot not loaded yet; retry shortly",
                    extraHeaders: ["Retry-After": "5"]
                ))
            }
            let response = MCPProtocolHandler(
                snapshot: snapshot,
                allowsParticipantUpdates: false,
                identity: Self.identity
            ).handle(request.body)
            return MCPHTTPTransport.response(for: response)
        }
    }

    private static func tooManyRequests(_ message: String, retryAfter: TimeInterval) -> Data {
        MCPHTTPTransport.errorResponse(MCPHTTPFailure(
            status: 429,
            message: message,
            extraHeaders: ["Retry-After": String(max(1, Int(retryAfter.rounded(.up))))]
        ))
    }
}
