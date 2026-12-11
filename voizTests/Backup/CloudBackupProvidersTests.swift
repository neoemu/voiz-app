import CryptoKit
import Foundation
import Testing

nonisolated final class MockCloudBackupHTTPClient: CloudBackupHTTPClient, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    private let lock = NSLock()
    private var handler: @Sendable (URLRequest, Data) throws -> CloudBackupHTTPResponse
    private(set) var recordedRequests: [RecordedRequest] = []

    init(handler: @escaping @Sendable (URLRequest, Data) throws -> CloudBackupHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> CloudBackupHTTPResponse {
        let body = request.httpBody ?? Data()
        record(request, body: body)
        return try handler(request, body)
    }

    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> CloudBackupHTTPResponse {
        let body = try Data(contentsOf: fileURL)
        record(request, body: body)
        return try handler(request, body)
    }

    func downloadFile(_ request: URLRequest, to destinationURL: URL) async throws -> CloudBackupHTTPResponse {
        let body = request.httpBody ?? Data()
        record(request, body: body)
        let response = try handler(request, body)
        if (200..<300).contains(response.statusCode) {
            try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try response.body.write(to: destinationURL, options: .atomic)
        }
        return response
    }

    private func record(_ request: URLRequest, body: Data) {
        let headers = request.allHTTPHeaderFields ?? [:]
        lock.withLock {
            recordedRequests.append(RecordedRequest(
                method: request.httpMethod ?? "GET",
                url: request.url!,
                headers: headers,
                body: body
            ))
        }
    }
}

@Suite("CloudBackupProviders — S3, R2, Dropbox, Google Drive e OAuth PKCE")
struct CloudBackupProvidersTests {

