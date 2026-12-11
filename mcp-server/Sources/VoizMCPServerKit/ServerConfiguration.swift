import Foundation

/// Configuração do servidor, lida de variáveis de ambiente. Segredos podem vir de arquivos
/// (`*_FILE`), o formato usado por Docker secrets e systemd `LoadCredential`.
public struct ServerConfiguration: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case directory(URL)
        case s3(S3Location)
    }

    public struct S3Location: Sendable, Equatable {
        public var endpoint: URL
        public var bucket: String
        public var prefix: String
        public var region: String
        public var accessKeyID: String
        public var secretAccessKey: String

        public init(endpoint: URL, bucket: String, prefix: String, region: String, accessKeyID: String, secretAccessKey: String) {
            self.endpoint = endpoint
            self.bucket = bucket
            self.prefix = prefix
            self.region = region
            self.accessKeyID = accessKeyID
            self.secretAccessKey = secretAccessKey
        }
    }

    public static let defaultPort = 39_771
    public static let endpointPath = "/mcp"
    public static let minimumTokenLength = 32

    public var host: String
    public var port: Int
    public var allowedHosts: Set<String>
    public var token: String
    public var source: Source
    public var refreshInterval: TimeInterval

    public init(host: String, port: Int, allowedHosts: Set<String>, token: String, source: Source, refreshInterval: TimeInterval) {
        self.host = host
        self.port = port
        self.allowedHosts = allowedHosts
        self.token = token
        self.source = source
        self.refreshInterval = refreshInterval
    }

    public struct Error: Swift.Error, CustomStringConvertible, Equatable {
        public let description: String
    }

    public static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment,
        readFile: (String) throws -> String = { try String(contentsOfFile: $0, encoding: .utf8) }
    ) throws -> ServerConfiguration {
        func value(_ name: String) -> String? {
            guard let raw = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }

        func secret(_ name: String) throws -> String? {
            if let direct = value(name) { return direct }
            guard let path = value(name + "_FILE") else { return nil }
            do {
                let content = try readFile(path).trimmingCharacters(in: .whitespacesAndNewlines)
                return content.isEmpty ? nil : content
            } catch {
                throw Error(description: "Não foi possível ler \(name)_FILE em \(path).")
            }
        }

        guard let token = try secret("VOIZ_MCP_TOKEN") else {
            throw Error(description: "Defina VOIZ_MCP_TOKEN ou VOIZ_MCP_TOKEN_FILE (gere com: openssl rand -hex 32).")
        }
        guard token.count >= minimumTokenLength, !token.contains(where: \.isWhitespace) else {
            throw Error(description: "VOIZ_MCP_TOKEN precisa ter pelo menos \(minimumTokenLength) caracteres, sem espaços.")
        }

        let host = value("VOIZ_MCP_HOST") ?? "127.0.0.1"
        let portText = value("VOIZ_MCP_PORT") ?? String(defaultPort)
        guard let port = Int(portText), (1...65_535).contains(port) else {
            throw Error(description: "VOIZ_MCP_PORT inválida: \(portText).")
        }

        var allowedHosts: Set<String>
        if let list = value("VOIZ_MCP_ALLOWED_HOSTS") {
            allowedHosts = Set(list.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            }.filter { !$0.isEmpty })
        } else {
            allowedHosts = ["127.0.0.1", "localhost", "[::1]", "127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
            if !isLoopback(host) {
                // Fora do loopback, o nome pelo qual os clientes chegam (IP da tailnet, nome MagicDNS)
                // precisa ser explícito. Aceitar qualquer Host reabriria DNS rebinding.
                throw Error(description: "Com VOIZ_MCP_HOST=\(host), defina VOIZ_MCP_ALLOWED_HOSTS com os nomes usados pelos clientes (ex.: 100.64.0.10:\(port),vps.tailnet.ts.net:\(port)).")
            }
        }
        guard !allowedHosts.isEmpty else {
            throw Error(description: "VOIZ_MCP_ALLOWED_HOSTS está vazia.")
        }

        let refreshText = value("VOIZ_MCP_REFRESH_SECONDS") ?? "60"
        guard let refresh = Double(refreshText), refresh >= 15, refresh <= 86_400 else {
            throw Error(description: "VOIZ_MCP_REFRESH_SECONDS precisa ficar entre 15 e 86400.")
        }

        let source: Source
        if let directory = value("VOIZ_BACKUP_DIR") {
            source = .directory(URL(fileURLWithPath: directory, isDirectory: true))
        } else if let bucket = value("VOIZ_BACKUP_S3_BUCKET") {
            let endpoint: URL
            if let raw = value("VOIZ_BACKUP_S3_ENDPOINT") {
                guard let url = URL(string: raw.contains("://") ? raw : "https://" + raw),
                      let scheme = url.scheme?.lowercased(), url.host != nil,
                      scheme == "https" || (scheme == "http" && isLoopback(url.host ?? "")) else {
                    throw Error(description: "VOIZ_BACKUP_S3_ENDPOINT precisa ser uma URL https (http só em localhost).")
                }
                endpoint = url
            } else if let account = value("VOIZ_BACKUP_R2_ACCOUNT_ID"),
                      account.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                      let url = URL(string: "https://\(account).r2.cloudflarestorage.com") {
                endpoint = url
            } else {
                throw Error(description: "Defina VOIZ_BACKUP_S3_ENDPOINT ou VOIZ_BACKUP_R2_ACCOUNT_ID junto com VOIZ_BACKUP_S3_BUCKET.")
            }
            guard let keyID = try secret("VOIZ_BACKUP_S3_ACCESS_KEY_ID"),
                  let secretKey = try secret("VOIZ_BACKUP_S3_SECRET_ACCESS_KEY") else {
                throw Error(description: "Defina VOIZ_BACKUP_S3_ACCESS_KEY_ID e VOIZ_BACKUP_S3_SECRET_ACCESS_KEY (ou as variantes _FILE). Use uma chave só de leitura.")
            }
            // Variável ausente usa o padrão do app; definida e vazia é a raiz do bucket, que o app
            // também aceita. Mesma normalização de `CloudBackupKeyPath.normalizePrefix`.
            let rawPrefix = environment["VOIZ_BACKUP_S3_PREFIX"] ?? "voiz-backups"
            let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "/").filter { !$0.isEmpty && $0 != "." && $0 != ".." }.joined(separator: "/")
            source = .s3(S3Location(
                endpoint: endpoint,
                bucket: bucket,
                prefix: prefix,
                region: value("VOIZ_BACKUP_S3_REGION") ?? "auto",
                accessKeyID: keyID,
                secretAccessKey: secretKey
            ))
        } else {
            throw Error(description: "Defina VOIZ_BACKUP_DIR (pasta com snapshots/ e blobs/) ou VOIZ_BACKUP_S3_BUCKET.")
        }

        return ServerConfiguration(
            host: host,
            port: port,
            allowedHosts: allowedHosts,
            token: token,
            source: source,
            refreshInterval: refresh
        )
    }

    static func isLoopback(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "::1" || lower == "[::1]" || lower.hasPrefix("127.")
    }

    /// Descrição sem segredos, para o log de inicialização.
    public var summary: String {
        let sourceText: String
        switch source {
        case .directory(let url):
            sourceText = "pasta \(url.path)"
        case .s3(let location):
            let prefix = location.prefix.isEmpty ? "" : "/" + location.prefix
            sourceText = "s3 \(location.endpoint.host ?? "?")/\(location.bucket)\(prefix)"
        }
        return "escutando em \(host):\(port)\(Self.endpointPath), backup em \(sourceText), atualização a cada \(Int(refreshInterval))s"
    }
}
