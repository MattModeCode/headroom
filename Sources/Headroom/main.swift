import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = Store()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.imagePosition = .imageLeading
        popover.behavior = .transient
        popover.delegate = self
        installEditMenu()
        updateItem()
        Task {
            while true {
                store.refresh()
                updateItem() // A reset can change the number without a new reading.
                // The tolerance lets macOS group this with other wake-ups. Nothing runs during sleep.
                try? await Task.sleep(for: .seconds(300), tolerance: .seconds(30))
            }
        }
    }

    private func updateItem() {
        let best = withObservationTracking {
            headline(store.statuses, pinned: store.pinned, now: .now)
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateItem() }
        }
        let provider = best?.provider ?? store.pinned
        let percent = best.map { "\($0.limit.left(at: .now))%" }
        item.button?.image = provider?.icon ?? NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: nil)
        item.button?.title = percent.map { " " + $0 } ?? (provider == nil ? "" : " –")
        let label = best.map { "\($0.provider.name) \($0.limit.name): \(percent!) left" } ?? "Headroom: no usage data yet"
        item.button?.toolTip = label
        item.button?.setAccessibilityLabel(label)
    }

    @objc private func togglePanel() {
        guard !popover.isShown, let button = item.button else { return popover.performClose(nil) }
        store.refresh(olderThan: 60)
        let panel = PanelView(store: store) { [weak self] in
            self?.popover.performClose(nil)
            GeminiSignIn.show { self?.store.refresh(olderThan: 0) }
        }
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// The panel only exists while it is open.
    func popoverDidClose(_ notification: Notification) { popover.contentViewController = nil }

    /// Without an Edit menu, Command-V does nothing in the sign-in window.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(NSMenuItem())
        let holder = NSMenuItem()
        holder.submenu = edit
        main.addItem(holder)
        NSApp.mainMenu = main
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
