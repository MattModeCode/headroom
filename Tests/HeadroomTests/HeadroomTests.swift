import SQLite3
import SwiftUI
import XCTest
@testable import Headroom

final class HeadroomTests: XCTestCase {
    let now = isoDate("2026-12-22T00:35:00Z")!

    func status(_ limits: (String, Double)..., error: UsageError? = nil, age: TimeInterval = 0) -> Status {
        Status(reading: Reading(limits: limits.map { Limit(name: $0.0, percentLeft: $0.1, resetsAt: nil) },
                                asOf: now.addingTimeInterval(-age)), error: error)
    }

    func testHeadlineIsTheLowestLimit() {
        let statuses: [Provider: Status] = [.chatgpt: status(("5-hour", 30), ("Weekly", 12)), .claude: status(("5-hour", 64), ("Weekly", 48))]
        XCTAssertEqual(headline(statuses, pinned: nil, now: now)?.limit.percentLeft, 12)
        XCTAssertEqual(headline(statuses, pinned: .claude, now: now)?.limit.percentLeft, 48)
        XCTAssertNil(headline(statuses, pinned: .gemini, now: now))
        XCTAssertNil(headline([:], pinned: nil, now: now))
    }

    func testHeadlineSkipsUsedUpLimitsUnlessAllAre() {
        let used = status(("Weekly", 0))
        XCTAssertEqual(headline([.chatgpt: used, .claude: status(("Weekly", 48))], pinned: nil, now: now)?.provider, .claude)
        XCTAssertEqual(headline([.chatgpt: used, .claude: used], pinned: nil, now: now)?.limit.percentLeft, 0)
        XCTAssertEqual(headline([.chatgpt: used, .claude: status(("Weekly", 48))], pinned: .chatgpt, now: now)?.limit.percentLeft, 0)
    }

    func testHeadlineIgnoresOldNumbersFromAFailingSource() {
        let failed = UsageError.message("offline")
        XCTAssertNil(headline([.claude: status(("Weekly", 5), error: failed, age: 3600)], pinned: nil, now: now))
        XCTAssertNotNil(headline([.claude: status(("Weekly", 5), error: failed, age: 60)], pinned: nil, now: now))
    }

    func testLimitIsFullOncePastItsReset() {
        let limit = Limit(name: "5-hour", percentLeft: 3, resetsAt: now)
        XCTAssertEqual(limit.left(at: now.addingTimeInterval(-1)), 3)
        XCTAssertEqual(limit.left(at: now), 100)
    }

    func testCodexUsesTheNewestRealEvent() {
        let log = """
        {"timestamp":"2026-12-22T00:10:00.123Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":1.0,"window_minutes":300,"resets_at":1},"secondary":null}}}
        {"timestamp":"2026-12-22T00:30:08.123Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":70.0,"window_minutes":300,"resets_at":1797913114},"secondary":{"used_percent":88.0,"window_minutes":10080,"resets_at":1798322535}}}}
        {"timestamp":"2026-12-22T00:31:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"other","primary":{"used_percent":0.0,"window_minutes":300,"resets_at":1}}}}
        {"timestamp":"2026-12-22T00:32:00.000Z","type":"response_item","payload":{"text":"mentions \\"rate_limits\\" only"}}
        {"timestamp":"2026-12-22T00:33:00.000Z","payload":{"rate_limits":{"limit_id":"cod
        """
        let reading = CodexLogs.parse(Data(log.utf8))
        XCTAssertEqual(reading?.limits, [
            Limit(name: "5-hour", percentLeft: 30, resetsAt: Date(timeIntervalSince1970: 1797913114)),
            Limit(name: "Weekly", percentLeft: 12, resetsAt: Date(timeIntervalSince1970: 1798322535)),
        ])
        XCTAssertNil(CodexLogs.parse(Data()))
    }

    func testClaudeReport() {
        let text = """
        You are currently using your subscription

        Current session: 10% used · 1h 16m of 5h · resets Dec 21 at 11:20pm (America/Toronto)
        Current week (all models): 44% used · day 3 of 7 · resets Dec 26 at 9am (America/Toronto)
          60%  See what fills your context
        """
        XCTAssertEqual(ClaudeCLI.parse(text, now: now), [
            Limit(name: "5-hour", percentLeft: 90, resetsAt: isoDate("2026-12-22T04:20:00Z")),
            Limit(name: "Weekly", percentLeft: 56, resetsAt: isoDate("2026-12-26T14:00:00Z")),
        ])
    }

    func testClaudeResetEdges() {
        func reset(_ text: String) -> Date? { ClaudeCLI.parse("Current session: 0% used\(text)", now: now).first?.resetsAt }
        XCTAssertNil(reset(""))
        XCTAssertEqual(reset(" · resets Jan 2 at 12am (UTC)"), isoDate("2027-01-02T00:00:00Z"), "rolls into next year")
        XCTAssertEqual(reset(" · resets Dec 22 at 12:30am (UTC)"), isoDate("2026-12-22T00:30:00Z"), "just passed")
        XCTAssertEqual(reset(" · resets 12pm (UTC)"), isoDate("2026-12-22T12:00:00Z"))
    }

