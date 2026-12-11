import Foundation

/// S3-compatible object store supporting both Amazon S3 (SigV4 + virtual-hosted/path-style + multipart)
/// and Cloudflare R2 (`https://<accountID>.r2.cloudflarestorage.com`, region `auto`, path-style).
nonisolated final class S3CompatibleBackupProvider: CloudBackupObjectStore {
    let providerKind: CloudBackupProviderKind
    private let endpointBaseURL: URL
    private let bucket: String
    private let prefix: String
    private let usePathStyle: Bool
    private let signer: AWSSigV4Signer
    private let httpClient: any CloudBackupHTTPClient
    private let multipartChunkSize = 8 * 1_024 * 1_024

    static func awsS3(
        config: AWSS3BackupConfig,
        credentials: CloudBackupCredentialsRecord,
        httpClient: any CloudBackupHTTPClient = URLSessionCloudBackupHTTPClient()
    ) throws -> S3CompatibleBackupProvider {
        let bucket = config.normalizedBucket
        guard !bucket.isEmpty else { throw CloudBackupError.providerNotConfigured(.awsS3) }
        let keyID = credentials.awsS3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = credentials.awsS3SecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyID.isEmpty, !secret.isEmpty else { throw CloudBackupError.missingCredentials(.awsS3) }

        let region = config.normalizedRegion
        let rawCustom = config.normalizedCustomEndpoint
        let endpointURL: URL
        let pathStyle: Bool
        if !rawCustom.isEmpty {
            let candidate = rawCustom.contains("://") ? rawCustom : "https://\(rawCustom)"
            guard let parsed = URL(string: candidate), parsed.host != nil else {
                throw CloudBackupError.providerNotConfigured(.awsS3)
            }
            endpointURL = parsed
            pathStyle = true
        } else if config.usePathStyle || bucket.contains(".") {
            guard let parsed = URL(string: "https://s3.\(region).amazonaws.com") else {
                throw CloudBackupError.providerNotConfigured(.awsS3)
            }
            endpointURL = parsed
            pathStyle = true
        } else {
            guard let parsed = URL(string: "https://\(bucket).s3.\(region).amazonaws.com") else {
                throw CloudBackupError.providerNotConfigured(.awsS3)
            }
            endpointURL = parsed
            pathStyle = false
        }

        return S3CompatibleBackupProvider(
            providerKind: .awsS3,
            endpointBaseURL: endpointURL,
            bucket: bucket,
            prefix: config.normalizedPrefix,
            usePathStyle: pathStyle,
            signer: AWSSigV4Signer(
                accessKeyID: keyID,
                secretAccessKey: secret,
                sessionToken: credentials.awsS3SessionToken,
                region: region,
                service: "s3"
            ),
            httpClient: httpClient
        )
    }

    static func cloudflareR2(
        config: CloudflareR2BackupConfig,
        credentials: CloudBackupCredentialsRecord,
        httpClient: any CloudBackupHTTPClient = URLSessionCloudBackupHTTPClient()
    ) throws -> S3CompatibleBackupProvider {
        let bucket = config.normalizedBucket
        guard !bucket.isEmpty, let endpointURL = config.resolvedEndpointURL, endpointURL.host != nil else {
            throw CloudBackupError.providerNotConfigured(.cloudflareR2)
        }
        let keyID = credentials.cloudflareR2AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = credentials.cloudflareR2SecretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyID.isEmpty, !secret.isEmpty else {
            throw CloudBackupError.missingCredentials(.cloudflareR2)
        }

        return S3CompatibleBackupProvider(
            providerKind: .cloudflareR2,
            endpointBaseURL: endpointURL,
            bucket: bucket,
            prefix: config.normalizedPrefix,
            usePathStyle: true,
            signer: AWSSigV4Signer(
                accessKeyID: keyID,
                secretAccessKey: secret,
                sessionToken: nil,
                region: "auto",
                service: "s3"
            ),
            httpClient: httpClient
        )
    }

    init(
        providerKind: CloudBackupProviderKind,
        endpointBaseURL: URL,
        bucket: String,
        prefix: String,
        usePathStyle: Bool,
        signer: AWSSigV4Signer,
        httpClient: any CloudBackupHTTPClient
    ) {
        self.providerKind = providerKind
        self.endpointBaseURL = endpointBaseURL
        self.bucket = bucket
        self.prefix = CloudBackupKeyPath.normalizePrefix(prefix)
        self.usePathStyle = usePathStyle
        self.signer = signer
        self.httpClient = httpClient
    }

    func testConnection() async throws -> CloudBackupConnectionInfo {
        _ = try await listPage(fullPrefix: prefix.isEmpty ? nil : prefix + "/", continuationToken: nil, maxKeys: 1)
        let summaryPrefix = prefix.isEmpty ? "" : "/\(prefix)"
        return CloudBackupConnectionInfo(
            provider: providerKind,
            accountDisplayName: nil,
            accountEmail: nil,
            destinationSummary: "\(bucket)\(summaryPrefix)"
        )
    }

    func objectExists(key: String) async throws -> Bool {
        let url = try objectURL(forRelativeKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        let response = try await CloudBackupRetry.run {
            let res = try await self.httpClient.send(signed)
            if res.statusCode == 404 { return res }
            try self.validateSuccess(res, key: key)
            return res
        }
        return response.statusCode != 404
    }

    func listKeys(prefix relativePrefix: String) async throws -> [CloudBackupRemoteObject] {
        let normalizedSub = CloudBackupKeyPath.normalizePrefix(relativePrefix)
        let fullPrefix: String?
        if prefix.isEmpty && normalizedSub.isEmpty {
            fullPrefix = nil
        } else if prefix.isEmpty {
            fullPrefix = normalizedSub
        } else if normalizedSub.isEmpty {
            fullPrefix = prefix + "/"
        } else {
            fullPrefix = prefix + "/" + normalizedSub
        }

        var results: [CloudBackupRemoteObject] = []
        var token: String?
        repeat {
            let page = try await listPage(fullPrefix: fullPrefix, continuationToken: token, maxKeys: 1_000)
            for item in page.objects {
                if let relative = relativeKey(fromFullKey: item.key) {
                    results.append(CloudBackupRemoteObject(key: relative, size: item.size, modifiedAt: item.modifiedAt))
                }
            }
            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil

        return results
    }

    func uploadData(_ data: Data, to key: String, contentType: String) async throws {
        try await uploadSmallData(data, to: key, contentType: contentType)
    }

    func uploadFile(
        at fileURL: URL,
        to key: String,
        contentType: String,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if byteSize <= Int64(multipartChunkSize) {
            let data = try Data(contentsOf: fileURL)
            try await uploadSmallData(data, to: key, contentType: contentType)
            progress?(byteSize)
            return
        }

        let uploadID = try await initiateMultipartUpload(key: key, contentType: contentType)
        do {
            let parts = try await uploadMultipartParts(fileURL: fileURL, key: key, uploadID: uploadID, progress: progress)
            try await completeMultipartUpload(key: key, uploadID: uploadID, parts: parts)
        } catch {
            try? await abortMultipartUpload(key: key, uploadID: uploadID)
            throw error
        }
    }

    func downloadData(from key: String) async throws -> Data {
        let url = try objectURL(forRelativeKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        return try await CloudBackupRetry.run {
            let response = try await self.httpClient.send(signed)
            try self.validateSuccess(response, key: key)
            return response.body
        }
    }

    func downloadFile(
        from key: String,
        to destinationURL: URL,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let url = try objectURL(forRelativeKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        _ = try await CloudBackupRetry.run {
            let response = try await self.httpClient.downloadFile(signed, to: destinationURL)
            try self.validateSuccess(response, key: key)
            return response
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        progress?(size)
    }

    func deleteObject(key: String) async throws {
        let url = try objectURL(forRelativeKey: key)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        _ = try await CloudBackupRetry.run {
            let response = try await self.httpClient.send(signed)
            if response.statusCode == 404 { return response }
            try self.validateSuccess(response, key: key)
            return response
        }
    }

    // MARK: - Private Helpers

    private func uploadSmallData(_ data: Data, to key: String, contentType: String) async throws {
        let url = try objectURL(forRelativeKey: key)
        let hash = AWSSigV4Signer.sha256Hex(data)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = data
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        let signed = try signer.sign(request, payloadSHA256: hash)
        _ = try await CloudBackupRetry.run {
            let response = try await self.httpClient.send(signed)
            try self.validateSuccess(response, key: key)
            return response
        }
    }

    private func initiateMultipartUpload(key: String, contentType: String) async throws -> String {
        let url = try objectURL(forRelativeKey: key, queryItems: [URLQueryItem(name: "uploads", value: "")])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        let response = try await CloudBackupRetry.run {
            let res = try await self.httpClient.send(signed)
            try self.validateSuccess(res, key: key)
            return res
        }
        guard let uploadID = S3XMLParser.parseUploadID(data: response.body), !uploadID.isEmpty else {
            throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Missing UploadId in S3 response")
        }
        return uploadID
    }

    private func uploadMultipartParts(
        fileURL: URL,
        key: String,
        uploadID: String,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws -> [(partNumber: Int, etag: String)] {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var parts: [(Int, String)] = []
        var partNumber = 1
        var uploadedTotal: Int64 = 0

        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: multipartChunkSize) ?? Data()
            if chunk.isEmpty { break }

            let partURL = try objectURL(
                forRelativeKey: key,
                queryItems: [
                    URLQueryItem(name: "partNumber", value: String(partNumber)),
                    URLQueryItem(name: "uploadId", value: uploadID)
                ]
            )
            let partHash = AWSSigV4Signer.sha256Hex(chunk)
            var request = URLRequest(url: partURL)
            request.httpMethod = "PUT"
            request.httpBody = chunk
            request.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
            let signed = try signer.sign(request, payloadSHA256: partHash)

            let response = try await CloudBackupRetry.run {
                let res = try await self.httpClient.send(signed)
                try self.validateSuccess(res, key: key)
                return res
            }
            guard let etag = response.headerValue(forName: "ETag"), !etag.isEmpty else {
                throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Missing ETag on S3 part \(partNumber)")
            }
            parts.append((partNumber, etag))
            uploadedTotal += Int64(chunk.count)
            progress?(uploadedTotal)
            partNumber += 1
        }
        return parts
    }

    private func completeMultipartUpload(
        key: String,
        uploadID: String,
        parts: [(partNumber: Int, etag: String)]
    ) async throws {
        var xml = "<CompleteMultipartUpload>"
        for part in parts {
            let escapedETag = Self.xmlEscape(part.etag)
            xml += "<Part><PartNumber>\(part.partNumber)</PartNumber><ETag>\(escapedETag)</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        let body = Data(xml.utf8)

        let url = try objectURL(forRelativeKey: key, queryItems: [URLQueryItem(name: "uploadId", value: uploadID)])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(body))
        _ = try await CloudBackupRetry.run {
            let res = try await self.httpClient.send(signed)
            try self.validateSuccess(res, key: key)
            return res
        }
    }

    private func abortMultipartUpload(key: String, uploadID: String) async throws {
        let url = try objectURL(forRelativeKey: key, queryItems: [URLQueryItem(name: "uploadId", value: uploadID)])
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        _ = try? await httpClient.send(signed)
    }

    private func listPage(
        fullPrefix: String?,
        continuationToken: String?,
        maxKeys: Int
    ) async throws -> S3XMLParser.ListResult {
        var queryItems = [
            URLQueryItem(name: "list-type", value: "2"),
            URLQueryItem(name: "max-keys", value: String(maxKeys))
        ]
        if let fullPrefix, !fullPrefix.isEmpty {
            queryItems.append(URLQueryItem(name: "prefix", value: fullPrefix))
        }
        if let continuationToken, !continuationToken.isEmpty {
            queryItems.append(URLQueryItem(name: "continuation-token", value: continuationToken))
        }

        let url = try bucketRootURL(queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let signed = try signer.sign(request, payloadSHA256: AWSSigV4Signer.sha256Hex(Data()))
        let response = try await CloudBackupRetry.run {
            let res = try await self.httpClient.send(signed)
            try self.validateSuccess(res, key: fullPrefix ?? "")
            return res
        }
        return try S3XMLParser.parseListObjectsV2(data: response.body)
    }

    private func fullKey(for relativeKey: String) -> String {
        let clean = relativeKey.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if prefix.isEmpty { return clean }
        return "\(prefix)/\(clean)"
    }

    private func relativeKey(fromFullKey fullKey: String) -> String? {
        if prefix.isEmpty { return fullKey }
        let expectedPrefix = prefix + "/"
        guard fullKey.hasPrefix(expectedPrefix) else { return nil }
        return String(fullKey.dropFirst(expectedPrefix.count))
    }

    private func bucketRootURL(queryItems: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(url: endpointBaseURL, resolvingAgainstBaseURL: false) else {
            throw CloudBackupError.providerNotConfigured(providerKind)
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var segments: [String] = basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init)
        if usePathStyle {
            segments.append(bucket)
        }
        components.path = "/" + segments.joined(separator: "/")
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else {
            throw CloudBackupError.providerNotConfigured(providerKind)
        }
        return url
    }

    private func objectURL(forRelativeKey relativeKey: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(relativeKey)
        let key = fullKey(for: cleanKey)
        guard var components = URLComponents(url: endpointBaseURL, resolvingAgainstBaseURL: false) else {
            throw CloudBackupError.providerNotConfigured(providerKind)
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var segments: [String] = basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init)
        if usePathStyle {
            segments.append(bucket)
        }
        segments.append(contentsOf: key.split(separator: "/").map(String.init))
        components.path = "/" + segments.joined(separator: "/")
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else {
            throw CloudBackupError.providerNotConfigured(providerKind)
        }
        return url
    }

    private func validateSuccess(_ response: CloudBackupHTTPResponse, key: String) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        if response.statusCode == 404 {
            throw CloudBackupError.objectNotFound(key)
        }
        let bodyText = String(data: response.body, encoding: .utf8) ?? ""
        let parsedError = S3XMLParser.parseError(data: response.body)
        if response.statusCode == 401 || response.statusCode == 403
            || parsedError?.code == "InvalidAccessKeyId"
            || parsedError?.code == "SignatureDoesNotMatch"
            || parsedError?.code == "ExpiredToken" {
            throw CloudBackupError.authenticationFailed(providerKind)
        }
        if response.statusCode == 429 || parsedError?.code == "SlowDown" {
            let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
            throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
        }
        let message = parsedError?.message ?? (bodyText.isEmpty ? "HTTP \(response.statusCode)" : bodyText)
        throw CloudBackupError.providerError(statusCode: response.statusCode, message: message)
    }

    private static func xmlEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

private nonisolated enum S3XMLParser {
    struct ListResult {
        let objects: [CloudBackupRemoteObject]
        let isTruncated: Bool
        let nextContinuationToken: String?
    }

    struct ErrorPayload {
        let code: String
        let message: String
    }

    static func parseListObjectsV2(data: Data) throws -> ListResult {
        let delegate = ListDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw CloudBackupError.providerError(statusCode: 200, message: "Invalid S3 XML list response")
        }
        return ListResult(
            objects: delegate.objects,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    static func parseUploadID(data: Data) -> String? {
        let delegate = SimpleElementDelegate(targetElement: "UploadId")
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        return parser.parse() ? delegate.captured : nil
    }

    static func parseError(data: Data) -> ErrorPayload? {
        guard !data.isEmpty else { return nil }
        let delegate = ErrorDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.code.isEmpty || !delegate.message.isEmpty else { return nil }
        return ErrorPayload(code: delegate.code, message: delegate.message)
    }

    private final class ListDelegate: NSObject, XMLParserDelegate {
        var objects: [CloudBackupRemoteObject] = []
        var isTruncated = false
        var nextContinuationToken: String?

        private var inContents = false
        private var currentElement = ""
        private var buffer = ""
        private var currentKey = ""
        private var currentSize: Int64 = 0
        private var currentModified: Date?

        private let isoFormatterWithFraction: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        private let isoFormatterPlain = ISO8601DateFormatter()

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            currentElement = elementName
            buffer = ""
            if elementName == "Contents" {
                inContents = true
                currentKey = ""
                currentSize = 0
                currentModified = nil
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            buffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if inContents {
                switch elementName {
                case "Key":
                    currentKey = text
                case "Size":
                    currentSize = Int64(text) ?? 0
                case "LastModified":
                    currentModified = isoFormatterWithFraction.date(from: text) ?? isoFormatterPlain.date(from: text)
                case "Contents":
                    if !currentKey.isEmpty {
                        objects.append(CloudBackupRemoteObject(key: currentKey, size: currentSize, modifiedAt: currentModified))
                    }
                    inContents = false
                default:
                    break
                }
            } else {
                switch elementName {
                case "IsTruncated":
                    isTruncated = (text.lowercased() == "true")
                case "NextContinuationToken":
                    nextContinuationToken = text.isEmpty ? nil : text
                default:
                    break
                }
            }
            buffer = ""
        }
    }

    private final class SimpleElementDelegate: NSObject, XMLParserDelegate {
        private let targetElement: String
        private var isTarget = false
        var captured: String?
        private var buffer = ""

        init(targetElement: String) {
            self.targetElement = targetElement
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            isTarget = (elementName == targetElement)
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if isTarget { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == targetElement {
                captured = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                isTarget = false
            }
        }
    }

    private final class ErrorDelegate: NSObject, XMLParserDelegate {
        var code = ""
        var message = ""
        private var currentElement = ""
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            currentElement = elementName
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            buffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if elementName == "Code" { code = text }
            else if elementName == "Message" { message = text }
            buffer = ""
        }
    }
}
