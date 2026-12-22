import Foundation

/// ChatGPT: Codex writes its rate limits into its session logs after every turn.
enum CodexLogs {
    static func read() throws -> Reading {
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex/sessions")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey])?
            .compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension == "jsonl" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        // Logs can reach 100 MB, so only the end of the most recent few is read.
        // shortcut: misses limits further than 1 MB from the end, read further back if that shows up.
        let newest = files.prefix(5)
            .compactMap { try? parse(tail(of: $0.0, bytes: 1 << 20)) }
            .max { $0.asOf < $1.asOf }
        guard let newest else { throw UsageError.message("No recent Codex use on this Mac") }
        return newest
    }

    private static func tail(of url: URL, bytes: UInt64) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        try file.seek(toOffset: end > bytes ? end - bytes : 0)
        return try file.readToEnd() ?? Data()
    }

    private struct Event: Decodable {
        struct Payload: Decodable { let rate_limits: Limits? }
        struct Limits: Decodable { let limit_id: String?; let primary: Window?; let secondary: Window? }
        struct Window: Decodable { let used_percent: Double; let window_minutes: Int; let resets_at: Double? }
        let timestamp: String
        let payload: Payload
    }

    static func parse(_ data: Data) -> Reading? {
        let marker = Data(#""rate_limits""#.utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: marker) != nil {
            guard let event = try? JSONDecoder().decode(Event.self, from: line),
                  let limits = event.payload.rate_limits, limits.limit_id ?? "codex" == "codex",
                  let asOf = isoDate(event.timestamp) else { continue }
            let windows = [limits.primary, limits.secondary].compactMap { $0 }
            guard !windows.isEmpty else { continue }
            return Reading(limits: windows.map {
                Limit(name: windowName(minutes: $0.window_minutes), percentLeft: 100 - $0.used_percent,
                      resetsAt: $0.resets_at.map(Date.init(timeIntervalSince1970:)))
            }, asOf: asOf)
        }
        return nil
    }
}

/// Claude: asks Claude Code itself, which costs no tokens and keeps the sign-in inside Claude Code.
enum ClaudeCLI {
    static func read() async throws -> Reading {
        let output = try await runCLI("claude", ["-p", "/usage", "--output-format", "json",
                                                 "--safe-mode", "--no-session-persistence"], product: "Claude Code")
        struct Result: Decodable { let result: String }
        guard let text = try? JSONDecoder().decode(Result.self, from: output).result else {
            throw UsageError.message("Open Claude Code and sign in")
        }
        let limits = parse(text, now: .now)
        guard !limits.isEmpty else { throw UsageError.message("Claude Code reported no limits") }
        return Reading(limits: limits, asOf: .now)
    }

    static func parse(_ text: String, now: Date) -> [Limit] {
        text.split(separator: "\n").compactMap { line in
            let name: String
            if line.hasPrefix("Current session:") { name = "5-hour" }
            else if line.hasPrefix("Current week (all models):") { name = "Weekly" }
            else { return nil }
            guard let used = line.firstMatch(of: /([\d.]+)% used/).flatMap({ Double($0.1) }) else { return nil }
            return Limit(name: name, percentLeft: 100 - used, resetsAt: resetDate(line, now: now))
        }
    }

    /// "resets Dec 26 at 9am (America/Toronto)" or "resets 11:20pm (America/Toronto)". No year is given.
    private static func resetDate(_ line: Substring, now: Date) -> Date? {
        guard let m = line.firstMatch(of: /resets (?:([A-Z][a-z]{2}) (\d+) at )?(\d+)(?::(\d+))?(am|pm) \((.+?)\)/),
              let zone = TimeZone(identifier: String(m.6)), let hour = Int(m.3) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        var parts = DateComponents(hour: hour % 12 + (m.5 == "pm" ? 12 : 0), minute: m.4.flatMap { Int($0) } ?? 0)
        var start = now
        if let month = m.1, let day = m.2 {
            guard let index = calendar.shortMonthSymbols.firstIndex(of: String(month)) else { return nil }
            parts.month = index + 1
            parts.day = Int(day)
            start = now.addingTimeInterval(-86400) // A reset that has only just passed is not next year's.
        }
        return calendar.nextDate(after: start, matching: parts, matchingPolicy: .nextTime)
    }
}

/// Antigravity: its CLI has a documented usage report.
enum AntigravityCLI {
    static func read() async throws -> Reading {
        let output = try await runCLI("agy", ["usage", "--json"], product: "Antigravity CLI")
        guard let limits = try? parse(output), !limits.isEmpty else {
            throw UsageError.message("Run agy login in Terminal")
        }
        return Reading(limits: limits, asOf: .now)
    }

    private struct Report: Decodable {
        struct Command: Decodable { let data: Body }
        struct Body: Decodable { let groups: [Group] }
        struct Group: Decodable { let buckets: [Bucket] }
        struct Bucket: Decodable { let window: String; let remaining_fraction: Double; let reset_time: String? }
        let command: Command
    }

    /// Accounts can have several model groups, so each window shows its tightest one.
    static func parse(_ data: Data) throws -> [Limit] {
        let buckets = try JSONDecoder().decode(Report.self, from: data).command.data.groups.flatMap(\.buckets)
        return Dictionary(grouping: buckets, by: \.window)
            .compactMap { window, group in
                group.min { $0.remaining_fraction < $1.remaining_fraction }.map {
                    Limit(name: window == "weekly" ? "Weekly" : window.hasPrefix("5") ? "5-hour" : window.capitalized,
                          percentLeft: $0.remaining_fraction * 100, resetsAt: $0.reset_time.flatMap(isoDate))
                }
            }
            .sorted { $0.name < $1.name } // "5-hour" before "Weekly"
    }
}

func isoDate(_ text: String) -> Date? {
    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
        ?? (try? Date.ISO8601FormatStyle().parse(text))
}

/// Runs a command-line tool at low priority and returns what it printed.
func runCLI(_ tool: String, _ arguments: [String], product: String) async throws -> Data {
    // shortcut: checks the usual install folders, ask the login shell for PATH if someone installs elsewhere.
    let folders = [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    guard let path = folders.map({ $0 + "/" + tool }).first(where: FileManager.default.isExecutableFile) else {
        throw UsageError.message("\(product) isn't installed")
    }
    return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: path)
            process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.environment = ProcessInfo.processInfo.environment
                .merging(["PATH": (folders + ["/usr/bin", "/bin"]).joined(separator: ":")]) { $1 }
            process.qualityOfService = .utility
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardOutput = output
            do { try process.run() } catch {
                return continuation.resume(throwing: UsageError.message("Couldn't start \(product)"))
            }
            let timeout = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            if process.terminationReason == .uncaughtSignal {
                continuation.resume(throwing: UsageError.message("\(product) didn't respond"))
            } else {
                continuation.resume(returning: data)
            }
        }
    }
}
