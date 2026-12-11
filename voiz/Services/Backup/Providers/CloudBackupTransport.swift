import CryptoKit
import Foundation

nonisolated struct CloudBackupRemoteObject: Equatable, Sendable {
    let key: String
    let size: Int64
    let modifiedAt: Date?
}

nonisolated struct CloudBackupHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    func headerValue(forName name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

nonisolated protocol CloudBackupHTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> CloudBackupHTTPResponse
    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> CloudBackupHTTPResponse
    func downloadFile(_ request: URLRequest, to destinationURL: URL) async throws -> CloudBackupHTTPResponse
}

nonisolated protocol CloudBackupObjectStore: Sendable {
    var providerKind: CloudBackupProviderKind { get }
    func testConnection() async throws -> CloudBackupConnectionInfo
    func objectExists(key: String) async throws -> Bool
    func listKeys(prefix: String) async throws -> [CloudBackupRemoteObject]
    func uploadData(_ data: Data, to key: String, contentType: String) async throws
    func uploadFile(at fileURL: URL, to key: String, contentType: String, progress: (@Sendable (Int64) -> Void)?) async throws
    func downloadData(from key: String) async throws -> Data
    func downloadFile(from key: String, to destinationURL: URL, progress: (@Sendable (Int64) -> Void)?) async throws
    func deleteObject(key: String) async throws
}

nonisolated final class URLSessionCloudBackupHTTPClient: CloudBackupHTTPClient {
    private let session: URLSession

    static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 1_800
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    init(session: URLSession = URLSessionCloudBackupHTTPClient.makeDefaultSession()) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> CloudBackupHTTPResponse {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        return try buildResponse(response, body: data)
    }

    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> CloudBackupHTTPResponse {
        try Task.checkCancellation()
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        return try buildResponse(response, body: data)
    }

    func downloadFile(_ request: URLRequest, to destinationURL: URL) async throws -> CloudBackupHTTPResponse {
        try Task.checkCancellation()
        let (tempURL, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard let http = response as? HTTPURLResponse else {
            throw CloudBackupError.networkFailure(String(localized: "Resposta HTTP inválida."))
        }
        if (200..<300).contains(http.statusCode) {
            let fm = FileManager.default
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: tempURL, to: destinationURL)
            return CloudBackupHTTPResponse(statusCode: http.statusCode, headers: Self.normalizedHeaders(http), body: Data())
        }
        let errorBody = (try? Data(contentsOf: tempURL)) ?? Data()
        return CloudBackupHTTPResponse(statusCode: http.statusCode, headers: Self.normalizedHeaders(http), body: errorBody)
    }

    private func buildResponse(_ response: URLResponse, body: Data) throws -> CloudBackupHTTPResponse {
        guard let http = response as? HTTPURLResponse else {
            throw CloudBackupError.networkFailure(String(localized: "Resposta HTTP inválida."))
        }
        return CloudBackupHTTPResponse(
            statusCode: http.statusCode,
            headers: Self.normalizedHeaders(http),
            body: body
        )
    }

    private static func normalizedHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (rawKey, rawValue) in response.allHeaderFields {
            if let key = rawKey as? String, let value = rawValue as? String {
                headers[key] = value
            }
        }
        return headers
    }
}

nonisolated enum CloudBackupRetry {
    static func run<T>(
        maxAttempts: Int = 3,
        sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CloudBackupError {
                guard attempt < maxAttempts, let delay = retryDelay(for: error, attempt: attempt) else {
                    throw error
                }
                try await sleep(delay)
            } catch let urlError as URLError where isTransient(urlError) {
                guard attempt < maxAttempts else {
                    throw CloudBackupError.networkFailure(urlError.localizedDescription)
                }
                let base = pow(2.0, Double(attempt - 1)) * 0.75
                let jitter = Double.random(in: 0...0.35)
                try await sleep(base + jitter)
            }
        }
    }

    private static func retryDelay(for error: CloudBackupError, attempt: Int) -> TimeInterval? {
        switch error {
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return min(30, max(1, TimeInterval(retryAfter)))
            }
            return min(20, pow(2.0, Double(attempt)))
        case .providerError(let statusCode, _) where [408, 500, 502, 503, 504].contains(statusCode):
            return min(15, pow(2.0, Double(attempt - 1)) * 0.8 + Double.random(in: 0...0.3))
        case .networkFailure:
            return min(15, pow(2.0, Double(attempt - 1)) * 0.8 + Double.random(in: 0...0.3))
        default:
            return nil
        }
    }

    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }
}

nonisolated enum CloudBackupHashing {
    static func sha256(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(fileURL: URL) throws -> (sha256: String, byteSize: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        let chunkSize = 1_024 * 1_024
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digest, total)
    }
}
