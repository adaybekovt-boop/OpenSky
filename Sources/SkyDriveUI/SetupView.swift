import AppKit
import ApplicationServices
import Combine
import SkyDriveCore
import SwiftUI

/// What SkyDrive can use before the first command: permissions and the voice model. The cloud model is not a step here:
/// it is connected, if at all, in Settings → Model.
public enum SetupItem: String, CaseIterable, Identifiable, Sendable {
    case microphone, accessibility, voice, inputMonitoring, automation, screenRecording
    public var id: String { rawValue }

    /// Worth doing first. None of them blocks the start: typing works without any, and each permission is asked
    /// again, in place, the moment a command needs it.
    public var isRecommended: Bool { [.microphone, .accessibility, .voice].contains(self) }

    var title: String {
        switch self {
        case .microphone: return "Микрофон"
        case .accessibility: return "Универсальный доступ"
        case .voice: return "Голосовая модель"
        case .inputMonitoring: return "Мониторинг ввода"
        case .automation: return "Автоматизация"
        case .screenRecording: return "Запись экрана"
        }
    }

    var purpose: String {
        switch self {
        case .microphone: return "Слышать команды"
        case .accessibility: return "Нажимать, прокручивать, вставлять текст"
        case .voice: return "Распознавание речи на Mac, 460 МБ"
        case .inputMonitoring: return "Остановка двойным Esc"
        case .automation: return "Finder и системные настройки без кликов"
        case .screenRecording: return "Смотреть на экран, когда кнопку не найти"
        }
    }

    var symbol: String {
        switch self {
        case .microphone: return "mic.fill"
        case .accessibility: return "hand.point.up.left.fill"
        case .voice: return "waveform"
        case .inputMonitoring: return "keyboard.fill"
        case .automation: return "gearshape.2.fill"
        case .screenRecording: return "rectangle.dashed.badge.record"
        }
    }
}

public enum SetupState: Equatable, Sendable {
    case missing, working(Double?), done, failed(String)
}

@MainActor
public final class SetupModel: ObservableObject {
    public let viewModel: SkyDriveViewModel
    public var onFinish: (@MainActor () -> Void)?

    @Published public private(set) var states: [SetupItem: SetupState] = [:]
    /// A first command typed right here, before anything is set up: it runs like any other.
    @Published public var tryText = ""
    /// The entrance animation ran (kept here: this toolchain has no SwiftUI @State macro).
    @Published var shown = false
    private var poll: Timer?
    private var closed = false
    private var voiceWatch: AnyCancellable?

    public static let doneKey = "skydrive.firstRunDone"
    public static var isDone: Bool { UserDefaults.standard.bool(forKey: doneKey) }

    public init(viewModel: SkyDriveViewModel) {
        self.viewModel = viewModel
        refresh()
        // The download belongs to the app, not to this window: the row only mirrors it.
        voiceWatch = VoiceInstaller.shared.$state.sink { [weak self] st in
            MainActor.assumeIsolated { if st != .missing || self?.states[.voice] == nil { self?.states[.voice] = st } }
        }
    }

    /// Nothing blocks the start.
    public var canStart: Bool { true }

    /// The three recommended items are in place.
    public var recommendedReady: Bool { SetupItem.allCases.filter(\.isRecommended).allSatisfy { states[$0] == .done } }

    public func state(_ item: SetupItem) -> SetupState { states[item] ?? .missing }

    public func startWatching() {
        closed = false
        refresh()
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    public func stopWatching() {
        closed = true
        poll?.invalidate()
        poll = nil
    }

    /// Reads every status again. A download in progress keeps its own state.
    public func refresh() {
        let pc = PermissionCenter.shared
        func set(_ item: SetupItem, _ ok: Bool) {
            if case .working = states[item] { return }
            states[item] = ok ? .done : (states[item].flatMap { if case .failed = $0 { return $0 }; return nil } ?? .missing)
        }
        set(.microphone, pc.status(.microphone) == .granted)
        set(.accessibility, AXIsProcessTrusted())
        set(.voice, VoiceModels.isInstalled)
        set(.inputMonitoring, pc.status(.inputMonitoring) == .granted)
        set(.screenRecording, pc.status(.screenRecording) == .granted)
        set(.automation, ["com.apple.finder", "com.apple.systemevents"].allSatisfy { pc.status(.automation($0)) == .granted })
    }

    public func act(_ item: SetupItem) {
        switch item {
        case .microphone:
            if PermissionCenter.shared.status(.microphone) == .notAsked {
                Task { _ = await WarmMicrophone.requestPermission(); refresh(); viewModel.refreshPermissions() }
            } else {
                PermissionCenter.shared.openSettings(.microphone)
            }
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            PermissionCenter.shared.openSettings(.accessibility)
        case .inputMonitoring:
            if !CGRequestListenEventAccess() { PermissionCenter.shared.openSettings(.inputMonitoring) }
        case .screenRecording:
            if !CGRequestScreenCaptureAccess() { PermissionCenter.shared.openSettings(.screenRecording) }
        case .automation:
            askAutomation()
        case .voice:
            VoiceInstaller.shared.start()
        }
    }

    private func askAutomation() {
        states[.automation] = .working(nil)
        Task.detached {
            // System Events runs only on demand: start it quietly so macOS can ask about it.
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systemevents").isEmpty,
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systemevents") {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                try? await Task.sleep(for: .milliseconds(400))
            }
            for id in ["com.apple.finder", "com.apple.systemevents"] { _ = PermissionCenter.automationStatus(id, ask: true) }
            await MainActor.run {
                self.states[.automation] = nil
                self.refresh()
            }
        }
    }