    @Test("AWS S3: listagem paginada, upload simples, multipart >8 MB, abort, download e delete")
    func awsS3OperationsAndMultipart() async throws {
        let storageLock = NSLock()
        nonisolated(unsafe) var objects: [String: Data] = [:]
        nonisolated(unsafe) var multipartParts: [Int: Data] = [:]
        nonisolated(unsafe) var abortedUploadIDs: [String] = []
        nonisolated(unsafe) var failPartTwo = false

        let client = MockCloudBackupHTTPClient { request, body in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let query = url.query ?? ""
            let path = url.path

            if method == "GET" && path == "/" && query.contains("list-type=2") {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let maxKeysVal = comps?.queryItems?.first(where: { $0.name == "max-keys" })?.value
                if maxKeysVal == "1" {
                    let xml = "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>"
                    return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(xml.utf8))
                }
                if query.contains("continuation-token=page2") {
                    let xml = """
                    <ListBucketResult>
                      <IsTruncated>false</IsTruncated>
                      <Contents><Key>voiz-backups/b.json</Key><Size>12</Size><LastModified>2026-06-01T10:00:00Z</LastModified></Contents>
                    </ListBucketResult>
                    """
                    return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(xml.utf8))
                }
                let xml = """
                <ListBucketResult>
                  <IsTruncated>true</IsTruncated>
                  <NextContinuationToken>page2</NextContinuationToken>
                  <Contents><Key>voiz-backups/a.json</Key><Size>5</Size><LastModified>2026-06-01T09:00:00.000Z</LastModified></Contents>
                </ListBucketResult>
                """
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(xml.utf8))
            }

            if method == "POST" && query.contains("uploads") {
                let xml = "<InitiateMultipartUploadResult><UploadId>up-123</UploadId></InitiateMultipartUploadResult>"
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(xml.utf8))
            }

            if method == "PUT" && query.contains("uploadId=up-123") {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let partNum = Int(comps?.queryItems?.first(where: { $0.name == "partNumber" })?.value ?? "0") ?? 0
                if failPartTwo && partNum == 2 {
                    return CloudBackupHTTPResponse(statusCode: 400, headers: [:], body: Data("Part failure".utf8))
                }
                storageLock.withLock { multipartParts[partNum] = body }
                return CloudBackupHTTPResponse(statusCode: 200, headers: ["ETag": "\"etag-\(partNum)\""], body: Data())
            }

            if method == "POST" && query.contains("uploadId=up-123") {
                let assembled = storageLock.withLock { () -> Data in
                    var out = Data()
                    for k in multipartParts.keys.sorted() { out.append(multipartParts[k]!) }
                    objects[path] = out
                    return out
                }
                _ = assembled
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data("<CompleteMultipartUploadResult/>".utf8))
            }

            if method == "DELETE" && query.contains("uploadId=up-123") {
                storageLock.withLock { abortedUploadIDs.append("up-123") }
                return CloudBackupHTTPResponse(statusCode: 204, headers: [:], body: Data())
            }

            if method == "PUT" {
                storageLock.withLock { objects[path] = body }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data())
            }

            if method == "HEAD" {
                let exists = storageLock.withLock { objects[path] != nil }
                return CloudBackupHTTPResponse(statusCode: exists ? 200 : 404, headers: [:], body: Data())
            }

            if method == "GET" {
                let data = storageLock.withLock { objects[path] }
                if let data {
                    return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: data)
                }
                return CloudBackupHTTPResponse(statusCode: 404, headers: [:], body: Data())
            }

            if method == "DELETE" {
                storageLock.withLock { _ = objects.removeValue(forKey: path) }
                return CloudBackupHTTPResponse(statusCode: 204, headers: [:], body: Data())
            }

            return CloudBackupHTTPResponse(statusCode: 400, headers: [:], body: Data())
        }

        let config = AWSS3BackupConfig(bucket: "voiz-test-bucket", region: "us-east-1", prefix: "voiz-backups")
        let creds = CloudBackupCredentialsRecord(
            awsS3AccessKeyID: "SYNTHETIC_KEY",
            awsS3SecretAccessKey: "SYNTHETIC_SECRET"
        )
        let provider = try S3CompatibleBackupProvider.awsS3(config: config, credentials: creds, httpClient: client)

        let info = try await provider.testConnection()
        #expect(info.destinationSummary == "voiz-test-bucket/voiz-backups")

        let listed = try await provider.listKeys(prefix: "")
        #expect(listed.map(\.key) == ["a.json", "b.json"])

        try await provider.uploadData(Data("hello".utf8), to: "notes/test.json", contentType: "application/json")
        #expect(try await provider.objectExists(key: "notes/test.json") == true)
        #expect(try await provider.objectExists(key: "notes/missing.json") == false)
        #expect(try await provider.downloadData(from: "notes/test.json") == Data("hello".utf8))

        // Large file > 8 MB triggers S3 Multipart Upload
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voiz-s3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largeFile = tempDir.appendingPathComponent("big.caf")
        let largePayload = Data(repeating: 0xAB, count: 8 * 1_024 * 1_024 + 512)
        try largePayload.write(to: largeFile)

        try await provider.uploadFile(at: largeFile, to: "blobs/big.bin", contentType: "application/octet-stream", progress: nil)
        let downloadedFile = tempDir.appendingPathComponent("downloaded.caf")
        try await provider.downloadFile(from: "blobs/big.bin", to: downloadedFile, progress: nil)
        #expect(try Data(contentsOf: downloadedFile) == largePayload)

        try await provider.deleteObject(key: "notes/test.json")
        #expect(try await provider.objectExists(key: "notes/test.json") == false)

        // Multipart abort on part failure
        failPartTwo = true
        await #expect(throws: CloudBackupError.self) {
            try await provider.uploadFile(at: largeFile, to: "blobs/fail.bin", contentType: "application/octet-stream", progress: nil)
        }
        #expect(abortedUploadIDs == ["up-123"])
    }

    @Test("Cloudflare R2: usa endpoint R2 padrão, jurisdicional, path-style e região auto")
    func cloudflareR2EndpointsAndSigning() async throws {
        let client = MockCloudBackupHTTPClient { request, _ in
            if request.httpMethod == "GET" && request.url?.query?.contains("list-type=2") == true {
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data("<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>".utf8))
            }
            return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data())
        }

        let creds = CloudBackupCredentialsRecord(
            cloudflareR2AccessKeyID: "SYNTHETIC_R2_ID",
            cloudflareR2SecretAccessKey: "SYNTHETIC_R2_SECRET"
        )
        let defaultConfig = CloudflareR2BackupConfig(accountID: "0123456789abcdef0123456789abcdef", bucket: "voiz-r2", prefix: "backups")
        let defaultR2 = try S3CompatibleBackupProvider.cloudflareR2(config: defaultConfig, credentials: creds, httpClient: client)
        try await defaultR2.uploadData(Data("r2".utf8), to: "latest.json", contentType: "application/json")

        let jurisdictionConfig = CloudflareR2BackupConfig(
            accountID: "ignored",
            bucket: "voiz-eu",
            prefix: "",
            jurisdictionEndpoint: "https://acct.eu.r2.cloudflarestorage.com"
        )
        let euR2 = try S3CompatibleBackupProvider.cloudflareR2(config: jurisdictionConfig, credentials: creds, httpClient: client)
        _ = try await euR2.testConnection()

        #expect(client.recordedRequests.count == 2)
        let first = client.recordedRequests[0]
        #expect(first.url.host == "0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com")
        #expect(first.url.path == "/voiz-r2/backups/latest.json")
        #expect(first.headers["Authorization"]?.contains("/auto/s3/aws4_request") == true)

        let second = client.recordedRequests[1]
        #expect(second.url.host == "acct.eu.r2.cloudflarestorage.com")
        #expect(second.url.path == "/voiz-eu")
    }

    @Test("Dropbox: escaping Unicode em Dropbox-API-Arg, chunked upload, listagem e refresh 401")
    func dropboxHeaderEscapingUploadSessionAndRefresh() async throws {
        let encodedHeader = try DropboxAPIHeaderEncoder.encodeJSON(["path": "/Voiz/reunião 🚀.json"])
        #expect(encodedHeader.contains("\\u00e3"))
        #expect(encodedHeader.contains("\\ud83d\\ude80"))

        let lock = NSLock()
        nonisolated(unsafe) var files: [String: Data] = [:]
        nonisolated(unsafe) var sessionBuffer = Data()
        nonisolated(unsafe) var refreshCount = 0
        nonisolated(unsafe) var rejectOldToken = true

        let client = MockCloudBackupHTTPClient { request, body in
            let url = request.url!
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            if rejectOldToken && auth == "Bearer EXPIRED_TOKEN" {
                return CloudBackupHTTPResponse(statusCode: 401, headers: [:], body: Data())
            }

            switch url.path {
            case "/2/users/get_current_account":
                return CloudBackupHTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"name":{"display_name":"Test User"},"email":"user@example.invalid"}"#.utf8)
                )
            case "/2/files/upload":
                let arg = request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""
                let argObj = try JSONSerialization.jsonObject(with: Data(arg.utf8)) as! [String: Any]
                let path = argObj["path"] as! String
                lock.withLock { files[path] = body }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
            case "/2/files/upload_session/start":
                lock.withLock { sessionBuffer = body }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"session_id":"sess-1"}"#.utf8))
            case "/2/files/upload_session/append_v2":
                lock.withLock { sessionBuffer.append(body) }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data())
            case "/2/files/upload_session/finish":
                let arg = request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""
                let argObj = try JSONSerialization.jsonObject(with: Data(arg.utf8)) as! [String: Any]
                let commit = argObj["commit"] as! [String: Any]
                let path = commit["path"] as! String
                lock.withLock {
                    sessionBuffer.append(body)
                    files[path] = sessionBuffer
                }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
            case "/2/files/list_folder":
                let json = #"{"entries":[{"tag_placeholder":1,".tag":"file","path_display":"/VoizBackup/small.json","size":5}],"cursor":"c1","has_more":true}"#
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
            case "/2/files/list_folder/continue":
                let json = #"{"entries":[{".tag":"file","path_display":"/VoizBackup/blobs/big.bin","size":8388708}],"cursor":"c2","has_more":false}"#
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
            case "/2/files/download":
                let arg = request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""
                let argObj = try JSONSerialization.jsonObject(with: Data(arg.utf8)) as! [String: Any]
                let path = argObj["path"] as! String
                if let data = lock.withLock({ files[path] }) {
                    return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: data)
                }
                return CloudBackupHTTPResponse(statusCode: 409, headers: [:], body: Data(#"{"error_summary":"path/not_found/"}"#.utf8))
            case "/2/files/delete_v2":
                let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                let path = obj["path"] as! String
                lock.withLock { _ = files.removeValue(forKey: path) }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
            default:
                return CloudBackupHTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }

        let creds = CloudBackupCredentialsRecord(
            dropboxAccessToken: "EXPIRED_TOKEN",
            dropboxRefreshToken: "SYNTHETIC_REFRESH"
        )
        let provider = try DropboxBackupProvider(
            config: DropboxBackupConfig(appKey: "SYNTHETIC_APP_KEY", folderPath: "/VoizBackup"),
            credentials: creds,
            httpClient: client,
            onTokenRefresh: {
                lock.withLock {
                    refreshCount += 1
                    rejectOldToken = false
                }
                return CloudBackupOAuthTokens(accessToken: "FRESH_TOKEN", refreshToken: nil, expiresAt: Date().addingTimeInterval(3600))
            }
        )

        let info = try await provider.testConnection()
        #expect(refreshCount == 1)
        #expect(info.accountEmail == "user@example.invalid")

        try await provider.uploadData(Data("hello".utf8), to: "small.json", contentType: "application/json")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voiz-dbx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largeFile = tempDir.appendingPathComponent("big.caf")
        let largeData = Data(repeating: 0xCD, count: 8 * 1_024 * 1_024 + 100)
        try largeData.write(to: largeFile)
        try await provider.uploadFile(at: largeFile, to: "blobs/big.bin", contentType: "application/octet-stream", progress: nil)

        let list = try await provider.listKeys(prefix: "")
        #expect(list.map(\.key) == ["small.json", "blobs/big.bin"])

        let out = tempDir.appendingPathComponent("out.caf")
        try await provider.downloadFile(from: "blobs/big.bin", to: out, progress: nil)
        #expect(try Data(contentsOf: out) == largeData)

        try await provider.deleteObject(key: "small.json")
        await #expect(throws: CloudBackupError.objectNotFound("small.json")) {
            _ = try await provider.downloadData(from: "small.json")
        }
    }

    @Test("Google Drive: hierarquia de pastas, upload multipart e resumable 308, listagem BFS e 403 fallback")
    func googleDriveFoldersResumableAndFallback() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var folderCounter = 0
        nonisolated(unsafe) var fileCounter = 0
        nonisolated(unsafe) var folders: [String: (id: String, name: String, parent: String)] = [:]
        nonisolated(unsafe) var files: [String: (id: String, name: String, parent: String, key: String, data: Data)] = [:]
        nonisolated(unsafe) var resumableBuffer = Data()
        nonisolated(unsafe) var resumableMeta: (name: String, parent: String, key: String) = ("", "", "")
        nonisolated(unsafe) var refreshCount = 0
        nonisolated(unsafe) var rejectOldToken = true

        let client = MockCloudBackupHTTPClient { request, body in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""

            if url.host == "www.googleapis.com" && rejectOldToken && auth == "Bearer EXPIRED_GDRIVE" {
                return CloudBackupHTTPResponse(statusCode: 401, headers: [:], body: Data())
            }

            if url.path == "/drive/v3/about" {
                // Verify 403 fallback path works seamlessly.
                return CloudBackupHTTPResponse(statusCode: 403, headers: [:], body: Data())
            }

            if url.path == "/drive/v3/files" && method == "GET" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let q = comps?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""
                return lock.withLock {
                    if q.contains("mimeType = 'application/vnd.google-apps.folder'") {
                        let matched = folders.values.filter { folder in
                            q.contains("name = '\(folder.name)'") && q.contains("'\(folder.parent)' in parents")
                        }.map { ["id": $0.id, "name": $0.name, "mimeType": "application/vnd.google-apps.folder"] }
                        let payload = try! JSONSerialization.data(withJSONObject: ["files": matched])
                        return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: payload)
                    } else if q.contains("mimeType != 'application/vnd.google-apps.folder'") {
                        let matched = files.values.filter { file in
                            q.contains("name = '\(file.name)'") && q.contains("'\(file.parent)' in parents")
                        }.map { ["id": $0.id, "name": $0.name] }
                        let payload = try! JSONSerialization.data(withJSONObject: ["files": matched])
                        return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: payload)
                    } else if q == "trashed = false" {
                        let payload = try! JSONSerialization.data(withJSONObject: ["files": []])
                        return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: payload)
                    } else {
                        var children: [[String: Any]] = []
                        for f in folders.values where q.contains("'\(f.parent)' in parents") {
                            children.append(["id": f.id, "name": f.name, "mimeType": "application/vnd.google-apps.folder"])
                        }
                        for f in files.values where q.contains("'\(f.parent)' in parents") {
                            children.append([
                                "id": f.id,
                                "name": f.name,
                                "mimeType": "application/octet-stream",
                                "size": String(f.data.count),
                                "appProperties": ["voizKey": f.key]
                            ])
                        }
                        let payload = try! JSONSerialization.data(withJSONObject: ["files": children])
                        return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: payload)
                    }
                }
            }

            if url.path == "/drive/v3/files" && method == "POST" {
                let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                let name = obj["name"] as! String
                let parents = (obj["parents"] as? [String]) ?? ["root"]
                let parent = parents.first ?? "root"
                let id = lock.withLock { () -> String in
                    folderCounter += 1
                    let id = "fld-\(folderCounter)"
                    folders[id] = (id, name, parent)
                    return id
                }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(id)"}"#.utf8))
            }

            if url.path == "/upload/drive/v3/files" && url.query?.contains("uploadType=multipart") == true {
                let raw = String(decoding: body, as: UTF8.self)
                let sections = raw.components(separatedBy: "\r\n\r\n")
                let metaPart = sections[1].components(separatedBy: "\r\n--").first!
                let metaObj = try JSONSerialization.jsonObject(with: Data(metaPart.utf8)) as! [String: Any]
                let name = metaObj["name"] as! String
                let parent = ((metaObj["parents"] as? [String]) ?? ["root"]).first!
                let appProps = (metaObj["appProperties"] as? [String: String]) ?? [:]
                let key = appProps["voizKey"] ?? name
                let payloadStr = sections[2].components(separatedBy: "\r\n--").first!
                let id = lock.withLock { () -> String in
                    fileCounter += 1
                    let id = "file-\(fileCounter)"
                    files[id] = (id, name, parent, key, Data(payloadStr.utf8))
                    return id
                }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(id)"}"#.utf8))
            }

            if url.path == "/upload/drive/v3/files" && url.query?.contains("uploadType=resumable") == true {
                let metaObj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                let name = metaObj["name"] as! String
                let parent = ((metaObj["parents"] as? [String]) ?? ["root"]).first!
                let key = ((metaObj["appProperties"] as? [String: String]) ?? [:])["voizKey"] ?? name
                lock.withLock {
                    resumableBuffer = Data()
                    resumableMeta = (name, parent, key)
                }
                return CloudBackupHTTPResponse(
                    statusCode: 200,
                    headers: ["Location": "https://upload.example.invalid/session/resumable-1"],
                    body: Data()
                )
            }

            if url.path == "/session/resumable-1" && method == "PUT" {
                let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
                let parts = range.replacingOccurrences(of: "bytes ", with: "").split(separator: "/")
                let bounds = parts[0].split(separator: "-")
                let endByte = Int64(bounds[1])!
                let totalBytes = Int64(parts[1])!
                lock.withLock { resumableBuffer.append(body) }
                if endByte + 1 < totalBytes {
                    return CloudBackupHTTPResponse(statusCode: 308, headers: [:], body: Data())
                }
                let id = lock.withLock { () -> String in
                    fileCounter += 1
                    let id = "file-\(fileCounter)"
                    files[id] = (id, resumableMeta.name, resumableMeta.parent, resumableMeta.key, resumableBuffer)
                    return id
                }
                return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(id)"}"#.utf8))
            }

            if url.path.hasPrefix("/drive/v3/files/") && method == "GET" {
                let id = String(url.path.dropFirst("/drive/v3/files/".count))
                if let file = lock.withLock({ files[id] }) {
                    return CloudBackupHTTPResponse(statusCode: 200, headers: [:], body: file.data)
                }
                return CloudBackupHTTPResponse(statusCode: 404, headers: [:], body: Data())
            }

            if url.path.hasPrefix("/drive/v3/files/") && method == "DELETE" {
                let id = String(url.path.dropFirst("/drive/v3/files/".count))
                lock.withLock { _ = files.removeValue(forKey: id) }
                return CloudBackupHTTPResponse(statusCode: 204, headers: [:], body: Data())
            }

            return CloudBackupHTTPResponse(statusCode: 400, headers: [:], body: Data())
        }

        let creds = CloudBackupCredentialsRecord(
            googleDriveAccessToken: "EXPIRED_GDRIVE",
            googleDriveRefreshToken: "SYNTHETIC_GD_REFRESH"
        )
        let provider = try GoogleDriveBackupProvider(
            config: GoogleDriveBackupConfig(clientID: "SYNTHETIC_CLIENT_ID", folderName: "VoizBackup"),
            credentials: creds,
            httpClient: client,
            onTokenRefresh: {
                lock.withLock {
                    refreshCount += 1
                    rejectOldToken = false
                }
                return CloudBackupOAuthTokens(accessToken: "FRESH_GDRIVE", refreshToken: nil, expiresAt: Date().addingTimeInterval(3600))
            }
        )

        let info = try await provider.testConnection()
        #expect(refreshCount == 1)
        #expect(info.destinationSummary == "VoizBackup")

        try await provider.uploadData(Data("index".utf8), to: "snapshots/index.json", contentType: "application/json")
        #expect(try await provider.objectExists(key: "snapshots/index.json") == true)
        #expect(try await provider.downloadData(from: "snapshots/index.json") == Data("index".utf8))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voiz-gd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largeFile = tempDir.appendingPathComponent("audio.caf")
        let largeData = Data(repeating: 0xEF, count: 8 * 1_024 * 1_024 + 256)
        try largeData.write(to: largeFile)
        try await provider.uploadFile(at: largeFile, to: "blobs/ab/audio.bin", contentType: "application/octet-stream", progress: nil)

        let listed = try await provider.listKeys(prefix: "")
        #expect(Set(listed.map(\.key)) == Set(["snapshots/index.json", "blobs/ab/audio.bin"]))

        let out = tempDir.appendingPathComponent("out.caf")
        try await provider.downloadFile(from: "blobs/ab/audio.bin", to: out, progress: nil)
        #expect(try Data(contentsOf: out) == largeData)

        try await provider.deleteObject(key: "snapshots/index.json")
        #expect(try await provider.objectExists(key: "snapshots/index.json") == false)
    }

    @Test("OAuth PKCE: gera S256 válido, URLs e valida callback HTTP")
    func oauthPKCEAndCallbackParsing() throws {
        let pkce = try CloudBackupPKCE.generate()
        let expectedChallenge = CloudBackupPKCE.base64URLEncode(Data(SHA256.hash(data: Data(pkce.verifier.utf8))))
        #expect(pkce.challenge == expectedChallenge)
        #expect(!pkce.verifier.contains("="))

        let state = try CloudBackupPKCE.generateState()
        let dbxURL = try CloudBackupOAuthHelper.dropboxAuthorizationURL(
            appKey: "SYNTHETIC_APP_KEY",
            redirectURI: "http://127.0.0.1:43822/oauth/dropbox/callback",
            pkce: pkce,
            state: state
        )
        #expect(dbxURL.host == "www.dropbox.com")
        #expect(dbxURL.query?.contains("token_access_type=offline") == true)
        #expect(dbxURL.query?.contains("code_challenge_method=S256") == true)

        let gdURL = try CloudBackupOAuthHelper.googleDriveAuthorizationURL(
            clientID: "SYNTHETIC_CLIENT",
            redirectURI: "http://127.0.0.1:43822/oauth/google/callback",
            pkce: pkce,
            state: state
        )
        #expect(gdURL.host == "accounts.google.com")
        #expect(gdURL.query?.contains("access_type=offline") == true)

        let okRaw = "GET /oauth/dropbox/callback?code=AUTH_CODE_123&state=\(state) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        let code = try CloudBackupOAuthHelper.parseOAuthCallbackHTTPRequest(
            okRaw,
            expectedPath: "/oauth/dropbox/callback",
            expectedState: state
        )
        #expect(code == "AUTH_CODE_123")

        let badStateRaw = "GET /oauth/dropbox/callback?code=AUTH_CODE_123&state=WRONG HTTP/1.1\r\n\r\n"
        #expect(throws: CloudBackupError.self) {
            _ = try CloudBackupOAuthHelper.parseOAuthCallbackHTTPRequest(
                badStateRaw,
                expectedPath: "/oauth/dropbox/callback",
                expectedState: state
            )
        }

        let deniedRaw = "GET /oauth/google/callback?error=access_denied&state=\(state) HTTP/1.1\r\n\r\n"
        #expect(throws: CloudBackupError.oauthCancelled) {
            _ = try CloudBackupOAuthHelper.parseOAuthCallbackHTTPRequest(
                deniedRaw,
                expectedPath: "/oauth/google/callback",
                expectedState: state
            )
        }
    }
}
