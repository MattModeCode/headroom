import AppKit
import Security
import WebKit

/// Gemini: the query behind gemini.google.com/usage, sent with the session from this app's own sign-in window.
/// The query is undocumented and was identified by CodexBar (MIT, github.com/steipete/CodexBar).
enum GeminiWeb {
    static func read() async throws -> Reading {
        guard let cookies = GeminiSession.load() else { throw UsageError.signInNeeded }
        return try await read(cookies: cookies)
    }

    /// Google rotates session cookies, so whatever comes back replaces what was saved.
    static func read(cookies: [HTTPCookie]) async throws -> Reading {
        let configuration = URLSessionConfiguration.ephemeral
        cookies.forEach { configuration.httpCookieStorage?.setCookie($0) }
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

        guard let (data, response) = try? await session.data(for: request) else {
            throw UsageError.message("Couldn't reach Gemini")
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 300..<400, 401, 403: throw UsageError.signInNeeded
        case let code: throw UsageError.message("Gemini returned an error (\(code))")
        }
        let limits = try parse(data)
        if let rotated = configuration.httpCookieStorage?.cookies { GeminiSession.save(rotated) }
        return Reading(limits: limits, asOf: .now)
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

/// The Google session, kept in the login keychain.
enum GeminiSession {
    private static var item: [CFString: Any] { [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "Headroom", kSecAttrAccount: "gemini-session",
    ] }

    static func load() -> [HTTPCookie]? {
        var result: CFTypeRef?
        let query = item.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]]
        else { return nil }
        return list.compactMap { properties in
            HTTPCookie(properties: Dictionary(uniqueKeysWithValues: properties.map { (HTTPCookiePropertyKey($0), $1) }))
        }
    }

    static func save(_ cookies: [HTTPCookie]) {
        let list = cookies.map { cookie in
            var properties: [String: Any] = [
                "Name": cookie.name, "Value": cookie.value, "Domain": cookie.domain, "Path": cookie.path,
            ]
            if cookie.isSecure { properties["Secure"] = "TRUE" }
            if let expires = cookie.expiresDate { properties["Expires"] = expires }
            return properties
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0) else { return }
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            SecItemAdd(item.merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
        }
    }

    static func clear() { SecItemDelete(item as CFDictionary) }
}

/// A one-time Google sign-in. The window's browser data lives in memory and goes away with it.
@MainActor
final class GeminiSignIn: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private static var current: GeminiSignIn?
    private let window: NSWindow
    private let web: WKWebView
    private let onSuccess: () -> Void

    static func show(onSuccess: @escaping () -> Void) {
        let signIn = current ?? GeminiSignIn(onSuccess: onSuccess)
        current = signIn
        NSApp.activate()
        signIn.window.makeKeyAndOrderFront(nil)
    }

    private init(onSuccess: @escaping () -> Void) {
        self.onSuccess = onSuccess
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: configuration)
        window = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        web.navigationDelegate = self
        web.load(URLRequest(url: URL(string: "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/usage")!))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        window.title = webView.url?.host() ?? "Sign in" // Shows whose page is asking for the password.
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host() == "gemini.google.com" else { return }
        Task {
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                .filter { [".google.com", "google.com", "gemini.google.com", ".gemini.google.com"].contains($0.domain) }
            do {
                _ = try await GeminiWeb.read(cookies: cookies)
                window.close()
                onSuccess()
            } catch UsageError.signInNeeded {
                // Still signed out: leave the window open.
            } catch {
                window.title = error.localizedDescription
            }
        }
    }

    func windowWillClose(_ notification: Notification) { Self.current = nil }
}