    public func tryNow() {
        let command = tryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        tryText = ""
        viewModel.execute(command: command)
    }

    /// Fixed states for rendered previews (UIFrames).
    public func preview(_ s: [SetupItem: SetupState]) { states = s }

    public func finish() {
        stopWatching()
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        onFinish?()
    }
}

public struct SetupView: View {
    @ObservedObject var model: SetupModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    let version: String
    let live: Bool
    private var appeared: Bool { model.shown || !live }

    public init(model: SetupModel, version: String = AppVersion.current?.description ?? "", appeared: Bool = false) {
        self.model = model
        self.version = version
        live = !appeared
    }

    /// The whole list on a tall screen, less on a short one.
    private static var height: CGFloat { min(744, max(520, (NSScreen.main?.visibleFrame.height ?? 752) - 8)) }

    public var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .underWindowBackground).ignoresSafeArea()
            VStack(spacing: 0) {
                // On a short screen the list scrolls; the way forward stays in sight.
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        header
                            .padding(.top, 34)
                            .padding(.bottom, 18)
                        tryField
                            .padding(.bottom, 14)
                        VStack(spacing: 14) {
                            group(SetupItem.allCases.filter(\.isRecommended), offset: 0)
                            group(SetupItem.allCases.filter { !$0.isRecommended }, offset: 3)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                CardPillButton(title: model.recommendedReady ? "Начать" : "Попробовать сейчас", prominent: true, minWidth: 220, height: 38) { model.finish() }
                    .padding(.top, 16)
                    .padding(.bottom, 26)
                    .animation(.easeOut(duration: 0.2), value: model.recommendedReady)
            }
            .padding(.horizontal, 28)
        }
        .frame(width: 560, height: Self.height)
        .onAppear {
            guard live else { return }
            model.startWatching()
            withAnimation(reducedMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.86)) { model.shown = true }
        }
        .onDisappear { model.stopWatching() }
    }

    /// The first command can be typed here, with nothing set up: the island shows what it did, with a way back.
    private var tryField: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.cursor")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("", text: $model.tryText, prompt: Text("Например: включи тёмную тему"))
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .onSubmit { model.tryNow() }
            if !model.tryText.isEmpty {
                Button { model.tryNow() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Выполнить")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
        )
        .opacity(appeared ? 1 : 0)
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.18), radius: 10, y: 5)
                .scaleEffect(appeared ? 1 : 0.86)
                .opacity(appeared ? 1 : 0)
            Text("SkyDrive")
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.3)
            if !version.isEmpty {
                Text(version)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func group(_ items: [SetupItem], offset: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element) { i, item in
                if i > 0 { Divider().padding(.leading, 56) }
                SetupRow(item: item, state: model.state(item)) { model.act(item) }
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 10)
                    .animation(reducedMotion ? .easeOut(duration: 0.15) : .spring(response: 0.46, dampingFraction: 0.84).delay(Double(offset + i) * 0.045), value: appeared)
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07), lineWidth: 0.5)
        )
    }
}

struct SetupRow: View {
    let item: SetupItem
    let state: SetupState
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var done: Bool { state == .done }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((done ? Color.green : Color.accentColor).opacity(colorScheme == .dark ? 0.22 : 0.13))
                Image(systemName: item.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(done ? Color.green : Color.accentColor)
            }
            .frame(width: 30, height: 30)
            .animation(.easeOut(duration: 0.25), value: done)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 13.5, weight: .semibold))
                if case .failed(let why) = state {
                    Text(why).font(.system(size: 12)).foregroundStyle(.red)
                } else {
                    Text(item.purpose).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
    }

    @ViewBuilder private var trailing: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19))
                .foregroundStyle(.green)
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        case .working(let p):
            if let p {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2.5)
                    Circle().trim(from: 0, to: max(0.03, p))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.3), value: p)
                }
                .frame(width: 20, height: 20)
            } else {
                ProgressView().controlSize(.small)
            }
        case .missing, .failed:
            CardPillButton(title: item == .voice ? "Скачать" : "Разрешить", prominent: item.isRecommended, height: 28, action: action)
        }
    }
}

/// Native macOS translucent window material backdrop.
struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
    }
}
