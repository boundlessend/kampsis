import Foundation
import Synchronization
import Testing
@testable import Kampsis

struct ReleaseTests {
    @Test func releaseFailuresAreReadableAndDoNotExposeResponseDetails() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/owner/name/releases/latest"))
        let cases: [(Int, [String: String])] = [(404, [:]), (403, ["X-RateLimit-Remaining": "0"]),
                                               (429, [:]), (403, [:]), (502, [:])]
        for (status, headers) in cases {
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            let failure = releaseResponseFailure(response, repository: "owner/name")
            let message = failure.localizedDescription
            #expect(!message.contains("https://"))
            #expect(!message.contains("has no published releases yet"))
            #expect(!message.contains("{"))
            switch failure {
            case .releaseUnavailable: #expect(status == 404)
            case .rateLimited: #expect(status == 429 || headers["X-RateLimit-Remaining"] == "0")
            case .accessDenied: #expect(status == 403)
            case .unexpectedStatus: #expect(status == 502)
            default: Issue.record("неожиданная классификация HTTP-ошибки")
            }
        }
    }
    private func release(_ tag: String) -> PublishedRelease {
        PublishedRelease(tagName: tag, pageURL: URL(string: "https://github.com/boundlessend/kampsis/releases/tag/\(tag)")!,
                         notes: nil)
    }

    @Test func versionsCompareNumericallyWithOptionalPrefix() throws {
        let parse = { (text: String) throws -> SemanticVersion in try #require(SemanticVersion(text)) }
        #expect(try parse("v0.10.0") > parse("0.9.9"))
        #expect(try parse("1.0") == parse("1.0.0"))
        #expect(try parse("v2.1.3").description == "2.1.3")
        for broken in ["", "v", "1..2", "1.2.x", "-1.0", "-0", "v+1.02.-0", "v1.02.0", "v1.+2.0", "1.2.3-beta", "1.2.3.4.5"] {
            #expect(SemanticVersion(broken) == nil, "«\(broken)»")
        }
    }

    @Test func verdictComparesInstalledWithPublished() throws {
        #expect(try updateVerdict(installed: "0.1.0", latest: release("v0.1.0")) == .upToDate(SemanticVersion("0.1.0")!))
        #expect(try updateVerdict(installed: "0.1.0", latest: release("v0.2.0"))
            == .available(SemanticVersion("0.2.0")!, release("v0.2.0")))
        #expect(try updateVerdict(installed: "0.3.0", latest: release("v0.2.0"))
            == .aheadOfPublished(installed: SemanticVersion("0.3.0")!, published: SemanticVersion("0.2.0")!))
        #expect(throws: ReleaseCheckFailure.unreadableVersion("nightly")) {
            try updateVerdict(installed: "0.1.0", latest: release("nightly"))
        }
    }

    @Test func githubResponseDecodes() throws {
        let body = Data("""
        {"url": "https://api.github.com/repos/boundlessend/kampsis/releases/1", "tag_name": "v0.2.0",
         "html_url": "https://github.com/boundlessend/kampsis/releases/tag/v0.2.0", "body": "Исправления", "draft": false}
        """.utf8)
        let decoded = try JSONDecoder().decode(PublishedRelease.self, from: body)
        #expect(decoded.tagName == "v0.2.0")
        #expect(decoded.notes == "Исправления")
        #expect(decoded.pageURL.host() == "github.com")
    }

    @Test func bundleCarriesPrivacyManifest() throws {
        let license = try #require(Bundle.main.url(forResource: "LICENSE", withExtension: nil), "лицензия не попала в пакет")
        #expect(try String(contentsOf: license, encoding: .utf8).contains("BSD 3-Clause License"))
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
                               "манифест приватности не попал в сборку")
        let manifest = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil)
        let fields = try #require(manifest as? [String: Any])
        #expect(fields["NSPrivacyTracking"] as? Bool == false)
        #expect((fields["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true)
        #expect((fields["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
        #expect((fields["NSPrivacyAccessedAPITypes"] as? [Any])?.isEmpty == false, "причины доступа к API не указаны")
    }

    @Test @MainActor func cancelledReleaseCheckStopsBeforeRequestingTheNetwork() async throws {
        let releases = try GitHubReleases(repository: AppIdentity.releasesRepository, session: .shared)
        let task = Task { try await releases.latest() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func delayHonorsServerAndRejectsLongWaits() {
        #expect(releaseRetryDelay("6", attempt: 1) == 6)
        #expect(releaseRetryDelay("Thu, 01 Jan 1970 00:00:07 GMT", attempt: 1, now: Date(timeIntervalSince1970: 0)) == 7)
        #expect(releaseRetryDelay("120", attempt: 1) == nil)
        #expect(releaseRetryDelay("bad", attempt: 1) == nil)
    }

    private final class Stub: URLProtocol, @unchecked Sendable {
        static let count = Mutex(0)
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Self.count.withLock { $0 += 1 }
            let url = request.url!
            let status = url.path.contains("/later/") ? 503 : 200
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "120"])!
            let page = url.path.contains("/good/") ? "https://github.com/owner/good/releases/tag/v2.0" : "file:///synthetic"
            let data = Data(#"{"tag_name":"v2.0","html_url":"\#(page)"}"#.utf8)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @Test @MainActor func validatesReleaseBeforeSavingAndRestoresUntilInstalled() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let suite = "KampsisTests.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let before = Stub.count.withLock { $0 }
        let later = try GitHubReleases(repository: "owner/later", session: session)
        await #expect(throws: GitHubReleasesFailure.self) { try await later.latest() }
        #expect(Stub.count.withLock { $0 } == before + 1)
        let bad = try GitHubReleases(repository: "owner/bad", session: session)
        await #expect(throws: GitHubReleasesFailure.self) { try await bad.latest() }
        let good = try GitHubReleases(repository: "owner/good", session: session)
        func checker(_ version: String) -> UpdateChecker {
            UpdateChecker(releases: .success(good), installedVersion: version, store: prefs)
        }
        _ = try await checker("1.0").fetchVerdict()
        #expect(checker("1.0").availableRelease?.pageURL.absoluteString == "https://github.com/owner/good/releases/tag/v2.0")
        #expect(checker("2.0").availableRelease == nil)
        #expect(checker("1.0").availableRelease == nil)
    }

    @Test func repositoryMustLookLikeOwnerAndName() {
        #expect(throws: GitHubReleasesFailure.self) { try GitHubReleases(repository: "not a repo", session: .shared) }
        #expect(throws: GitHubReleasesFailure.self) { try GitHubReleases(repository: "owner/name/extra", session: .shared) }
        #expect(throws: Never.self) { try GitHubReleases(repository: AppIdentity.releasesRepository, session: .shared) }
    }
}
