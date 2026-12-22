import AppKit
import ServiceManagement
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
        startAtLogin()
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
        let host = NSHostingController(rootView: PanelView(store: store))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// The panel only exists while it is open.
    func popoverDidClose(_ notification: Notification) { popover.contentViewController = nil }

    /// Added once, on the first launch from an Applications folder, so turning it off in System Settings sticks.
    private func startAtLogin() {
        guard Bundle.main.bundlePath.contains("/Applications/"), !UserDefaults.standard.bool(forKey: "addedToLogin"),
              (try? SMAppService.mainApp.register()) != nil else { return }
        UserDefaults.standard.set(true, forKey: "addedToLogin")
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
