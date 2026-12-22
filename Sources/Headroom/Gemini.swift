import Foundation
import SQLite3

/// Gemini: the query behind gemini.google.com/usage, sent with the Google session of the browser you already use.
/// The query is undocumented and was identified by CodexBar (MIT, github.com/steipete/CodexBar).
enum GeminiWeb {
    /// Tries each signed-in session, most recently used first, until one reports limits.
    static func read() async throws -> Reading {
        var failure = UsageError.signInNeeded
        for cookies in BrowserSessions.google() {
            do { return try await read(cookies: cookies) }
            catch UsageError.signInNeeded { continue }
            catch let error as UsageError { failure = error }
        }
        throw failure
    }

    private static func read(cookies: String) async throws -> Reading {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil // The browser owns the session: send it, never store or change it.
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var url = URLComponents(string: "https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery")!
        // "+" and "/" are legal in a query, but servers read "+" as a space.
        let signature = "2%2F5lDNmBrHIZkSoin7wYb4bP%2FSTTnKMgWgTsrorauoKeg%3D"
        let variables = #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]},"includeUsageLimits":true}"#
        url.percentEncodedQuery = "query_signature=\(signature)&variables="
            + variables.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        var request = URLRequest(url: url.url!, timeoutInterval: 20)
        request.setValue("https://gemini.google.com/usage", forHTTPHeaderField: "Referer")
        request.setValue(cookies, forHTTPHeaderField: "Cookie")

        guard let (data, response) = try? await session.data(for: request) else {
            throw UsageError.message("Couldn't reach Gemini")
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 300..<400, 401, 403: throw UsageError.signInNeeded
        case let code: throw UsageError.message("Gemini returned an error (\(code))")
        }
        return Reading(limits: try parse(data), asOf: .now)
    }

    static func parse(_ data: Data) throws -> [Limit] {
        let changed = UsageError.message("Gemini's usage page changed")
        var text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<") { throw UsageError.signInNeeded }
        if text.hasPrefix(")]}'") { text.removeFirst(4) }
        guard let chunks = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { throw changed }

        let viewers = chunks.compactMap { ($0["data"] as? [String: Any])?["viewer"] }
        let pools = viewers.lazy.compactMap { viewer -> [[String: Any]]? in
            let viewer = viewer as? [String: Any]
            let scope = viewer?["if_can_see_usage_limits"] as? [String: Any] ?? viewer
            let info = (scope?["rpcs"] as? [String: Any])?["getUsageInfo"] as? [String: Any]
            return info?["pools"] as? [[String: Any]]
        }.first
        guard let pools else {
            // Signed-out sessions get a valid reply with nothing in it.
            throw viewers.isEmpty ? changed : UsageError.signInNeeded
        }
        let limits = [("GXU_FIVE_HOURLY", "5-hour"), ("GXU_WEEKLY", "Weekly")].compactMap { type, name -> Limit? in
            guard let pool = pools.first(where: { $0["poolType"] as? String == type }),
                  let used = pool["percentageUsed"] as? Double else { return nil }
            let reset = (pool["gxu"] as? [String: Any])?["windowRefreshesAt"] as? String
            return Limit(name: name, percentLeft: 100 - used * 100, resetsAt: reset.flatMap(isoDate))
        }
        guard !limits.isEmpty else { throw UsageError.message("This Google account reports no limits") }
        return limits
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

/// Google sessions from Zen and Firefox, which keep cookies in a plain SQLite file.
enum BrowserSessions {
    static func google() -> [String] {
        let support = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        return ["zen", "Firefox"]
            .flatMap { browser in
                let profiles = support.appending(path: "\(browser)/Profiles")
                return (try? FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil)) ?? []
            }
            .flatMap { sessions(in: $0.appending(path: "cookies.sqlite")) }
            .sorted { $0.lastUsed > $1.lastUsed }
            .map(\.cookies)
    }

    /// One session per container tab, as each can be signed in to a different account.
    static func sessions(in database: URL) -> [(cookies: String, lastUsed: Int64)] {
        // The browser locks this file while it runs, so read a private copy (a free clone on APFS) and delete it.
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "headroom-\(UUID().uuidString)")
        defer { try? files.removeItem(at: folder) }
        let copy = folder.appending(path: "cookies.sqlite")
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try files.copyItem(at: database, to: copy)
        } catch { return [] }
        // Recent changes sit in the write-ahead log. It is absent after a clean quit.
        try? files.copyItem(atPath: database.path + "-wal", toPath: copy.path + "-wal")

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return [] }
        let query = """
            SELECT originAttributes, name, value, lastAccessed FROM moz_cookies
            WHERE host IN ('.google.com', 'gemini.google.com', '.gemini.google.com')
            AND path = '/' AND originAttributes NOT LIKE '%partitionKey%'
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [] }

        var containers: [String: [(name: String, value: String, used: Int64)]] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let text = (0..<3).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? "" }
            containers[text[0], default: []].append((text[1], text[2], sqlite3_column_int64(statement, 3)))
        }
        return containers.values.compactMap { cookies in
            guard let login = cookies.first(where: { $0.name == "__Secure-1PSID" }) else { return nil }
            return (cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), login.used)
        }
    }
}
