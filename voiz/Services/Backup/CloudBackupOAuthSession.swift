import CryptoKit
import Foundation
@preconcurrency import Network
import Security

nonisolated struct CloudBackupPKCE: Equatable, Sendable {
    let verifier: String
    let challenge: String

    static func generate() throws -> CloudBackupPKCE {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
        }
        guard status == errSecSuccess else {
            throw CloudBackupError.oauthFailed(String(localized: "Falha ao gerar chave PKCE."))
        }
        let verifier = base64URLEncode(bytes)
        let hash = Data(SHA256.hash(data: Data(verifier.utf8)))
        let challenge = base64URLEncode(hash)
        return CloudBackupPKCE(verifier: verifier, challenge: challenge)
    }

    static func generateState() throws -> String {
        var bytes = Data(count: 24)
        let status = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
        }
        guard status == errSecSuccess else {
            throw CloudBackupError.oauthFailed(String(localized: "Falha ao gerar estado OAuth."))
        }
        return base64URLEncode(bytes)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

nonisolated struct CloudBackupOAuthTokens: Equatable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
}

nonisolated enum CloudBackupOAuthHelper {
    static let dropboxCallbackPath = "/oauth/dropbox/callback"
    static let googleDriveCallbackPath = "/oauth/google/callback"

    static func dropboxRedirectURI(port: UInt16 = AppEnvironment.current.cloudBackupOAuthPort) -> String {
        "http://127.0.0.1:\(port)\(dropboxCallbackPath)"
    }

    static func googleDriveRedirectURI(port: UInt16 = AppEnvironment.current.cloudBackupOAuthPort) -> String {
        "http://127.0.0.1:\(port)\(googleDriveCallbackPath)"
    }

    static func dropboxAuthorizationURL(
        appKey: String,
        redirectURI: String,
        pkce: CloudBackupPKCE,
        state: String
    ) throws -> URL {
        let cleanKey = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw CloudBackupError.providerNotConfigured(.dropbox) }
        var components = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: cleanKey),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "token_access_type", value: "offline"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        guard let url = components.url else {
            throw CloudBackupError.oauthFailed("Invalid Dropbox OAuth URL")
        }
        return url
    }

    static func googleDriveAuthorizationURL(
        clientID: String,
        redirectURI: String,
        pkce: CloudBackupPKCE,
        state: String
    ) throws -> URL {
        let cleanID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { throw CloudBackupError.providerNotConfigured(.googleDrive) }
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: cleanID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/drive.file"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        guard let url = components.url else {
            throw CloudBackupError.oauthFailed("Invalid Google OAuth URL")
        }
        return url
    }

    static func parseOAuthCallbackHTTPRequest(
        _ raw: String,
        expectedPath: String,
        expectedState: String
    ) throws -> String {
        guard let firstLine = raw.split(separator: "\r\n", maxSplits: 1).first
            ?? raw.split(separator: "\n", maxSplits: 1).first else {
            throw CloudBackupError.oauthFailed("Empty callback request")
        }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "GET" else {
            throw CloudBackupError.oauthFailed("Unsupported callback HTTP method")
        }
        let target = String(parts[1])
        guard let components = URLComponents(string: "http://127.0.0.1" + target),
              components.path == expectedPath else {
            throw CloudBackupError.oauthFailed("Unexpected callback path")
        }
        let items = components.queryItems ?? []
        func item(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }

        if let errorCode = item("error") {
            if errorCode == "access_denied" {
                throw CloudBackupError.oauthCancelled
            }
            let detail = item("error_description") ?? errorCode
            throw CloudBackupError.oauthFailed(detail)
        }

        guard let returnedState = item("state"), returnedState == expectedState else {
            throw CloudBackupError.oauthFailed("Invalid OAuth state")
        }
        guard let code = item("code"), !code.isEmpty else {
            throw CloudBackupError.oauthFailed("Missing authorization code")
        }
        return code
    }

    static func exchangeDropboxCode(
        code: String,
        appKey: String,
        redirectURI: String,
        codeVerifier: String,
        httpClient: any CloudBackupHTTPClient
    ) async throws -> CloudBackupOAuthTokens {
        try await postFormTokenRequest(
            endpoint: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
            parameters: [
                ("grant_type", "authorization_code"),
                ("code", code),
                ("client_id", appKey.trimmingCharacters(in: .whitespacesAndNewlines)),
                ("redirect_uri", redirectURI),
                ("code_verifier", codeVerifier)
            ],
            provider: .dropbox,
            httpClient: httpClient
        )
    }

    static func refreshDropboxToken(
        refreshToken: String,
        appKey: String,
        httpClient: any CloudBackupHTTPClient
    ) async throws -> CloudBackupOAuthTokens {
        try await postFormTokenRequest(
            endpoint: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
            parameters: [
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
                ("client_id", appKey.trimmingCharacters(in: .whitespacesAndNewlines))
            ],
            provider: .dropbox,
            httpClient: httpClient
        )
    }

    static func exchangeGoogleCode(
        code: String,
        clientID: String,
        clientSecret: String?,
        redirectURI: String,
        codeVerifier: String,
        httpClient: any CloudBackupHTTPClient
    ) async throws -> CloudBackupOAuthTokens {
        var params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
            ("redirect_uri", redirectURI),
            ("code_verifier", codeVerifier)
        ]
        if let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty {
            params.append(("client_secret", secret))
        }
        return try await postFormTokenRequest(
            endpoint: URL(string: "https://oauth2.googleapis.com/token")!,
            parameters: params,
            provider: .googleDrive,
            httpClient: httpClient
        )
    }

    static func refreshGoogleToken(
        refreshToken: String,
        clientID: String,
        clientSecret: String?,
        httpClient: any CloudBackupHTTPClient
    ) async throws -> CloudBackupOAuthTokens {
        var params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines))
        ]
        if let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty {
            params.append(("client_secret", secret))
        }
        return try await postFormTokenRequest(
            endpoint: URL(string: "https://oauth2.googleapis.com/token")!,
            parameters: params,
            provider: .googleDrive,
            httpClient: httpClient
        )
    }

    private static func postFormTokenRequest(
        endpoint: URL,
        parameters: [(String, String)],
        provider: CloudBackupProviderKind,
        httpClient: any CloudBackupHTTPClient
    ) async throws -> CloudBackupOAuthTokens {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncodedBody(parameters)

        let response = try await httpClient.send(request)
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 400 || response.statusCode == 401 {
                let text = String(data: response.body, encoding: .utf8) ?? ""
                if text.contains("invalid_grant") {
                    throw CloudBackupError.authenticationFailed(provider)
                }
            }
            let message = String(data: response.body, encoding: .utf8) ?? "HTTP \(response.statusCode)"
            throw CloudBackupError.oauthFailed(message)
        }

        struct TokenPayload: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Int?
        }

        let decoded = try JSONDecoder().decode(TokenPayload.self, from: response.body)
        let expiresAt = decoded.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) }
        return CloudBackupOAuthTokens(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token,
            expiresAt: expiresAt
        )
    }

    private static func formEncodedBody(_ parameters: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = parameters.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

/// Ephemeral loopback HTTP listener bound strictly to 127.0.0.1 for desktop OAuth 2.0 PKCE.
nonisolated final class CloudBackupLoopbackOAuthListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "voiz.backup.oauth.loopback")
    private var listener: NWListener?

    func bindPort(preferredPort: UInt16, allowEphemeralFallback: Bool) async throws -> UInt16 {
        do {
            return try await startListener(port: preferredPort)
        } catch {
            guard allowEphemeralFallback else { throw error }
            return try await startListener(port: 0)
        }
    }

    private func startListener(port: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        )
        let nwListener = try NWListener(using: parameters)

        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false

            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let bound = nwListener.port?.rawValue ?? port
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    self.listener = nwListener
                    continuation.resume(returning: bound)
                case .failed(let err):
                    nwListener.cancel()
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: CloudBackupError.oauthFailed(err.localizedDescription))
                case .cancelled:
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(throwing: CloudBackupError.oauthCancelled)
                default:
                    break
                }
            }
            nwListener.start(queue: queue)
        }
    }

    func waitForCallbackCode(
        expectedPath: String,
        expectedState: String,
        timeoutSeconds: TimeInterval = 180
    ) async throws -> String {
        guard let nwListener = listener else {
            throw CloudBackupError.oauthFailed("OAuth listener not started")
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let lock = NSLock()
                var resumed = false

                func finish(_ result: Result<String, Error>) {
                    lock.lock()
                    guard !resumed else {
                        lock.unlock()
                        return
                    }
                    resumed = true
                    lock.unlock()
                    nwListener.cancel()
                    self.listener = nil
                    continuation.resume(with: result)
                }

                let timeoutWork = DispatchWorkItem {
                    finish(.failure(CloudBackupError.oauthFailed(String(localized: "Tempo esgotado aguardando a autorização no navegador."))))
                }
                queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)

                nwListener.newConnectionHandler = { connection in
                    connection.start(queue: self.queue)
                    self.receiveHTTPRequest(on: connection, accumulated: Data()) { raw in
                        guard let raw else { return }
                        if raw.contains("favicon.ico") {
                            self.sendHTTPResponse(connection: connection, status: "404 Not Found", bodyHTML: "")
                            return
                        }
                        do {
                            let code = try CloudBackupOAuthHelper.parseOAuthCallbackHTTPRequest(
                                raw,
                                expectedPath: expectedPath,
                                expectedState: expectedState
                            )
                            let html = """
                            <!doctype html><html><head><meta charset="utf-8"><title>Voiz</title></head>
                            <body style="font-family:-apple-system,sans-serif;padding:48px;text-align:center;">
                            <h2>\(String(localized: "Autorização concluída"))</h2>
                            <p>\(String(localized: "Você já pode fechar esta aba e voltar para o Voiz."))</p>
                            </body></html>
                            """
                            self.sendHTTPResponse(connection: connection, status: "200 OK", bodyHTML: html)
                            timeoutWork.cancel()
                            finish(.success(code))
                        } catch {
                            let html = """
                            <!doctype html><html><head><meta charset="utf-8"><title>Voiz</title></head>
                            <body style="font-family:-apple-system,sans-serif;padding:48px;text-align:center;">
                            <h2>\(String(localized: "Não foi possível concluir a autorização"))</h2>
                            <p>\(String(localized: "Feche esta aba e tente novamente no Voiz."))</p>
                            </body></html>
                            """
                            self.sendHTTPResponse(connection: connection, status: "400 Bad Request", bodyHTML: html)
                            timeoutWork.cancel()
                            finish(.failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            nwListener.cancel()
        }
    }

    func cancel() {
        listener?.cancel()
        listener = nil
    }

    private func receiveHTTPRequest(
        on connection: NWConnection,
        accumulated: Data,
        completion: @escaping (String?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
            if error != nil {
                connection.cancel()
                completion(nil)
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let text = String(data: buffer, encoding: .utf8),
               text.contains("\r\n\r\n") || text.contains("\n\n") || isComplete {
                completion(text)
            } else if buffer.count >= 16_384 {
                completion(String(data: buffer, encoding: .utf8))
            } else {
                self.receiveHTTPRequest(on: connection, accumulated: buffer, completion: completion)
            }
        }
    }

    private func sendHTTPResponse(connection: NWConnection, status: String, bodyHTML: String) {
        let body = Data(bodyHTML.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
