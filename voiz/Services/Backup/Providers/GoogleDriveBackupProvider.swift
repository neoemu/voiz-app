import Foundation

nonisolated final class GoogleDriveBackupProvider: CloudBackupObjectStore {
    let providerKind: CloudBackupProviderKind = .googleDrive
    private let folderName: String
    private let parentFolderID: String
    private let state: DriveState
    private let httpClient: any CloudBackupHTTPClient
    private let chunkSize = 8 * 1_024 * 1_024

    private actor DriveState {
        private var accessToken: String
        private var expiresAt: Date?
        private let refreshHandler: (@Sendable () async throws -> CloudBackupOAuthTokens)?
        private var folderIDCache: [String: String] = [:]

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
                throw CloudBackupError.missingCredentials(.googleDrive)
            }
            return accessToken
        }

        func cachedFolderID(for path: String) -> String? {
            folderIDCache[path]
        }

        func cacheFolderID(_ id: String, for path: String) {
            folderIDCache[path] = id
        }
    }

    init(
        config: GoogleDriveBackupConfig,
        credentials: CloudBackupCredentialsRecord,
        httpClient: any CloudBackupHTTPClient = URLSessionCloudBackupHTTPClient(),
        onTokenRefresh: (@Sendable () async throws -> CloudBackupOAuthTokens)? = nil
    ) throws {
        guard credentials.hasCredentials(for: .googleDrive) else {
            throw CloudBackupError.missingCredentials(.googleDrive)
        }
        self.folderName = config.normalizedFolderName
        self.parentFolderID = config.normalizedParentFolderID
        self.httpClient = httpClient
        self.state = DriveState(
            accessToken: credentials.googleDriveAccessToken.trimmingCharacters(in: .whitespacesAndNewlines),
            expiresAt: credentials.googleDriveExpiresAt,
            refreshHandler: onTokenRefresh
        )
    }

    func testConnection() async throws -> CloudBackupConnectionInfo {
        let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress)")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let response = try await sendAuthenticated(request)

        var displayName: String?
        var email: String?
        if (200..<300).contains(response.statusCode) {
            struct AboutPayload: Decodable {
                struct User: Decodable { let displayName: String?; let emailAddress: String? }
                let user: User?
            }
            let decoded = try? JSONDecoder().decode(AboutPayload.self, from: response.body)
            displayName = decoded?.user?.displayName
            email = decoded?.user?.emailAddress
        } else if response.statusCode == 403 {
            _ = try await queryFiles(query: "trashed = false", fields: "files(id)")
        } else {
            try validateResponse(response, key: "")
        }

        _ = try await ensureRootFolderID(createIfMissing: false)
        return CloudBackupConnectionInfo(
            provider: .googleDrive,
            accountDisplayName: displayName,
            accountEmail: email,
            destinationSummary: folderName
        )
    }

    func objectExists(key: String) async throws -> Bool {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        return try await findFileID(for: cleanKey) != nil
    }

    func listKeys(prefix relativePrefix: String) async throws -> [CloudBackupRemoteObject] {
        let cleanPrefix = CloudBackupKeyPath.normalizePrefix(relativePrefix)
        guard let rootID = try await ensureRootFolderID(createIfMissing: false) else {
            return []
        }

        var queue: [(id: String, relativeDir: String)] = [(rootID, "")]
        var results: [CloudBackupRemoteObject] = []
        let isoFraction: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        let isoPlain = ISO8601DateFormatter()

        while !queue.isEmpty {
            try Task.checkCancellation()
            let current = queue.removeFirst()
            var pageToken: String?
            repeat {
                let page = try await listChildren(folderID: current.id, pageToken: pageToken)
                for item in page.files {
                    let relativePath = current.relativeDir.isEmpty ? item.name : "\(current.relativeDir)/\(item.name)"
                    if item.mimeType == "application/vnd.google-apps.folder" {
                        if cleanPrefix.isEmpty
                            || cleanPrefix.hasPrefix(relativePath + "/")
                            || relativePath.hasPrefix(cleanPrefix) {
                            queue.append((item.id, relativePath))
                        }
                    } else {
                        let key = item.appProperties?["voizKey"] ?? relativePath
                        if cleanPrefix.isEmpty || key.hasPrefix(cleanPrefix) {
                            let size = item.size.flatMap(Int64.init) ?? 0
                            let date = item.modifiedTime.flatMap { isoFraction.date(from: $0) ?? isoPlain.date(from: $0) }
                            results.append(CloudBackupRemoteObject(key: key, size: size, modifiedAt: date))
                        }
                    }
                }
                pageToken = page.nextPageToken
            } while pageToken != nil
        }

        return results
    }

    func uploadData(_ data: Data, to key: String, contentType: String) async throws {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        let components = cleanKey.split(separator: "/").map(String.init)
        let fileName = components.last!
        let directoryComponents = Array(components.dropLast())
        let parentID = try await ensureFolderID(forDirectoryComponents: directoryComponents)

        if let existingID = try await findFile(name: fileName, parentID: parentID) {
            try await updateSmallFile(fileID: existingID, data: data, contentType: contentType, key: cleanKey)
        } else {
            try await createSmallMultipartFile(
                name: fileName,
                parentID: parentID,
                key: cleanKey,
                data: data,
                contentType: contentType
            )
        }
    }

    func uploadFile(
        at fileURL: URL,
        to key: String,
        contentType: String,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size <= Int64(chunkSize) {
            let data = try Data(contentsOf: fileURL)
            try await uploadData(data, to: cleanKey, contentType: contentType)
            progress?(size)
            return
        }

        let components = cleanKey.split(separator: "/").map(String.init)
        let fileName = components.last!
        let directoryComponents = Array(components.dropLast())
        let parentID = try await ensureFolderID(forDirectoryComponents: directoryComponents)
        let existingID = try await findFile(name: fileName, parentID: parentID)

        let sessionURL = try await initiateResumableUpload(
            fileID: existingID,
            name: fileName,
            parentID: parentID,
            key: cleanKey,
            totalBytes: size,
            contentType: contentType
        )

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var offset: Int64 = 0

        while offset < size {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            guard !chunk.isEmpty else { break }
            let endByte = offset + Int64(chunk.count) - 1
            var request = URLRequest(url: sessionURL)
            request.httpMethod = "PUT"
            request.httpBody = chunk
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
            request.setValue("bytes \(offset)-\(endByte)/\(size)", forHTTPHeaderField: "Content-Range")

            let response = try await CloudBackupRetry.run {
                let res = try await self.httpClient.send(request)
                if res.statusCode == 308 || (200..<300).contains(res.statusCode) {
                    return res
                }
                if res.statusCode == 429 {
                    let retryAfter = res.headerValue(forName: "Retry-After").flatMap(Int.init)
                    throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
                }
                if [500, 502, 503, 504].contains(res.statusCode) {
                    throw CloudBackupError.providerError(statusCode: res.statusCode, message: "Google Drive resumable upload transient error")
                }
                try self.validateResponse(res, key: cleanKey)
                return res
            }
            _ = response
            offset += Int64(chunk.count)
            progress?(offset)
        }
    }

    func downloadData(from key: String) async throws -> Data {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        guard let fileID = try await findFileID(for: cleanKey) else {
            throw CloudBackupError.objectNotFound(cleanKey)
        }
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)?alt=media")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: cleanKey)
        return response.body
    }

    func downloadFile(
        from key: String,
        to destinationURL: URL,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        guard let fileID = try await findFileID(for: cleanKey) else {
            throw CloudBackupError.objectNotFound(cleanKey)
        }
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)?alt=media")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let response = try await downloadAuthenticated(request, to: destinationURL)
        try validateResponse(response, key: cleanKey)
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        progress?(size)
    }

    func deleteObject(key: String) async throws {
        let cleanKey = try CloudBackupKeyPath.validateRelativeKey(key)
        guard let fileID = try await findFileID(for: cleanKey) else { return }
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)")!
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        let response = try await sendAuthenticated(request)
        if response.statusCode == 404 { return }
        try validateResponse(response, key: cleanKey)
    }

    // MARK: - Private Helpers

    private struct DriveFileItem: Decodable {
        let id: String
        let name: String
        let mimeType: String?
        let size: String?
        let modifiedTime: String?
        let appProperties: [String: String]?
    }

    private struct DriveFileListResponse: Decodable {
        let files: [DriveFileItem]
        let nextPageToken: String?
    }

    private func ensureRootFolderID(createIfMissing: Bool) async throws -> String? {
        if let cached = await state.cachedFolderID(for: "") {
            return cached
        }
        let parentConstraint = parentFolderID.isEmpty ? "'root' in parents" : "'\(Self.escapeDriveQuery(parentFolderID))' in parents"
        let query = "name = '\(Self.escapeDriveQuery(folderName))' and mimeType = 'application/vnd.google-apps.folder' and \(parentConstraint) and trashed = false"
        let items = try await queryFiles(query: query, fields: "files(id,name,mimeType)")
        if let existing = items.first {
            await state.cacheFolderID(existing.id, for: "")
            return existing.id
        }
        guard createIfMissing else { return nil }
        let parent = parentFolderID.isEmpty ? nil : parentFolderID
        let createdID = try await createFolder(name: folderName, parentID: parent)
        await state.cacheFolderID(createdID, for: "")
        return createdID
    }

    private func ensureFolderID(forDirectoryComponents components: [String]) async throws -> String {
        guard let rootID = try await ensureRootFolderID(createIfMissing: true) else {
            throw CloudBackupError.providerNotConfigured(.googleDrive)
        }
        var currentParentID = rootID
        var accumulated = ""
        for component in components {
            accumulated = accumulated.isEmpty ? component : "\(accumulated)/\(component)"
            if let cached = await state.cachedFolderID(for: accumulated) {
                currentParentID = cached
                continue
            }
            let query = "name = '\(Self.escapeDriveQuery(component))' and mimeType = 'application/vnd.google-apps.folder' and '\(Self.escapeDriveQuery(currentParentID))' in parents and trashed = false"
            let found = try await queryFiles(query: query, fields: "files(id,name,mimeType)")
            let resolvedID: String
            if let existing = found.first {
                resolvedID = existing.id
            } else {
                resolvedID = try await createFolder(name: component, parentID: currentParentID)
            }
            await state.cacheFolderID(resolvedID, for: accumulated)
            currentParentID = resolvedID
        }
        return currentParentID
    }

    private func findFolderID(forDirectoryComponents components: [String]) async throws -> String? {
        guard let rootID = try await ensureRootFolderID(createIfMissing: false) else { return nil }
        var currentParentID = rootID
        var accumulated = ""
        for component in components {
            accumulated = accumulated.isEmpty ? component : "\(accumulated)/\(component)"
            if let cached = await state.cachedFolderID(for: accumulated) {
                currentParentID = cached
                continue
            }
            let query = "name = '\(Self.escapeDriveQuery(component))' and mimeType = 'application/vnd.google-apps.folder' and '\(Self.escapeDriveQuery(currentParentID))' in parents and trashed = false"
            let found = try await queryFiles(query: query, fields: "files(id,name,mimeType)")
            guard let existing = found.first else { return nil }
            await state.cacheFolderID(existing.id, for: accumulated)
            currentParentID = existing.id
        }
        return currentParentID
    }

    private func findFileID(for key: String) async throws -> String? {
        let components = key.split(separator: "/").map(String.init)
        guard let fileName = components.last else { return nil }
        let dirComponents = Array(components.dropLast())
        guard let parentID = try await findFolderID(forDirectoryComponents: dirComponents) else { return nil }
        return try await findFile(name: fileName, parentID: parentID)
    }

    private func findFile(name: String, parentID: String) async throws -> String? {
        let query = "name = '\(Self.escapeDriveQuery(name))' and '\(Self.escapeDriveQuery(parentID))' in parents and mimeType != 'application/vnd.google-apps.folder' and trashed = false"
        let items = try await queryFiles(query: query, fields: "files(id,name)")
        return items.first?.id
    }

    private func createFolder(name: String, parentID: String?) async throws -> String {
        var metadata: [String: Any] = [
            "name": name,
            "mimeType": "application/vnd.google-apps.folder"
        ]
        if let parentID {
            metadata["parents"] = [parentID]
        }
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files")!)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: metadata)
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: name)
        struct Created: Decodable { let id: String }
        return try JSONDecoder().decode(Created.self, from: response.body).id
    }

    private func queryFiles(query: String, fields: String) async throws -> [DriveFileItem] {
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: fields),
            URLQueryItem(name: "pageSize", value: "100")
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: "")
        return try JSONDecoder().decode(DriveFileListResponse.self, from: response.body).files
    }

    private func listChildren(folderID: String, pageToken: String?) async throws -> DriveFileListResponse {
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        var items = [
            URLQueryItem(name: "q", value: "'\(Self.escapeDriveQuery(folderID))' in parents and trashed = false"),
            URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,appProperties)"),
            URLQueryItem(name: "pageSize", value: "1000")
        ]
        if let pageToken {
            items.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: "")
        return try JSONDecoder().decode(DriveFileListResponse.self, from: response.body)
    }

    private func createSmallMultipartFile(
        name: String,
        parentID: String,
        key: String,
        data: Data,
        contentType: String
    ) async throws {
        let boundary = "voiz-boundary-\(UUID().uuidString)"
        let metadata: [String: Any] = [
            "name": name,
            "parents": [parentID],
            "appProperties": ["voizKey": key]
        ]
        let metaDataBytes = try JSONSerialization.data(withJSONObject: metadata)

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(metaDataBytes)
        body.append(Data("\r\n--\(boundary)\r\n".utf8))
        body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart")!)
        request.httpMethod = "POST"
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
    }

    private func updateSmallFile(fileID: String, data: Data, contentType: String, key: String) async throws {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(fileID)?uploadType=media")!)
        request.httpMethod = "PATCH"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
    }

    private func initiateResumableUpload(
        fileID: String?,
        name: String,
        parentID: String,
        key: String,
        totalBytes: Int64,
        contentType: String
    ) async throws -> URL {
        let endpointString: String
        let method: String
        let metadata: [String: Any]
        if let fileID {
            endpointString = "https://www.googleapis.com/upload/drive/v3/files/\(fileID)?uploadType=resumable"
            method = "PATCH"
            metadata = ["name": name, "appProperties": ["voizKey": key]]
        } else {
            endpointString = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable"
            method = "POST"
            metadata = ["name": name, "parents": [parentID], "appProperties": ["voizKey": key]]
        }
        var request = URLRequest(url: URL(string: endpointString)!)
        request.httpMethod = method
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(String(totalBytes), forHTTPHeaderField: "X-Upload-Content-Length")
        request.setValue(contentType, forHTTPHeaderField: "X-Upload-Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: metadata)

        let response = try await sendAuthenticated(request)
        try validateResponse(response, key: key)
        guard let location = response.headerValue(forName: "Location"), let sessionURL = URL(string: location) else {
            throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Missing Google Drive resumable Location header")
        }
        return sessionURL
    }

    private func sendAuthenticated(_ baseRequest: URLRequest) async throws -> CloudBackupHTTPResponse {
        try await CloudBackupRetry.run {
            let token = try await self.state.validAccessToken(forceRefresh: false)
            var request = baseRequest
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            var response = try await self.httpClient.send(request)
            if response.statusCode == 401 {
                let refreshed = try await self.state.validAccessToken(forceRefresh: true)
                request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
                response = try await self.httpClient.send(request)
            }
            if response.statusCode == 429 {
                let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
                throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
            }
            if [500, 502, 503, 504].contains(response.statusCode) {
                throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Google Drive transient error")
            }
            return response
        }
    }

    private func downloadAuthenticated(_ baseRequest: URLRequest, to destinationURL: URL) async throws -> CloudBackupHTTPResponse {
        try await CloudBackupRetry.run {
            let token = try await self.state.validAccessToken(forceRefresh: false)
            var request = baseRequest
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            var response = try await self.httpClient.downloadFile(request, to: destinationURL)
            if response.statusCode == 401 {
                let refreshed = try await self.state.validAccessToken(forceRefresh: true)
                request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
                response = try await self.httpClient.downloadFile(request, to: destinationURL)
            }
            if response.statusCode == 429 {
                let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
                throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
            }
            if [500, 502, 503, 504].contains(response.statusCode) {
                throw CloudBackupError.providerError(statusCode: response.statusCode, message: "Google Drive transient error")
            }
            return response
        }
    }

    private func validateResponse(_ response: CloudBackupHTTPResponse, key: String) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        if response.statusCode == 401 {
            throw CloudBackupError.authenticationFailed(.googleDrive)
        }
        if response.statusCode == 404 {
            throw CloudBackupError.objectNotFound(key)
        }
        if response.statusCode == 429 {
            let retryAfter = response.headerValue(forName: "Retry-After").flatMap(Int.init)
            throw CloudBackupError.rateLimited(retryAfterSeconds: retryAfter)
        }
        let bodyText = String(data: response.body, encoding: .utf8) ?? "HTTP \(response.statusCode)"
        throw CloudBackupError.providerError(statusCode: response.statusCode, message: bodyText)
    }

    private static func escapeDriveQuery(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }
}
