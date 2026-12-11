import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VoizMCPCore

/// De onde o servidor lê os objetos do backup. As chaves são relativas ao prefixo do backup
/// (`snapshots/index.json`, `blobs/ab/<sha256>.bin`), como no bucket que o app grava.
public protocol BackupSource: Sendable {
    /// Retorna `nil` quando o objeto não existe.
    func fetch(_ key: String) async throws -> Data?
}

public enum BackupSourceError: Error, CustomStringConvertible, Equatable {
    case accessDenied(Int)
    case httpStatus(Int)
    case network(String)

    public var description: String {
        switch self {
        case .accessDenied(let status):
            return "o bucket recusou as credenciais (HTTP \(status))"
        case .httpStatus(let status):
            return "o bucket respondeu HTTP \(status)"
        case .network(let detail):
            return "erro de rede: \(detail)"
        }
    }
}

/// Backup numa pasta local com o mesmo layout do bucket, por exemplo uma cópia feita com
/// `rclone sync` de qualquer destino suportado pelo app.
public struct DirectoryBackupSource: BackupSource {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public func fetch(_ key: String) async throws -> Data? {
        try MCPBackupLibrary.validateKey(key)
        let url = root.appendingPathComponent(key).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else {
            throw MCPBackupLibrary.LoadError.unsafeKey(key)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
}

/// Backup em S3 ou compatível (Cloudflare R2, MinIO). Só faz GET de objetos, com path-style
/// (`https://endpoint/bucket/prefix/key`) e assinatura SigV4. Uma chave só de leitura basta.
public struct S3BackupSource: BackupSource {
    public let location: ServerConfiguration.S3Location
    private let session: URLSession
    private let signer: S3RequestSigner

    public init(location: ServerConfiguration.S3Location, session: URLSession = .shared) {
        self.location = location
        self.session = session
        self.signer = S3RequestSigner(
            accessKeyID: location.accessKeyID,
            secretAccessKey: location.secretAccessKey,
            region: location.region
        )
    }

    func url(forKey key: String) throws -> URL {
        try MCPBackupLibrary.validateKey(key)
        var segments = [location.bucket]
        if !location.prefix.isEmpty { segments.append(location.prefix) }
        segments.append(key)
        let path = segments.joined(separator: "/")
        let base = location.endpoint.absoluteString.hasSuffix("/")
            ? String(location.endpoint.absoluteString.dropLast())
            : location.endpoint.absoluteString
        guard let url = URL(string: base + "/" + S3RequestSigner.uriEncode(path, encodeSlash: false)) else {
            throw MCPBackupLibrary.LoadError.unsafeKey(key)
        }
        return url
    }

    public func fetch(_ key: String) async throws -> Data? {
        var request = URLRequest(url: try url(forKey: key))
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let signed = signer.sign(request, date: Date())

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: signed)
        } catch {
            throw BackupSourceError.network((error as NSError).localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw BackupSourceError.network("resposta sem HTTP")
        }
        switch http.statusCode {
        case 200:
            return data
        case 404:
            return nil
        case 401, 403:
            throw BackupSourceError.accessDenied(http.statusCode)
        default:
            throw BackupSourceError.httpStatus(http.statusCode)
        }
    }
}

/// Assinatura AWS Signature Version 4 para requisições sem corpo. Mesmo algoritmo de
/// `AWSSigV4Signer` no app, reduzido ao GET que o servidor faz e usando swift-crypto no Linux.
struct S3RequestSigner: Sendable {
    let accessKeyID: String
    let secretAccessKey: String
    let region: String
    let service = "s3"

    static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    func sign(_ request: URLRequest, date: Date) -> URLRequest {
        guard let url = request.url, let host = url.host else { return request }
        let amzDate = Self.format(date, "yyyyMMdd'T'HHmmss'Z'")
        let dateStamp = Self.format(date, "yyyyMMdd")

        var hostHeader = host
        if let port = url.port {
            let scheme = url.scheme?.lowercased()
            if !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
                hostHeader += ":\(port)"
            }
        }

        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] where name.lowercased() != "authorization" {
            headers[name.lowercased()] = Self.normalize(value)
        }
        headers["host"] = hostHeader
        headers["x-amz-date"] = amzDate
        headers["x-amz-content-sha256"] = Self.emptyPayloadSHA256

        let signedHeaderNames = headers.keys.sorted()
        let canonicalHeaders = signedHeaderNames.map { "\($0):\(headers[$0]!)\n" }.joined()
        let signedHeaders = signedHeaderNames.joined(separator: ";")
        let canonicalRequest = [
            (request.httpMethod ?? "GET").uppercased(),
            Self.canonicalURI(for: url),
            Self.canonicalQuery(for: url),
            canonicalHeaders,
            signedHeaders,
            Self.emptyPayloadSHA256,
        ].joined(separator: "\n")

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            Self.hex(SHA256.hash(data: Data(canonicalRequest.utf8))),
        ].joined(separator: "\n")

        var key = Self.hmac(key: Data(("AWS4" + secretAccessKey).utf8), message: dateStamp)
        key = Self.hmac(key: key, message: region)
        key = Self.hmac(key: key, message: service)
        key = Self.hmac(key: key, message: "aws4_request")
        let signature = Self.hex(Self.hmac(key: key, message: stringToSign))

        var signed = request
        signed.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        signed.setValue(Self.emptyPayloadSHA256, forHTTPHeaderField: "x-amz-content-sha256")
        signed.setValue(
            "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
            forHTTPHeaderField: "Authorization"
        )
        return signed
    }

    static func canonicalURI(for url: URL) -> String {
        let path = url.path.isEmpty ? "/" : url.path
        return uriEncode(path, encodeSlash: false)
    }

    static func canonicalQuery(for url: URL) -> String {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, !items.isEmpty else {
            return ""
        }
        let pairs: [(name: String, value: String)] = items.map { item in
            (uriEncode(item.name, encodeSlash: true), uriEncode(item.value ?? "", encodeSlash: true))
        }
        let sorted = pairs.sorted { lhs, rhs in
            lhs.name == rhs.name ? lhs.value < rhs.value : lhs.name < rhs.name
        }
        return sorted.map { $0.name + "=" + $0.value }.joined(separator: "&")
    }

    /// Codificação RFC 3986 exigida pelo SigV4: só letras, dígitos e `-._~` ficam como estão.
    static func uriEncode(_ string: String, encodeSlash: Bool) -> String {
        var result = ""
        for byte in string.utf8 {
            if isUnreserved(byte) || (byte == UInt8(ascii: "/") && !encodeSlash) {
                result.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        case UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            return true
        default:
            return false
        }
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func hmac(key: Data, message: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key)))
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
