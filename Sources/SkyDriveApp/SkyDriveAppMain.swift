import AppKit
import SkyDriveCore
import SkyDriveUI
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
    private let overlay = OverlayController()
    private let stopMonitor = StopMonitor()
    private var monitorOffWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        PermissionCenter.promptsEnabled = true
        setupStatusItem()
        setupPanel()
        setupHotKey()

        viewModel.onStateChanged = { [weak self] state in
            self?.updateStatusIcon(for: state)
        }

        // Stop: the «Стоп» capsule, Esc Esc, and the menu all end the same run.
        overlay.onStop = { [weak self] in self?.viewModel.stopExecution() }
        stopMonitor.onDoubleEsc = { [weak self] in self?.viewModel.stopExecution() }
        overlay.onPhase = { [weak self] phase in self?.phaseChanged(phase) }

        // «Да» / «Нет»: the card, Return / Esc and the voice all answer the same question.
        overlay.onAnswer = { [weak self] yes in
            _ = self?.viewModel.runtime?.broker.answer(yes: yes)
        }
        overlay.onOpenPermission = { title in
            if let kind = PermissionKind.kind(forTitle: title) { PermissionCenter.shared.openSettings(kind) }
        }

        Task {
            await viewModel.bootstrap()
            if let rt = viewModel.runtime {
                await rt.setEvents(overlay.sink)
                await rt.engine.configure(activityGate: .some(stopMonitor.gate))
                rt.broker.onWaiting = { [weak self] _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.questionAsked() } }
                }
                rt.broker.onResolved = { [weak self] _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.questionResolved() } }
                }
            }
        }
    }

    /// A spoken command that needs «да»: the microphone opens by itself for the answer.
    private func questionAsked() {
        guard viewModel.runtime?.lastRunWasVoice == true, viewModel.isVoiceReady, !viewModel.isListening else { return }
        viewModel.toggleVoiceListening()
    }

    private func questionResolved() {
        overlay.dismissQuestion()
        viewModel.stopListeningIfActive()
    }

    /// The input monitor (Esc Esc, pause on the user's own mouse and keys) lives only while the agent works.
    /// Input Monitoring is asked for the first time a run needs it.
    private func phaseChanged(_ phase: AgentPhase) {
        switch phase {
        case .thinking, .acting, .awaitingConfirmation:
            monitorOffWork?.cancel(); monitorOffWork = nil
            stopMonitor.start(requestPermission: true)
        case .idle:
            monitorOffWork?.cancel()
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.stopMonitor.stop() } }
            monitorOffWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        case .listening:
            break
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
