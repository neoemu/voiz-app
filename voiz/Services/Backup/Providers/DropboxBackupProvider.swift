import Foundation

nonisolated enum DropboxAPIHeaderEncoder {
    /// Dropbox requires `Dropbox-API-Arg` headers to escape every non-ASCII Unicode scalar
    /// (> 0x7E) as `\uXXXX` (including surrogate pairs for astral scalars).
    static func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let raw = String(data: data, encoding: .utf8) else {
            throw CloudBackupError.providerError(statusCode: 0, message: "Unable to encode Dropbox header JSON")
        }
        var escaped = ""
        escaped.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v <= 0x7E {
                escaped.unicodeScalars.append(scalar)
            } else if v <= 0xFFFF {
                escaped += String(format: "\\u%04x", v)
            } else {
                let adjusted = v - 0x10000
                let high = 0xD800 + (adjusted >> 10)
                let low = 0xDC00 + (adjusted & 0x3FF)
                escaped += String(format: "\\u%04x\\u%04x", high, low)
            }
        }
        return escaped
    }
}

nonisolated final class DropboxBackupProvider: CloudBackupObjectStore {
    let providerKind: CloudBackupProviderKind = .dropbox
    private let rootFolderPath: String
    private let tokenCoordinator: TokenCoordinator
    private let httpClient: any CloudBackupHTTPClient
    private let chunkSize = 8 * 1_024 * 1_024

    private actor TokenCoordinator {
        private var accessToken: String
        private var expiresAt: Date?
        private let refreshHandler: (@Sendable () async throws -> CloudBackupOAuthTokens)?

        init(
            accessToken: String,
            expiresAt: Date?,
            refreshHandler: (@Sendable () async throws -> CloudBackupOAuthTokens)?
        ) {
            self.accessToken = accessToken
            self.expiresAt = expiresAt
            self.refreshHandler = refreshHandler
        }

        func validAccessToken(forceRefresh: Bool = false) async throws -> String {
            let needsRefresh = forceRefresh
                || accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || (expiresAt.map { $0.timeIntervalSinceNow <= 60 } ?? false)
            if needsRefresh, let refreshHandler {
                let updated = try await refreshHandler()
                self.accessToken = updated.accessToken
                self.expiresAt = updated.expiresAt
                return updated.accessToken
            }
            guard !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CloudBackupError.missingCredentials(.dropbox)
            }
            return accessToken
        }
    }

    init(
        config: DropboxBackupConfig,
        credentials: CloudBackupCredentialsRecord,
        httpClient: any CloudBackupHTTPClient = URLSessionCloudBackupHTTPClient(),
        onTokenRefresh: (@Sendable () async throws -> CloudBackupOAuthTokens)? = nil
    ) throws {
        guard credentials.hasCredentials(for: .dropbox) else {
            throw CloudBackupError.missingCredentials(.dropbox)
        }
        self.rootFolderPath = config.normalizedFolderPath
        self.httpClient = httpClient
        self.tokenCoordinator = TokenCoordinator(
            accessToken: credentials.dropboxAccessToken.trimmingCharacters(in: .whitespacesAndNewlines),
            expiresAt: credentials.dropboxExpiresAt,
            refreshHandler: onTokenRefresh
        )
    }

    func testConnection() async throws -> CloudBackupConnectionInfo {
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!)
        request.httpMethod = "POST"
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: "")

        struct AccountResponse: Decodable {
            struct Name: Decodable { let display_name: String? }
            let name: Name?
            let email: String?
        }

        let decoded = try JSONDecoder().decode(AccountResponse.self, from: response.body)
        return CloudBackupConnectionInfo(
            provider: .dropbox,
            accountDisplayName: decoded.name?.display_name,
            accountEmail: decoded.email,
            destinationSummary: rootFolderPath
        )
    }

    func objectExists(key: String) async throws -> Bool {
        let full = try fullPath(for: key)
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/get_metadata")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": full])
        let response = try await sendAuthenticated(request)
        if response.statusCode == 409, isNotFound(response.body) {
            return false
        }
        try validateResponse(response, key: key)
        return true
    }

    func listKeys(prefix relativePrefix: String) async throws -> [CloudBackupRemoteObject] {
        let cleanPrefix = CloudBackupKeyPath.normalizePrefix(relativePrefix)
        let listPath = cleanPrefix.isEmpty ? rootFolderPath : "\(rootFolderPath)/\(cleanPrefix)"

        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "path": listPath,
            "recursive": true,
            "include_deleted": false
        ])

        var response = try await sendAuthenticated(request)
        if response.statusCode == 409, isNotFound(response.body) {
            return []
        }
        try validateResponse(response, key: cleanPrefix)

        struct ListPage: Decodable {
            struct Entry: Decodable {
                let tag: String
                let path_display: String?
                let path_lower: String?
                let size: Int64?
                let server_modified: String?

                private enum CodingKeys: String, CodingKey {
                    case tag = ".tag"
                    case path_display, path_lower, size, server_modified
                }
            }
            let entries: [Entry]
            let cursor: String
            let has_more: Bool
        }

        let isoFormatter = ISO8601DateFormatter()
        var objects: [CloudBackupRemoteObject] = []

        while true {
            let page = try JSONDecoder().decode(ListPage.self, from: response.body)
            for entry in page.entries where entry.tag == "file" {
                let rawPath = entry.path_display ?? entry.path_lower ?? ""
                if let rel = relativeKey(fromFullPath: rawPath) {
                    let modified = entry.server_modified.flatMap { isoFormatter.date(from: $0) }
                    objects.append(CloudBackupRemoteObject(key: rel, size: entry.size ?? 0, modifiedAt: modified))
                }
            }
            guard page.has_more else { break }

            var contRequest = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder/continue")!)
            contRequest.httpMethod = "POST"
            contRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            contRequest.httpBody = try JSONSerialization.data(withJSONObject: ["cursor": page.cursor])
            response = try await sendAuthenticated(contRequest)
            try validateResponse(response, key: cleanPrefix)
        }

        return objects
    }

    func uploadData(_ data: Data, to key: String, contentType: String) async throws {
        try await uploadSmallData(data, to: key)
    }

    func uploadFile(
        at fileURL: URL,
        to key: String,
        contentType: String,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size <= Int64(chunkSize) {
            let data = try Data(contentsOf: fileURL)
            try await uploadSmallData(data, to: key)
            progress?(size)
            return
        }

        let full = try fullPath(for: key)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let firstChunk = try handle.read(upToCount: chunkSize) ?? Data()
        let sessionID = try await startUploadSession(chunk: firstChunk, key: key)
        var offset = Int64(firstChunk.count)
        progress?(offset)

        while true {
            try Task.checkCancellation()
            let nextChunk = try handle.read(upToCount: chunkSize) ?? Data()
            if nextChunk.isEmpty { break }
            if offset + Int64(nextChunk.count) >= size {
                try await finishUploadSession(sessionID: sessionID, offset: offset, chunk: nextChunk, fullPath: full, key: key)
                offset += Int64(nextChunk.count)
                progress?(offset)
                return
            } else {
                try await appendUploadSession(sessionID: sessionID, offset: offset, chunk: nextChunk, key: key)
                offset += Int64(nextChunk.count)
                progress?(offset)
            }
        }

        try await finishUploadSession(sessionID: sessionID, offset: offset, chunk: Data(), fullPath: full, key: key)
    }

    func downloadData(from key: String) async throws -> Data {
        let full = try fullPath(for: key)
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
        request.httpMethod = "POST"
        request.setValue(try DropboxAPIHeaderEncoder.encodeJSON(["path": full]), forHTTPHeaderField: "Dropbox-API-Arg")
        let response = try await sendAuthenticated(request)
        if response.statusCode == 409, isNotFound(response.body) {
            throw CloudBackupError.objectNotFound(key)
        }
        try validateResponse(response, key: key)
        return response.body
    }

    func downloadFile(
        from key: String,
        to destinationURL: URL,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let full = try fullPath(for: key)
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
        request.httpMethod = "POST"
        request.setValue(try DropboxAPIHeaderEncoder.encodeJSON(["path": full]), forHTTPHeaderField: "Dropbox-API-Arg")
        let response = try await downloadAuthenticated(request, to: destinationURL)
        if response.statusCode == 409, isNotFound(response.body) {
            throw CloudBackupError.objectNotFound(key)
        }
        try validateResponse(response, key: key)
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        progress?(size)
    }

    func deleteObject(key: String) async throws {
        let full = try fullPath(for: key)
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/delete_v2")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": full])
        let response = try await sendAuthenticated(request)
        if response.statusCode == 409, isNotFound(response.body) {
            return
        }
        try validateResponse(response, key: key)
    }

    // MARK: - Private Helpers

    private func uploadSmallData(_ data: Data, to key: String) async throws {
        let full = try fullPath(for: key)
        let arg = try DropboxAPIHeaderEncoder.encodeJSON([
            "path": full,
            "mode": "overwrite",
            "autorename": false,
            "mute": true
        ])
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
        request.httpBody = data
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
    }

    private func startUploadSession(chunk: Data, key: String) async throws -> String {
        let arg = try DropboxAPIHeaderEncoder.encodeJSON(["close": false])
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload_session/start")!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
        request.httpBody = chunk
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
        struct SessionResponse: Decodable { let session_id: String }
        return try JSONDecoder().decode(SessionResponse.self, from: response.body).session_id
    }

    private func appendUploadSession(sessionID: String, offset: Int64, chunk: Data, key: String) async throws {
        let arg = try DropboxAPIHeaderEncoder.encodeJSON([
            "cursor": ["session_id": sessionID, "offset": offset],
            "close": false
        ])
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload_session/append_v2")!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
        request.httpBody = chunk
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
    }

    private func finishUploadSession(sessionID: String, offset: Int64, chunk: Data, fullPath: String, key: String) async throws {
        let arg = try DropboxAPIHeaderEncoder.encodeJSON([
            "cursor": ["session_id": sessionID, "offset": offset],
            "commit": [
                "path": fullPath,
                "mode": "overwrite",
                "autorename": false,
                "mute": true
            ]
        ])
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload_session/finish")!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
        request.httpBody = chunk
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
    }

    private func sendAuthenticated(_ baseRequest: URLRequest) async throws -> CloudBackupHTTPResponse {
        try await CloudBackupRetry.run {
            let token = try await self.tokenCoordinator.validAccessToken(forceRefresh: false)
            var request = baseRequest
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            var response = try await self.httpClient.send(request)
            if response.statusCode == 401 {
                let refreshed = try await self.tokenCoordinator.validAccessToken(forceRefresh: true)
                request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
                response = try await self.httpClient.send(request)
            }
            if response.statusCode == 429 {
                let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
                throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
            }
            if [500, 502, 503, 504].contains(response.statusCode) {
                throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Dropbox transient error")
            }
            return response
        }
    }

    private func downloadAuthenticated(_ baseRequest: URLRequest, to destinationURL: URL) async throws -> CloudBackupHTTPResponse {
        try await CloudBackupRetry.run {
            let token = try await self.tokenCoordinator.validAccessToken(forceRefresh: false)
            var request = baseRequest
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            var response = try await self.httpClient.downloadFile(request, to: destinationURL)
            if response.statusCode == 401 {
                let refreshed = try await self.tokenCoordinator.validAccessToken(forceRefresh: true)
                request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
                response = try await self.httpClient.downloadFile(request, to: destinationURL)
            }
            if response.statusCode == 429 {
                let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
                throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
            }
            if [500, 502, 503, 504].contains(response.statusCode) {
                throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Dropbox transient error")
            }
            return response
        }
    }

    private func fullPath(for relativeKey: String) throws -> String {
        let clean = try CloudBackupKeyPath.validateRelativeKey(relativeKey)
        return "\(rootFolderPath)/\(clean)"
    }

    private func relativeKey(fromFullPath fullPath: String) -> String? {
        let expected = rootFolderPath.lowercased() + "/"
        guard fullPath.lowercased().hasPrefix(expected) else { return nil }
        return String(fullPath.dropFirst(expected.count))
    }

    private func isNotFound(_ body: Data) -> Bool {
        let text = String(data: body, encoding: .utf8) ?? ""
        return text.contains("not_found")
    }

    private func validateResponse(_ response: CloudBackupHTTPResponse, key: String) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        if response.statusCode == 401 {
            throw CloudBackupError.authenticationFailed(.dropbox)
        }
        if response.statusCode == 429 {
            let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
            throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
        }
        let bodyText = String(data: response.body, encoding: .utf8) ?? "HTTP \(response.statusCode)"
        if response.statusCode == 409 && isNotFound(response.body) {
            throw CloudBackupError.objectNotFound(key)
        }
        throw CloudBackupError.providerError(statusCode: response.statusCode, message: bodyText)
    }
}
