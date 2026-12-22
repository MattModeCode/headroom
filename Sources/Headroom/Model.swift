import Foundation

struct Limit: Equatable, Sendable {
    let name: String
    let percentLeft: Double
    let resetsAt: Date?

    /// A limit whose reset time has passed is full again, even if the source has not said so yet.
    func left(at now: Date) -> Int {
        if let resetsAt, resetsAt <= now { return 100 }
        return Int(min(100, max(0, percentLeft)).rounded())
    }
}

struct Reading: Equatable, Sendable {
    let limits: [Limit]
    let asOf: Date
}

enum Provider: String, CaseIterable, Sendable {
    case chatgpt, claude, antigravity, gemini

    var name: String {
        switch self {
        case .chatgpt: "ChatGPT"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .gemini: "Gemini"
        }
    }

    /// Antigravity's CLI is the costliest source, so it is polled less often in the background.
    var refreshInterval: TimeInterval { self == .antigravity ? 30 * 60 : 5 * 60 }

    func fetch() async throws -> Reading {
        switch self {
        case .chatgpt: try CodexLogs.read()
        case .claude: try await ClaudeCLI.read()
        case .antigravity: try await AntigravityCLI.read()
        case .gemini: try await GeminiWeb.read()
        }
    }
}

enum UsageError: LocalizedError, Equatable {
    case signInNeeded
    case message(String)

    var errorDescription: String? {
        switch self {
        case .signInNeeded: "Use Zen or Firefox"
        case .message(let text): text
        }
    }
}

struct Status {
    var reading: Reading?
    var error: UsageError?
    var lastAttempt = Date.distantPast

    /// Old numbers from a source that is now failing must not drive the menu bar.
    func isStale(at now: Date) -> Bool {
        guard let reading, error != nil else { return false }
        return now.timeIntervalSince(reading.asOf) > 30 * 60
    }
}

struct Headline: Equatable {
    let provider: Provider
    let limit: Limit
}

/// The limit shown in the menu bar: the pinned provider's lowest, otherwise the lowest overall.
/// Used-up limits are skipped unless nothing else is left.
func headline(_ statuses: [Provider: Status], pinned: Provider?, now: Date) -> Headline? {
    let all = Provider.allCases
        .filter { pinned == nil || $0 == pinned }
        .flatMap { provider -> [Headline] in
            guard let status = statuses[provider], !status.isStale(at: now) else { return [] }
            return (status.reading?.limits ?? []).map { Headline(provider: provider, limit: $0) }
        }
    let usable = all.filter { $0.limit.left(at: now) > 0 }
    return (pinned != nil || usable.isEmpty ? all : usable)
        .min { $0.limit.left(at: now) < $1.limit.left(at: now) }
}

func windowName(minutes: Int) -> String {
    switch minutes {
    case 10080: "Weekly"
    case let m where m % 1440 == 0: "\(m / 1440)-day"
    case let m where m >= 60: "\(m / 60)-hour"
    default: "\(minutes)-min"
    }
}

func shortDuration(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int((seconds / 60).rounded(.up)))
    if minutes >= 1440 { return "\(minutes / 1440)d \(minutes % 1440 / 60)h" }
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(minutes)m"
}
