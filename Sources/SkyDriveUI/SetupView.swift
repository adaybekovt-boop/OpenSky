import AppKit
import ApplicationServices
import SkyDriveCore
import SwiftUI

/// Everything SkyDrive needs, on one screen, before the first command: permissions, the voice model, the key.
public enum SetupItem: String, CaseIterable, Identifiable, Sendable {
    case microphone, accessibility, voice, inputMonitoring, automation, screenRecording, key
    public var id: String { rawValue }

    /// Without these nothing works: no hearing, no clicking, no speech recognition.
    public var isRequired: Bool { [.microphone, .accessibility, .voice].contains(self) }

    var title: String {
        switch self {
        case .microphone: return "Микрофон"
        case .accessibility: return "Универсальный доступ"
        case .voice: return "Голосовая модель"
        case .inputMonitoring: return "Мониторинг ввода"
        case .automation: return "Автоматизация"
        case .screenRecording: return "Запись экрана"
        case .key: return "Ключ Claude"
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
        case .key: return "Длинные задачи и тексты"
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
        case .key: return "key.fill"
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
    @Published public var keyDraft = ""
    /// The entrance animation ran (kept here: this toolchain has no SwiftUI @State macro).
    @Published var shown = false
    private var poll: Timer?
    private var closed = false

    public static let doneKey = "skydrive.firstRunDone"
    public static var isDone: Bool { UserDefaults.standard.bool(forKey: doneKey) }

    /// The three required items are in place right now (signature changes can take a permission away).
    public static var requiredReady: Bool {
        PermissionCenter.shared.status(.microphone) == .granted && AXIsProcessTrusted() && VoiceModels.isInstalled
    }

    public init(viewModel: SkyDriveViewModel) {
        self.viewModel = viewModel
        refresh()
        // Read once: a keychain read can show a macOS prompt, so it is never part of the 1 s polling.
        let s = ModelSettings.load()
        states[.key] = s.providerEnabled && KeychainStore.load(account: s.keyAccount) != nil ? .done : .missing
    }

    public var canStart: Bool { SetupItem.allCases.filter(\.isRequired).allSatisfy { states[$0] == .done } }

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
            installVoice()
        case .key:
            saveKey()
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

    private func installVoice() {
        if case .working = state(.voice) { return }
        states[.voice] = .working(0)
        Task {
            do {
                try await VoiceModels.install { p in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if case .working = self.states[.voice] { self.states[.voice] = .working(p) } } }
                }
                states[.voice] = .done
            } catch {
                states[.voice] = .failed("Не скачалось. Проверьте интернет и нажмите ещё раз.")
            }
        }
    }

    private func saveKey() {
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        var s = ModelSettings.load()
        guard KeychainStore.save(k, account: s.keyAccount) else {
            states[.key] = .failed("Не удалось сохранить ключ")
            return
        }
        s.providerEnabled = true
        s.save()
        keyDraft = ""
        viewModel.runtime?.configureModel(settings: s)
        states[.key] = .done
    }

    /// Fixed states for rendered previews (UIFrames).
    public func preview(_ s: [SetupItem: SetupState]) { states = s }

    public func finish() {
        guard canStart else { return }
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

    public var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .underWindowBackground).ignoresSafeArea()
            VStack(spacing: 0) {
                header
                    .padding(.top, 34)
                    .padding(.bottom, 22)
                VStack(spacing: 14) {
                    group(SetupItem.allCases.filter(\.isRequired), offset: 0)
                    group(SetupItem.allCases.filter { !$0.isRequired }, offset: 3)
                }
                Spacer(minLength: 16)
                CardPillButton(title: "Начать", prominent: true, disabled: !model.canStart, minWidth: 220, height: 38) { model.finish() }
                    .padding(.bottom, 26)
                    .animation(.easeOut(duration: 0.2), value: model.canStart)
            }
            .padding(.horizontal, 28)
        }
        .frame(width: 560, height: 680)
        .onAppear {
            guard live else { return }
            model.startWatching()
            withAnimation(reducedMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.86)) { model.shown = true }
        }
        .onDisappear { model.stopWatching() }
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
                SetupRow(item: item, state: model.state(item), keyDraft: $model.keyDraft) { model.act(item) }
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
    @Binding var keyDraft: String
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
            if item == .key {
                HStack(spacing: 8) {
                    SecureField("", text: $keyDraft, prompt: Text("sk-ant-…"))
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 10)
                        .frame(width: 150, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .textBackgroundColor).opacity(0.7)))
                        .onSubmit(action)
                    CardPillButton(title: "Сохранить", prominent: false, disabled: keyDraft.isEmpty, height: 28, action: action)
                }
            } else {
                CardPillButton(title: item == .voice ? "Скачать" : "Разрешить", prominent: item.isRequired, height: 28, action: action)
            }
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
