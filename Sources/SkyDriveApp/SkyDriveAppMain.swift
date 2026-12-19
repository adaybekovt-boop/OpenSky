import AppKit
import SkyDriveCore
import SwiftUI

final class SpotlightPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var panel: SpotlightPanel?
    private var hotKey: GlobalHotKey?
    private let viewModel = SkyDriveViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        setupPanel()
        setupHotKey()

        viewModel.onStateChanged = { [weak self] state in
            self?.updateStatusIcon(for: state)
        }

        Task {
            await viewModel.bootstrap()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "SkyDrive")
            button.target = self
            button.action = #selector(togglePanel)
            button.toolTip = "SkyDrive (⌥Space)"
        }
        statusItem = item
    }

    private func updateStatusIcon(for state: AgentUIState) {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        switch state {
        case .ready: symbolName = "bolt.fill"
        case .listening: symbolName = "mic.fill"
        case .running: symbolName = "bolt.badge.clock.fill"
        case .error: symbolName = "exclamationmark.triangle.fill"
        }
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SkyDrive")
    }

    private func setupPanel() {
        let contentView = CommandPanelView(
            viewModel: viewModel,
            onDismiss: { [weak self] in self?.hidePanel() },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingController(rootView: contentView)
        let p = SpotlightPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentViewController = hosting
        p.center()
        panel = p
    }

    private func setupHotKey() {
        hotKey = GlobalHotKey { [weak self] in
            Task { @MainActor in
                self?.togglePanel()
            }
        }
    }

    @objc private func togglePanel() {
        guard let panel else { return }
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let panel else { return }
        viewModel.capturePreviousFrontApp()
        viewModel.refreshPermissions()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Hotkey flips warm recording on immediately (0 ms audio engine startup wait)
        if viewModel.isVoiceReady && !viewModel.isListening {
            viewModel.toggleVoiceListening()
        }
    }

    private func hidePanel() {
        viewModel.stopListeningIfActive()
        panel?.orderOut(nil)
    }
}

@main
struct SkyDriveAppEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
