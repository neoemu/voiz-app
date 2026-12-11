import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import VoizMCPCore
@testable import VoizMCPServerKit

/// Resposta HTTP já serializada, separada em status, cabeçalhos e JSON.
struct ParsedResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(_ data: Data) throws {
        let separator = Data("\r\n\r\n".utf8)
        let range = try #require(data.range(of: separator))
        let head = try #require(String(data: data[..<range.lowerBound], encoding: .utf8))
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        status = try #require(Int(statusLine[1]))
        var headers: [String: String] = [:]
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        self.headers = headers
        body = data[range.upperBound...]
    }

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }

    /// Texto da primeira parte de conteúdo de um `tools/call`.
    var toolText: String? {
        let result = json["result"] as? [String: Any]
        let content = result?["content"] as? [[String: Any]]
        return content?.first?["text"] as? String
    }

    var isToolError: Bool {
        ((json["result"] as? [String: Any])?["isError"] as? Bool) == true
    }
}

enum Requests {
    static let token = String(repeating: "t", count: 40)

    static func http(
        _ body: [String: Any],
        host: String = "127.0.0.1:39771",
        token: String? = Requests.token,
        headers extra: [String: String] = [:],
        method: String = "POST",
        path: String = "/mcp"
    ) -> MCPHTTPRequest {
        var headers = ["host": host, "content-type": "application/json", "accept": "application/json, text/event-stream"]
        if let token { headers["authorization"] = "Bearer \(token)" }
        for (name, value) in extra { headers[name.lowercased()] = value }
        return MCPHTTPRequest(method: method, path: path, headers: headers, body: Fixtures.json(body))
    }

    static var initialize: [String: Any] { [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": [
            "protocolVersion": "2025-11-25",
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "teste", "version": "1.0"],
        ] as [String: Any],
    ] }

    static var toolsList: [String: Any] { ["jsonrpc": "2.0", "id": 2, "method": "tools/list"] }

    static func call(_ name: String, _ arguments: [String: Any] = [:], id: Int = 3) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": name, "arguments": arguments] as [String: Any]]
    }
}

@Suite struct MCPRequestProcessorTests {
    private func makeProcessor(
        objects: [String: Data] = Fixtures.standardBackup(),
        load: Bool = true,
        clock: NIOLockedValueBox<TimeInterval> = NIOLockedValueBox(0)
    ) async throws -> MCPRequestProcessor {
        let store = BackupSnapshotStore(source: InMemoryBackupSource(objects))
        if load { _ = try await store.refresh() }
        return MCPRequestProcessor(
            allowedHosts: ["127.0.0.1:39771", "vps.tail.ts.net:39771"],
            token: Requests.token,
            store: store,
            now: { clock.withLockedValue { $0 } }
        )
    }

    private func send(_ processor: MCPRequestProcessor, _ request: MCPHTTPRequest) async throws -> ParsedResponse {
        try ParsedResponse(await processor.process(request))
    }

    @Test func rejectsUnknownHostsAndBrowserOrigins() async throws {
        let processor = try await makeProcessor()
        #expect(try await send(processor, Requests.http(Requests.initialize, host: "evil.example:39771")).status == 403)
        #expect(try await send(processor, Requests.http(Requests.initialize, headers: ["Origin": "https://evil.example"])).status == 403)
        #expect(try await send(processor, Requests.http(Requests.initialize, host: "VPS.tail.ts.net:39771")).status == 200)
    }

    @Test func requiresTheBearerToken() async throws {
        let processor = try await makeProcessor()
        let missing = try await send(processor, Requests.http(Requests.initialize, token: nil))
        #expect(missing.status == 401)
        #expect(missing.headers["www-authenticate"]?.hasPrefix("Bearer") == true)
        #expect(try await send(processor, Requests.http(Requests.initialize, token: "x" + Requests.token.dropFirst())).status == 401)
        let basic = Requests.http(Requests.initialize, token: nil, headers: ["Authorization": "Basic Zm9vOmJhcg=="])
        #expect(try await send(processor, basic).status == 401)
    }

    @Test func rejectsOtherMethodsPathsAndContentTypes() async throws {
        let processor = try await makeProcessor()
        let get = try await send(processor, Requests.http([:], method: "GET"))
        #expect(get.status == 405)
        #expect(get.headers["allow"] == "POST")
        #expect(try await send(processor, Requests.http(Requests.initialize, path: "/other")).status == 404)
        #expect(try await send(processor, Requests.http(Requests.initialize, headers: ["Content-Type": "text/plain"])).status == 415)
    }

