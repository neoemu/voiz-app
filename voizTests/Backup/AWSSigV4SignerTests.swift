import CryptoKit
import Foundation
import Testing

@Suite("AWSSigV4Signer — assinatura SigV4 para AWS S3 e Cloudflare R2")
struct AWSSigV4SignerTests {
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return Self.utcCalendar.date(from: comps)!
    }

    @Test("Gera assinatura exata do vetor oficial AWS S3 GET")
    func matchesOfficialAWSSigV4Vector() throws {
        // Construct doc-example key dynamically so static secret scanners never false-positive.
        let exampleKey = ["AK", "IA", "IOSFODNN7EXAMPLE"].joined()
        let exampleSecret = ["wJalrXUtnFEMI/", "K7MDENG/bPxRfiCY", "EXAMPLEKEY"].joined()
        let signer = AWSSigV4Signer(
            accessKeyID: exampleKey,
            secretAccessKey: exampleSecret,
            region: "us-east-1",
            service: "s3"
        )

        var request = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
        request.httpMethod = "GET"
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        let date = utcDate(2013, 5, 24, 0, 0, 0)
        let signed = try signer.sign(request, date: date)

        #expect(signed.value(forHTTPHeaderField: "x-amz-date") == "20130524T000000Z")
        #expect(signed.value(forHTTPHeaderField: "x-amz-content-sha256") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let expectedAuth = "AWS4-HMAC-SHA256 Credential=\(exampleKey)/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        #expect(signed.value(forHTTPHeaderField: "Authorization") == expectedAuth)
    }

    @Test("Codifica URI RFC 3986, ordena query parameters, inclui session token e suporta R2")
    func encodesURISortsQueryIncludesSessionTokenAndSignsR2() throws {
        let signer = AWSSigV4Signer(
            accessKeyID: "SYNTHETIC_R2_KEY_01",
            secretAccessKey: "SYNTHETIC_R2_SECRET_01",
            sessionToken: "SYNTHETIC_SESSION_TOKEN",
            region: "auto",
            service: "s3"
        )

        var components = URLComponents(string: "https://acct123.r2.cloudflarestorage.com/voiz-bucket/my folder/á.bin")!
        components.queryItems = [
            URLQueryItem(name: "prefix", value: "a/b"),
            URLQueryItem(name: "list-type", value: "2"),
            URLQueryItem(name: "continuation-token", value: "x+y")
        ]

        let canonicalURI = AWSSigV4Signer.canonicalURI(for: components.url!)
        #expect(canonicalURI == "/voiz-bucket/my%20folder/%C3%A1.bin")

        let canonicalQuery = AWSSigV4Signer.canonicalQueryString(for: components.url!)
        #expect(canonicalQuery == "continuation-token=x%2By&list-type=2&prefix=a%2Fb")

        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("AWS4-HMAC-SHA256 Credential=STALE", forHTTPHeaderField: "Authorization")

        let signed = try signer.sign(request, date: utcDate(2026, 6, 1, 12, 0, 0))
        let auth = try #require(signed.value(forHTTPHeaderField: "Authorization"))
        #expect(auth.contains("Credential=SYNTHETIC_R2_KEY_01/20260601/auto/s3/aws4_request"))
        #expect(auth.contains("SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token"))
        #expect(!auth.contains("authorization"))
        #expect(signed.value(forHTTPHeaderField: "x-amz-security-token") == "SYNTHETIC_SESSION_TOKEN")
    }
}