    func testAntigravityKeepsTheTightestLimitPerWindow() throws {
        let json = #"{"command":{"data":{"groups":[{"buckets":[{"window":"weekly","remaining_fraction":0.7,"reset_time":"2026-12-22T01:19:40Z"}]},{"buckets":[{"window":"weekly","remaining_fraction":0.2},{"window":"5h","remaining_fraction":0.9}]}]}}}"#
        XCTAssertEqual(try AntigravityCLI.parse(Data(json.utf8)).map(\.name), ["5-hour", "Weekly"])
        XCTAssertEqual(try AntigravityCLI.parse(Data(json.utf8)).map(\.percentLeft), [90, 20])
    }

    func testGeminiReply() throws {
        let pools = #"{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_WEEKLY","percentageUsed":0.18,"gxu":{"windowRefreshesAt":"2026-12-27T02:00:00Z"}},{"poolType":"GXU_FIVE_HOURLY","percentageUsed":0}]}}}"#
        let reply = ")]}'\n[{\"data\":{\"viewer\":{\"status\":1}}},{\"data\":{\"viewer\":{\"if_can_see_usage_limits\":\(pools)}}}]"
        let limits = try GeminiWeb.parse(Data(reply.utf8))
        XCTAssertEqual(limits.map(\.name), ["5-hour", "Weekly"])
        XCTAssertEqual(limits.map(\.percentLeft), [100, 82])
        XCTAssertEqual(limits[1].resetsAt, isoDate("2026-12-27T02:00:00Z"))

        for signedOut in ["<html>", #"[{"data":{"viewer":null}}]"#, #"[{"data":{"viewer":{"if_can_see_usage_limits":null}}}]"#] {
            XCTAssertThrowsError(try GeminiWeb.parse(Data(signedOut.utf8))) { XCTAssertEqual($0 as? UsageError, .signInNeeded) }
        }
        XCTAssertThrowsError(try GeminiWeb.parse(Data("[]".utf8))) { XCTAssertNotEqual($0 as? UsageError, .signInNeeded) }
    }

    func testBrowserSessionsAreSplitByContainer() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE moz_cookies (originAttributes TEXT, name TEXT, value TEXT, host TEXT, path TEXT, lastAccessed INTEGER);
            INSERT INTO moz_cookies VALUES
            ('', '__Secure-1PSID', 'old', '.google.com', '/', 1),
            ('^userContextId=1', '__Secure-1PSID', 'new', '.google.com', '/', 9),
            ('^userContextId=1', 'NID', 'n', '.google.com', '/', 2),
            ('^userContextId=1', 'other', 'x', '.example.com', '/', 9),
            ('^userContextId=2', 'NID', 'signed-out', '.google.com', '/', 10);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let sessions = BrowserSessions.sessions(in: file).sorted { $0.lastUsed > $1.lastUsed }
        XCTAssertEqual(sessions.map(\.cookies), ["__Secure-1PSID=new; NID=n", "__Secure-1PSID=old"])
        XCTAssertTrue(BrowserSessions.sessions(in: file.appending(path: "missing")).isEmpty)
    }

    func testDurations() {
        XCTAssertEqual([45 * 60, 13440, 421_200, -5].map { shortDuration($0) }, ["45m", "3h 44m", "4d 21h", "0m"])
    }

    /// Reads the real sources on this Mac: HEADROOM_LIVE=1 swift test --filter testLive
    func testLiveSources() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HEADROOM_LIVE"] != nil)
        for provider in Provider.allCases {
            let reading = try await provider.fetch()
            print(provider.name, reading.limits.map { "\($0.name) \($0.left(at: .now))% resets \($0.resetsAt?.description ?? "?")" }, "as of", reading.asOf)
            XCTAssertFalse(reading.limits.isEmpty)
        }
    }

    /// Draws the README picture from sample numbers: HEADROOM_SNAPSHOT=docs/panel.png swift test --filter testSnapshot
    @MainActor func testSnapshot() throws {
        guard let path = ProcessInfo.processInfo.environment["HEADROOM_SNAPSHOT"] else { throw XCTSkip() }
        func sample(_ limits: (String, Double, Double)...) -> Status {
            Status(reading: Reading(limits: limits.map { Limit(name: $0.0, percentLeft: $0.1, resetsAt: .now + $0.2 * 3600) }, asOf: .now))
        }
        let store = Store(statuses: [
            .chatgpt: sample(("5-hour", 30, 3.7), ("Weekly", 12, 117)), .claude: sample(("5-hour", 64, 2.1), ("Weekly", 48, 78)),
            .antigravity: sample(("Weekly", 3, 20)), .gemini: Status(error: .signInNeeded),
        ])
        let view = NSHostingView(rootView: PanelView(store: store).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(filePath: path))
    }
}