    @Test func throttlesRepeatedAuthenticationFailures() async throws {
        let clock = NIOLockedValueBox<TimeInterval>(100)
        let processor = try await makeProcessor(clock: clock)
        for _ in 0..<20 {
            #expect(try await send(processor, Requests.http(Requests.initialize, token: "wrong")).status == 401)
        }
        let limited = try await send(processor, Requests.http(Requests.initialize))
        #expect(limited.status == 429)
        #expect(limited.headers["retry-after"] == "1")

        clock.withLockedValue { $0 += 1 }
        #expect(try await send(processor, Requests.http(Requests.initialize)).status == 200)
    }

    @Test func initializeAndToolsListDescribeAReadOnlyServer() async throws {
        let processor = try await makeProcessor()
        let initialize = try await send(processor, Requests.http(Requests.initialize))
        #expect(initialize.status == 200)
        let result = try #require(initialize.json["result"] as? [String: Any])
        let serverInfo = try #require(result["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "voiz-backup")
        #expect(serverInfo["version"] as? String == MCPRequestProcessor.identity.version)
        #expect((result["instructions"] as? String)?.hasPrefix("Read-only") == true)

        let list = try await send(processor, Requests.http(Requests.toolsList))
        let tools = try #require((list.json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(Set(tools.compactMap { $0["name"] as? String }) == ["search_meetings", "get_meeting", "get_meeting_transcript"])
    }

    @Test func toolsWaitForTheFirstSnapshot() async throws {
        let processor = try await makeProcessor(load: false)
        #expect(try await send(processor, Requests.http(Requests.initialize)).status == 200)
        let call = try await send(processor, Requests.http(Requests.call("search_meetings")))
        #expect(call.status == 503)
        #expect(call.headers["retry-after"] == "5")
    }

    @Test func searchAndGetMeetingReadTheBackup() async throws {
        let processor = try await makeProcessor()
        let search = try await send(processor, Requests.http(Requests.call("search_meetings", ["query": "Aurora"])))
        #expect(search.status == 200)
        let found = try #require(search.toolText.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
        #expect(found["total_matches"] as? Int == 1)
        let meetings = try #require(found["meetings"] as? [[String: Any]])
        #expect(meetings.first?["title"] as? String == "Planejamento trimestral")

        let all = try await send(processor, Requests.http(Requests.call("search_meetings")))
        let allText = try #require(all.toolText)
        #expect(!allText.contains("Reunião apagada"))
        #expect(!allText.contains("Reunião oculta"))

        let get = try await send(processor, Requests.http(Requests.call("get_meeting", ["meeting_id": Fixtures.meetingA.uuidString])))
        let meeting = try #require(get.toolText)
        #expect(meeting.contains("Decisões"))
        #expect(meeting.contains("Prazo em março"))

        let trashed = try await send(processor, Requests.http(Requests.call("get_meeting", ["meeting_id": Fixtures.meetingTrashed.uuidString])))
        #expect(trashed.isToolError)
    }

    @Test func participantUpdatesAreNotAvailable() async throws {
        let processor = try await makeProcessor()
        let response = try await send(processor, Requests.http(Requests.call(
            "update_meeting_participants",
            ["meeting_id": Fixtures.meetingA.uuidString, "updates": []]
        )))
        #expect(response.status == 200)
        let failed = response.isToolError || response.json["error"] != nil
        #expect(failed)
    }
}

@Suite struct ServerConfigurationTests {
    private let token = String(repeating: "a", count: 64)

    @Test func loopbackDefaults() throws {
        let configuration = try ServerConfiguration.fromEnvironment(["VOIZ_MCP_TOKEN": token, "VOIZ_BACKUP_DIR": "/data/backup"])
        #expect(configuration.host == "127.0.0.1")
        #expect(configuration.port == 39_771)
        #expect(configuration.allowedHosts.contains("127.0.0.1:39771"))
        #expect(configuration.allowedHosts.contains("localhost:39771"))
        #expect(configuration.refreshInterval == 60)
        #expect(configuration.source == .directory(URL(fileURLWithPath: "/data/backup", isDirectory: true)))
        #expect(!configuration.summary.contains(token))
    }

