import Foundation
import Observation

@MainActor @Observable
final class Store {
    var statuses: [Provider: Status]
    private(set) var lastRefresh: Date?
    private(set) var refreshing: Set<Provider> = []
    var pinned: Provider? = UserDefaults.standard.string(forKey: "pinned").flatMap(Provider.init) {
        didSet { UserDefaults.standard.set(pinned?.rawValue, forKey: "pinned") }
    }

    init(statuses: [Provider: Status] = [:]) { self.statuses = statuses }

    /// Refreshes every provider last tried longer ago than `age`, or than its own interval if none is given.
    func refresh(olderThan age: TimeInterval? = nil) {
        for provider in Provider.allCases where !refreshing.contains(provider) {
            let elapsed = Date.now.timeIntervalSince(statuses[provider]?.lastAttempt ?? .distantPast)
            // The slack keeps a slightly early timer from skipping a whole round.
            guard elapsed >= age ?? provider.refreshInterval - 60 else { continue }
            refreshing.insert(provider)
            Task {
                let result = await Task.detached(priority: .utility) { () -> Result<Reading, UsageError> in
                    do { return .success(try await provider.fetch()) }
                    catch { return .failure(error as? UsageError ?? .message("Couldn't read usage")) }
                }.value
                var status = statuses[provider] ?? Status()
                status.lastAttempt = .now
                switch result {
                case .success(let reading): status.reading = reading; status.error = nil
                case .failure(.signInNeeded): status.reading = nil; status.error = .signInNeeded
                case .failure(let error): status.error = error
                }
                statuses[provider] = status
                refreshing.remove(provider)
                lastRefresh = .now
            }
        }
    }

    func signOutOfGemini() {
        GeminiSession.clear()
        statuses[.gemini] = Status(error: .signInNeeded)
    }
}
