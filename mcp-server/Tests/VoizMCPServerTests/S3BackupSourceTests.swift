import Foundation
import Testing
@testable import VoizMCPServerKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite struct S3RequestSignerTests {
    /// Exemplo "GET Object" da documentação da AWS (Signature Version 4, cabeçalho Authorization).
    /// As credenciais são as de exemplo públicas da AWS, divididas para não parecerem segredo.
    @Test func matchesTheAWSDocumentationVector() throws {
        let accessKeyID = "AKIAIOSFODNN7" + "EXAMPLE"
        let signer = S3RequestSigner(
            accessKeyID: accessKeyID,
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCY" + "EXAMPLEKEY",
            region: "us-east-1"
        )
        var request = URLRequest(url: try #require(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")))
        request.httpMethod = "GET"
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")
        let date = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z
        let signed = signer.sign(request, date: date)

        let authorization = try #require(signed.value(forHTTPHeaderField: "Authorization"))
        #expect(authorization.contains("Credential=\(accessKeyID)/20130524/us-east-1/s3/aws4_request"))
        #expect(authorization.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date"))
        #expect(authorization.hasSuffix("Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"))
        #expect(signed.value(forHTTPHeaderField: "x-amz-date") == "20130524T000000Z")
    }

    @Test func encodesLikeSigV4() {
        #expect(S3RequestSigner.uriEncode("a b/ç~._-", encodeSlash: false) == "a%20b/%C3%A7~._-")
        #expect(S3RequestSigner.uriEncode("a/b", encodeSlash: true) == "a%2Fb")
    }
}

@Suite(.serialized) struct S3BackupSourceTests {
    private func makeSource(prefix: String = "voiz-backups") -> S3BackupSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return S3BackupSource(
            location: .init(
                endpoint: URL(string: "https://account.r2.example.com")!,
                bucket: "bucket",
                prefix: prefix,
                region: "auto",
                accessKeyID: "test-access-key",
                secretAccessKey: "test-secret-key"
            ),
            session: URLSession(configuration: configuration)
        )
    }

    @Test func buildsPathStyleURLs() throws {
        #expect(try makeSource().url(forKey: "snapshots/index.json").absoluteString
            == "https://account.r2.example.com/bucket/voiz-backups/snapshots/index.json")
        #expect(try makeSource(prefix: "").url(forKey: "blobs/ab/x.bin").absoluteString
            == "https://account.r2.example.com/bucket/blobs/ab/x.bin")
        #expect(throws: (any Error).self) { try makeSource().url(forKey: "../x") }
    }

    @Test func mapsStatusCodesAndSignsRequests() async throws {
        StubURLProtocol.handler = { request in
            let status: Int
            switch request.url?.lastPathComponent {
            case "ok.json": status = 200
            case "missing.json": status = 404
            case "denied.json": status = 403
            default: status = 500
            }
            return (status, Data("{}".utf8))
        }
        defer { StubURLProtocol.handler = nil }

        let source = makeSource()
        #expect(try await source.fetch("ok.json") == Data("{}".utf8))
        #expect(try await source.fetch("missing.json") == nil)
        await #expect(throws: BackupSourceError.accessDenied(403)) { try await source.fetch("denied.json") }
        await #expect(throws: BackupSourceError.httpStatus(500)) { try await source.fetch("boom.json") }

        let seen = try #require(StubURLProtocol.lastRequest)
        #expect(seen.httpMethod == "GET")
        #expect(seen.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=test-access-key/") == true)
        #expect(seen.value(forHTTPHeaderField: "Authorization")?.contains("/auto/s3/aws4_request") == true)
    }
}

final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
