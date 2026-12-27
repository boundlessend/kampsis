import Foundation
import os

enum GitHubReleasesFailure: LocalizedError {
    case invalidRepository(String)
    case releaseUnavailable(repository: String)
    case rateLimited
    case accessDenied
    case unexpectedStatus(Int)
    case invalidResponse
    case network(URLError.Code)

    var errorDescription: String? {
        switch self {
        case let .invalidRepository(repository):
            String(localized: "The releases repository “\(repository)” is invalid.")
        case let .releaseUnavailable(repository):
            String(localized: "The latest release in \(repository) isn’t publicly available. The repository may be private or have no published release. Try again later.")
        case .rateLimited:
            String(localized: "GitHub’s request limit has been reached. Wait a while, then check again.")
        case .accessDenied:
            String(localized: "GitHub denied access to the release information. Try again later.")
        case let .unexpectedStatus(status):
            String(localized: "GitHub couldn’t provide release information (HTTP \(status)). Try again later.")
        case .invalidResponse:
            String(localized: "GitHub returned unreadable release information. Try again later.")
        case .network(.notConnectedToInternet), .network(.networkConnectionLost):
            String(localized: "The update check lost its internet connection. Check your connection and try again.")
        case .network(.timedOut):
            String(localized: "GitHub didn’t respond in time. Try again later.")
        case .network:
            String(localized: "Couldn’t connect to GitHub. Check your connection and try again.")
        }
    }
}

/// сохраняем требуемую паузу сервера даже при нескольких попытках
func releaseRetryDelay(_ header: String?, attempt: Int, now: Date = Date()) -> TimeInterval? {
    let backoff = Double(attempt * 2)
    guard let header else { return backoff }
    let raw = header.trimmingCharacters(in: .whitespaces)
    let delay: TimeInterval
    if !raw.isEmpty && raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
        guard let seconds = Int(raw) else { return nil }
        delay = Double(seconds)
    } else {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        delay = date.timeIntervalSince(now)
    }
    guard delay <= 10 else { return nil }
    return max(backoff, delay)
}

/// коннектор к GitHub Releases API: узнаёт последний опубликованный выпуск
final class GitHubReleases: Sendable {
    private static let log = Logger(subsystem: "io.github.boundlessend.kampsis", category: "updates")
    private static let attempts = 3

    let repository: String
    private let url: URL
    private let session: URLSession

    /// принимает репозиторий в формате владелец/имя
    init(repository: String, session: URLSession) throws(GitHubReleasesFailure) {
        guard repository.wholeMatch(of: #/[A-Za-z0-9-]+/[A-Za-z0-9_.-]+/#) != nil,
              let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw .invalidRepository(repository)
        }
        self.repository = repository
        self.url = url
        self.session = session
    }

    func releasePage(for tag: String) -> URL? {
        guard SemanticVersion(tag) != nil else { return nil }
        return URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")
    }

    private struct TransientResponse: Error {
        let status: Int
        let retryAfter: String?
    }

    /// сетевые сбои и ответы 5xx повторяются с паузой, остальные ошибки сразу уходят вызывающему
    func latest() async throws -> PublishedRelease {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + .seconds(45)
        return try await withThrowingTaskGroup(of: PublishedRelease.self) { group in
            group.addTask { try await self.fetchWithRetries(until: deadline) }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw GitHubReleasesFailure.network(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func fetchWithRetries(until deadline: ContinuousClock.Instant) async throws -> PublishedRelease {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Kampsis", forHTTPHeaderField: "User-Agent")

        var attempt = 1
        while true {
            try Task.checkCancellation()
            let delay: TimeInterval
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw GitHubReleasesFailure.network(.timedOut) }
                request.timeoutInterval = min(20, max(1, Double(remaining.components.seconds)))
                let release = try await fetch(request)
                try Task.checkCancellation()
                return release
            } catch let failure as TransientResponse {
                guard attempt < Self.attempts,
                      let seconds = releaseRetryDelay(failure.retryAfter, attempt: attempt),
                      ContinuousClock.now + .seconds(seconds) < deadline else {
                    throw GitHubReleasesFailure.unexpectedStatus(failure.status)
                }
                delay = seconds
                Self.log.warning("releases request retry: attempt=\(attempt, privacy: .public) status=\(failure.status, privacy: .public)")
            } catch let failure as URLError {
                if failure.code == .cancelled { throw CancellationError() }
                delay = Double(attempt * 2)
                guard [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed].contains(failure.code),
                      attempt < Self.attempts, ContinuousClock.now + .seconds(delay) < deadline else {
                    throw GitHubReleasesFailure.network(failure.code)
                }
                Self.log.warning("releases request retry: attempt=\(attempt, privacy: .public) error=\(failure.code.rawValue, privacy: .public)")
            }
            try await Task.sleep(for: .seconds(delay))
            attempt += 1
        }
    }

    private func fetch(_ request: URLRequest) async throws -> PublishedRelease {
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GitHubReleasesFailure.invalidResponse }
        if [500, 502, 503, 504].contains(http.statusCode) {
            throw TransientResponse(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        if http.statusCode != 200 { throw releaseResponseFailure(http, repository: repository) }
        do {
            let release = try JSONDecoder().decode(PublishedRelease.self, from: body)
            guard let expected = releasePage(for: release.tagName), release.pageURL.absoluteString == expected.absoluteString else {
                throw GitHubReleasesFailure.invalidResponse
            }
            return release
        } catch is DecodingError {
            throw GitHubReleasesFailure.invalidResponse
        }
    }
}

/// безопасное объяснение ответа API без URL и содержимого серверного ответа
func releaseResponseFailure(_ response: HTTPURLResponse, repository: String) -> GitHubReleasesFailure {
    switch response.statusCode {
    case 404: .releaseUnavailable(repository: repository)
    case 429: .rateLimited
    case 403 where response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0": .rateLimited
    case 401, 403: .accessDenied
    default: .unexpectedStatus(response.statusCode)
    }
}
