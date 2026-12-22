import SwiftUI

struct PanelView: View {
    let store: Store
    var signIn: () -> Void = {}

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = Date.now
            VStack(spacing: 0) {
                ForEach(Provider.allCases, id: \.self) { provider in
                    ProviderView(store: store, provider: provider, now: now, signIn: signIn)
                    Divider()
                }
                footer(now)
            }
        }
        .frame(width: 320)
    }

    private func footer(_ now: Date) -> some View {
        HStack(spacing: 14) {
            Text(store.refreshing.isEmpty
                 ? store.lastRefresh.map { now.timeIntervalSince($0) < 60 ? "Updated just now" : "Updated \(shortDuration(now.timeIntervalSince($0))) ago" } ?? ""
                 : "Updating…")
            Spacer()
            Button("Refresh", systemImage: "arrow.clockwise") { store.refresh(olderThan: 0) }.help("Refresh")
            Button("Quit", systemImage: "power") { NSApp.terminate(nil) }.help("Quit Headroom")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct ProviderView: View {
    let store: Store
    let provider: Provider
    let now: Date
    let signIn: () -> Void

    private var status: Status { store.statuses[provider] ?? Status() }
    private var isPinned: Bool { store.pinned == provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button { store.pinned = isPinned ? nil : provider } label: {
                    HStack(spacing: 6) {
                        Image(nsImage: provider.icon)
                        Text(provider.name).fontWeight(.medium)
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                            .font(.caption2)
                            .foregroundStyle(isPinned ? .primary : .tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isPinned ? "Stop showing \(provider.name) in the menu bar" : "Always show \(provider.name) in the menu bar")
                .accessibilityLabel(provider.name)
                .accessibilityHint("Pins this provider to the menu bar")
                .accessibilityAddTraits(isPinned ? .isSelected : [])
                Spacer()
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                if provider == .gemini, status.error == .signInNeeded {
                    Button("Sign in", action: signIn).controlSize(.small)
                }
            }
            ForEach(status.reading?.limits ?? [], id: \.name) { LimitRow(limit: $0, now: now) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            if provider == .gemini, status.error != .signInNeeded {
                Button("Sign out of Gemini") { store.signOutOfGemini() }
            }
        }
    }

    private var note: String? {
        guard let reading = status.reading else {
            return status.error == .signInNeeded ? nil : status.error?.localizedDescription ?? "Loading…"
        }
        let age = now.timeIntervalSince(reading.asOf)
        let asOf = "as of \(shortDuration(age)) ago"
        if let error = status.error { return "\(error.localizedDescription), \(asOf)" }
        return age > 30 * 60 ? asOf : nil
    }
}

private struct LimitRow: View {
    let limit: Limit
    let now: Date

    var body: some View {
        let left = limit.left(at: now)
        let colour: Color = left < 5 ? .red : left < 20 ? .orange : .secondary
        let reset = limit.resetsAt.flatMap { $0 > now ? shortDuration($0.timeIntervalSince(now)) : nil }
        HStack(spacing: 8) {
            Text(limit.name).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
            Capsule().fill(.quaternary).frame(height: 5).overlay(alignment: .leading) {
                GeometryReader { Capsule().fill(colour).frame(width: $0.size.width * Double(left) / 100) }
            }
            Text("\(left)%").fontWeight(left < 20 ? .semibold : .regular)
                .foregroundStyle(left < 20 ? colour : .primary).frame(width: 38, alignment: .trailing)
            Text(reset ?? "").foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
        }
        .font(.caption)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(limit.name): \(left)% left" + (reset.map { ", resets in \($0)" } ?? ""))
    }
}

extension Provider {
    /// The provider's own icon if its Mac app is installed, so no logos ship with this app.
    @MainActor var icon: NSImage {
        if let cached = Self.icons[self] { return cached }
        let ids = switch self {
        case .chatgpt: ["com.openai.codex", "com.openai.chat"]
        case .claude: ["com.anthropic.claudefordesktop"]
        case .antigravity: ["com.google.antigravity-ide", "com.google.antigravity"]
        case .gemini: ["com.google.GeminiMacOS"]
        }
        let size = NSSize(width: 16, height: 16)
        let app = ids.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        let image: NSImage
        if let app {
            // Drawn once at its final size: the original keeps every resolution in memory.
            let original = NSWorkspace.shared.icon(forFile: app.path)
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            original.draw(in: NSRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()
            image = NSImage(size: size)
            image.addRepresentation(bitmap)
        } else {
            image = NSImage(systemSymbolName: "\(name.first!.lowercased()).circle", accessibilityDescription: name)!
        }
        Self.icons[self] = image
        return image
    }

    @MainActor private static var icons: [Provider: NSImage] = [:]
}