    @Test func tokenFromFileAndR2Endpoint() throws {
        let environment = [
            "VOIZ_MCP_TOKEN_FILE": "/run/secrets/token",
            "VOIZ_BACKUP_S3_BUCKET": "voiz",
            "VOIZ_BACKUP_R2_ACCOUNT_ID": "0123abcd",
            "VOIZ_BACKUP_S3_ACCESS_KEY_ID": "key-id",
            "VOIZ_BACKUP_S3_SECRET_ACCESS_KEY_FILE": "/run/secrets/s3",
            "VOIZ_BACKUP_S3_PREFIX": "/a/../b/",
        ]
        let files = ["/run/secrets/token": token + "\n", "/run/secrets/s3": "secret-value\n"]
        let configuration = try ServerConfiguration.fromEnvironment(environment) { path in
            guard let content = files[path] else { throw CocoaError(.fileNoSuchFile) }
            return content
        }
        #expect(configuration.token == token)
        guard case .s3(let location) = configuration.source else {
            Issue.record("esperava S3")
            return
        }
        #expect(location.endpoint.absoluteString == "https://0123abcd.r2.cloudflarestorage.com")
        #expect(location.prefix == "a/b")
        #expect(location.region == "auto")
        #expect(location.secretAccessKey == "secret-value")
        #expect(!configuration.summary.contains("secret-value"))
        #expect(!configuration.summary.contains("key-id"))
    }

    @Test func emptyPrefixMeansBucketRoot() throws {
        let base = [
            "VOIZ_MCP_TOKEN": token, "VOIZ_BACKUP_S3_BUCKET": "b", "VOIZ_BACKUP_R2_ACCOUNT_ID": "abc",
            "VOIZ_BACKUP_S3_ACCESS_KEY_ID": "k", "VOIZ_BACKUP_S3_SECRET_ACCESS_KEY": "s",
        ]
        func prefix(_ environment: [String: String]) throws -> String? {
            guard case .s3(let location) = try ServerConfiguration.fromEnvironment(environment).source else { return nil }
            return location.prefix
        }
        #expect(try prefix(base) == "voiz-backups")
        #expect(try prefix(base.merging(["VOIZ_BACKUP_S3_PREFIX": ""]) { $1 }) == "")
        #expect(try prefix(base.merging(["VOIZ_BACKUP_S3_PREFIX": " /pessoal/voiz/ "]) { $1 }) == "pessoal/voiz")
    }

    @Test func rejectsWeakTokensAndOpenBindsWithoutAllowedHosts() {
        #expect(throws: ServerConfiguration.Error.self) {
            try ServerConfiguration.fromEnvironment(["VOIZ_MCP_TOKEN": "short", "VOIZ_BACKUP_DIR": "/x"])
        }
        #expect(throws: ServerConfiguration.Error.self) {
            try ServerConfiguration.fromEnvironment(["VOIZ_MCP_TOKEN": token, "VOIZ_BACKUP_DIR": "/x", "VOIZ_MCP_HOST": "0.0.0.0"])
        }
        let tailnet = try? ServerConfiguration.fromEnvironment([
            "VOIZ_MCP_TOKEN": token, "VOIZ_BACKUP_DIR": "/x",
            "VOIZ_MCP_HOST": "100.64.0.10", "VOIZ_MCP_ALLOWED_HOSTS": "100.64.0.10:39771, VPS.tail.ts.net:39771",
        ])
        #expect(tailnet?.allowedHosts == ["100.64.0.10:39771", "vps.tail.ts.net:39771"])
    }

    @Test func rejectsPlainHTTPEndpointsOutsideLoopback() {
        let base = [
            "VOIZ_MCP_TOKEN": token, "VOIZ_BACKUP_S3_BUCKET": "b",
            "VOIZ_BACKUP_S3_ACCESS_KEY_ID": "k", "VOIZ_BACKUP_S3_SECRET_ACCESS_KEY": "s",
        ]
        #expect(throws: ServerConfiguration.Error.self) {
            try ServerConfiguration.fromEnvironment(base.merging(["VOIZ_BACKUP_S3_ENDPOINT": "http://minio.example:9000"]) { $1 })
        }
        #expect(throws: Never.self) {
            try ServerConfiguration.fromEnvironment(base.merging(["VOIZ_BACKUP_S3_ENDPOINT": "http://127.0.0.1:9000"]) { $1 })
        }
    }
}
