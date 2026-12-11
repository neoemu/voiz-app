import CryptoKit
import Foundation

/// Pure Swift AWS Signature Version 4 request signer (supports AWS S3 and Cloudflare R2).
nonisolated struct AWSSigV4Signer: Sendable {
    let accessKeyID: String
    let secretAccessKey: String
    let sessionToken: String?
    let region: String
    let service: String

    init(
        accessKeyID: String,
        secretAccessKey: String,
        sessionToken: String? = nil,
        region: String,
        service: String = "s3"
    ) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        let cleanToken = sessionToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionToken = (cleanToken?.isEmpty == false) ? cleanToken : nil
        self.region = region
        self.service = service
    }

    func sign(
        _ request: URLRequest,
        payloadSHA256: String? = nil,
        date: Date = Date()
    ) throws -> URLRequest {
        guard let url = request.url, let host = url.host else {
            throw CloudBackupError.networkFailure("Missing request URL for SigV4 signing")
        }

        let amzDate = Self.amzDateFormatter.string(from: date)
        let dateStamp = Self.dateStampFormatter.string(from: date)
        let bodyHash = payloadSHA256 ?? Self.sha256Hex(request.httpBody ?? Data())

        var signedRequest = request
        let method = (request.httpMethod ?? "GET").uppercased()
        signedRequest.httpMethod = method

        var hostHeader = host
        if let port = url.port {
            let isDefaultPort = (url.scheme?.lowercased() == "https" && port == 443)
                || (url.scheme?.lowercased() == "http" && port == 80)
            if !isDefaultPort {
                hostHeader += ":\(port)"
            }
        }

        var canonicalHeadersMap: [String: String] = [:]
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            let lower = key.lowercased()
            guard lower != "authorization" else { continue }
            canonicalHeadersMap[lower] = Self.normalizeHeaderValue(value)
        }
        canonicalHeadersMap["host"] = Self.normalizeHeaderValue(hostHeader)
        canonicalHeadersMap["x-amz-date"] = amzDate
        canonicalHeadersMap["x-amz-content-sha256"] = bodyHash
        if let sessionToken {
            canonicalHeadersMap["x-amz-security-token"] = Self.normalizeHeaderValue(sessionToken)
        }

        let sortedHeaderKeys = canonicalHeadersMap.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys
            .map { "\($0):\(canonicalHeadersMap[$0]!)\n" }
            .joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let canonicalURI = Self.canonicalURI(for: url)
        let canonicalQuery = Self.canonicalQueryString(for: url)

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            bodyHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let canonicalRequestHash = Self.sha256Hex(Data(canonicalRequest.utf8))
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        let kDate = Self.hmacSHA256(key: Data(("AWS4" + secretAccessKey).utf8), data: Data(dateStamp.utf8))
        let kRegion = Self.hmacSHA256(key: kDate, data: Data(region.utf8))
        let kService = Self.hmacSHA256(key: kRegion, data: Data(service.utf8))
        let kSigning = Self.hmacSHA256(key: kService, data: Data("aws4_request".utf8))
        let signature = Self.hexString(Self.hmacSHA256(key: kSigning, data: Data(stringToSign.utf8)))

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        signedRequest.setValue(hostHeader, forHTTPHeaderField: "Host")
        signedRequest.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        signedRequest.setValue(bodyHash, forHTTPHeaderField: "x-amz-content-sha256")
        if let sessionToken {
            signedRequest.setValue(sessionToken, forHTTPHeaderField: "x-amz-security-token")
        }
        signedRequest.setValue(authorization, forHTTPHeaderField: "Authorization")

        return signedRequest
    }

    static func canonicalURI(for url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var rawPath = components?.path ?? url.path
        if rawPath.isEmpty {
            return "/"
        }
        if let percentPath = components?.percentEncodedPath,
           percentPath.hasSuffix("/"),
           !rawPath.hasSuffix("/") {
            rawPath += "/"
        }
        return uriEncode(rawPath, encodeSlash: false)
    }

    static func canonicalQueryString(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              !items.isEmpty else {
            return ""
        }
        let encodedPairs = items.map { item -> (String, String) in
            let name = uriEncode(item.name, encodeSlash: true)
            let value = uriEncode(item.value ?? "", encodeSlash: true)
            return (name, value)
        }.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        return encodedPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    /// RFC 3986 URI encoding mandated by AWS SigV4.
    static func uriEncode(_ string: String, encodeSlash: Bool) -> String {
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var output = ""
        output.reserveCapacity(string.utf8.count)
        for byte in string.utf8 {
            let isUnreserved = (65...90).contains(byte)
                || (97...122).contains(byte)
                || (48...57).contains(byte)
                || byte == 95 || byte == 45 || byte == 126 || byte == 46 // _ - ~ .
            if isUnreserved || (!encodeSlash && byte == 47) {
                output.append(Character(UnicodeScalar(byte)))
            } else {
                output.append("%")
                output.append(Character(UnicodeScalar(hexDigits[Int(byte >> 4)])))
                output.append(Character(UnicodeScalar(hexDigits[Int(byte & 0x0F)])))
            }
        }
        return output
    }

    static func sha256Hex(_ data: Data) -> String {
        hexString(Data(SHA256.hash(data: data)))
    }

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey)
        return Data(mac)
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeHeaderValue(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
    }

    private static let amzDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }()

    private static let dateStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        return formatter
    }()
}
