import AppKit
import SkyDriveCore
import SwiftUI

public enum FirstRunStep: Int, CaseIterable {
    case key, microphone, accessibility, apps, test
}

/// First launch, one thing at a time. Every step can be skipped except the app scan, which just runs.
@MainActor
public final class FirstRunModel: ObservableObject {
    public let viewModel: SkyDriveViewModel
    public var onMicPromptReturned: (@MainActor () -> Void)?
    public var onFinish: (@MainActor () -> Void)?

    @Published public private(set) var step: FirstRunStep = .key
    @Published public var keyDraft = ""
    @Published public private(set) var microphoneGranted = false
    @Published public private(set) var accessibilityGranted = false
    @Published public private(set) var testResult: String?
    @Published public private(set) var testRunning = false
    private var closed = false
    private var askingMic = false
    private var poll: Timer?
    private var scanStarted = false

    public static let testCommand = "какая громкость"
    public static let doneKey = "skydrive.firstRunDone"
    public static var isDone: Bool { UserDefaults.standard.bool(forKey: doneKey) }

    public init(viewModel: SkyDriveViewModel, startingAt step: FirstRunStep = .key, autoScan: Bool = true, microphoneGranted: Bool? = nil) {
        self.viewModel = viewModel
        self.step = step
        self.microphoneGranted = microphoneGranted ?? (PermissionCenter.shared.status(.microphone) == .granted)
        accessibilityGranted = PermissionCenter.shared.status(.accessibility) == .granted
        if step == .apps, autoScan { beginScan() }
    }

    public func next() {
        guard !closed else { return }
        guard var n = FirstRunStep(rawValue: step.rawValue + 1) else { finish(); return }
        if n == .microphone, microphoneGranted { n = .accessibility }
        if n == .accessibility, accessibilityGranted { n = .apps }
        step = n
        if n == .apps { beginScan() }
        if n == .accessibility { startPolling() } else { poll?.invalidate(); poll = nil }
    }

    public func close() {
        closed = true
        poll?.invalidate()
        poll = nil
    }

    public func finish() {
        close()
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        onFinish?()
    }

    // MARK: steps

    public func useLocalCommands() {
        keyDraft = ""
        var settings = ModelSettings.load()
        settings.providerEnabled = false
        settings.save()
        viewModel.runtime?.configureModel(settings: settings)
        next()
    }

    @Published public private(set) var keyError: String?
    public func saveKeyAndNext() {
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        var s = ModelSettings.load()
        guard KeychainStore.save(k, account: s.keyAccount) else {
            keyError = "Не удалось сохранить ключ. Можно продолжить без него."
            return
        }
        s.providerEnabled = true
        s.save()
        keyError = nil
        keyDraft = ""
        if let rt = viewModel.runtime {
            rt.configureModel(settings: s)
        } else {
            Task { [weak viewModel] in
                await viewModel?.bootstrap()
                viewModel?.runtime?.configureModel(settings: .load())
            }
        }
        next()
    }

    public func askMicrophone() {
        guard !closed, step == .microphone, !askingMic else { return }
        askingMic = true
        Task {
            let granted = await WarmMicrophone.requestPermission()
            askingMic = false
            guard !closed, step == .microphone else { return }
            microphoneGranted = granted
            onMicPromptReturned?()
            if granted { next() }
            else { viewModel.microphoneDenied() }
        }
    }

    public func askAccessibility() {
        Task {
            await PermissionCenter.shared.resetAsked()
            await PermissionCenter.shared.ensure(.accessibility, reason: "Первый запуск")
            PermissionCenter.shared.openSettings(.accessibility)
        }
        startPolling()
    }

    private func startPolling() {
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard self != nil else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.accessibilityGranted = PermissionCenter.shared.status(.accessibility) == .granted
                if self.accessibilityGranted, self.step == .accessibility { self.next() }
            }
        }
    }

    private func beginScan() {
        guard !scanStarted else { return }
        scanStarted = true
        Task {
            guard !closed else { return }
            await viewModel.bootstrap()
            try? await Task.sleep(for: .milliseconds(350))
            if !closed, step == .apps { next() }
        }
    }

    public func runTest() {
        guard let rt = viewModel.runtime, !testRunning else { return }
        testRunning = true
        testResult = nil
        Task {
            let t0 = ContinuousClock.now
            let out = await rt.run(command: Self.testCommand)
            guard !closed else { return }
            let ms = t0.duration(to: .now)
            let total = Double(ms.components.seconds) * 1000 + Double(ms.components.attoseconds) / 1e15
            let line = out.reply ?? out.trace.outputSummary ?? out.trace.errorMessage ?? ""
            testResult = String(format: "%@ · %.0f мс", line, total)
            testRunning = false
        }
    }
}

public struct FirstRunView: View {
    @ObservedObject var model: FirstRunModel
    @ObservedObject var viewModel: SkyDriveViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @FocusState private var keyFocused: Bool

    public init(model: FirstRunModel) {
        self.model = model
        self.viewModel = model.viewModel
    }

    public var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .underWindowBackground)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 20)
                VStack(spacing: 18) {
                    medallion
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .tracking(-0.2)
                    content
                }
                .id(model.step)
                .transition(reducedMotion ? .opacity : .asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)
                ))
                Spacer(minLength: 16)
                stepDots
                    .padding(.bottom, 20)
            }
            .padding(.horizontal, 28)
        }
        .frame(width: 520, height: 420)
        .animation(reducedMotion ? .easeOut(duration: 0.2) : .spring(response: 0.34, dampingFraction: 0.86), value: model.step)
    }

    private var medallionTint: Color {
        colorScheme == .dark ? Color(red: 0.25, green: 0.62, blue: 1.0) : Color.accentColor
    }

    private var medallion: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    RadialGradient(
                        colors: [
                            medallionTint.opacity(colorScheme == .dark ? 0.26 : 0.16),
                            medallionTint.opacity(colorScheme == .dark ? 0.10 : 0.05),
                        ],
                        center: .topLeading,
                        startRadius: 4,
                        endRadius: 64
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(medallionTint.opacity(colorScheme == .dark ? 0.32 : 0.22), lineWidth: 0.75)
                )
                .shadow(color: medallionTint.opacity(colorScheme == .dark ? 0.18 : 0.12), radius: 14, y: 6)

            Image(systemName: symbol)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(medallionTint)
                .symbolRenderingMode(.monochrome)
        }
        .frame(width: 68, height: 68)
    }

    private var stepDots: some View {
        HStack(spacing: 6) {
            ForEach(FirstRunStep.allCases, id: \.rawValue) { s in
                let isCurrent = s == model.step
                let isPast = s.rawValue < model.step.rawValue
                Capsule()
                    .fill(isCurrent ? Color.accentColor : (isPast ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.16)))
                    .frame(width: isCurrent ? 18 : 5, height: 5)
            }
        }
        .animation(reducedMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82), value: model.step)
    }

    private var symbol: String {
        switch model.step {
        case .key: return "key.fill"
        case .microphone: return "mic.fill"
        case .accessibility: return "accessibility"
        case .apps: return "square.grid.2x2.fill"
        case .test: return "checkmark.seal.fill"
        }
    }

    private var title: String {
        switch model.step {
        case .key: return "Начните с локальных команд"
        case .microphone: return "Микрофон"
        case .accessibility: return "Универсальный доступ"
        case .apps: return "Приложения"
        case .test: return "Проверка"
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .key:
            VStack(spacing: 16) {
                Text("Открывайте приложения и папки без ключа. Внешнюю модель можно подключить позже.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 352)
                CardPillButton(title: "Попробовать без ключа", prominent: true, minWidth: 200, height: 36) { model.useLocalCommands() }
                if let error = model.keyError { Text(error).foregroundStyle(.red) }
                SecureField("Ключ внешней модели (необязательно)", text: $model.keyDraft, prompt: Text("sk-…"))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($keyFocused)
                    .onSubmit { if !model.keyDraft.isEmpty { model.saveKeyAndNext() } }
                    .padding(.horizontal, 12)
                    .frame(width: 276, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(colorScheme == .dark ? 0.50 : 0.85))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(keyFocused ? Color.accentColor.opacity(0.8) : Color.primary.opacity(0.14), lineWidth: keyFocused ? 1.5 : 0.75)
                    )
                HStack(spacing: 10) {
                    CardPillButton(title: "Подключить модель", prominent: false, disabled: model.keyDraft.isEmpty, minWidth: 112, height: 32) { model.saveKeyAndNext() }
                }
            }
        case .microphone:
            VStack(spacing: 14) {
                if model.microphoneGranted {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 24)).foregroundStyle(.green)
                } else {
                    HStack(spacing: 10) {
                        CardPillButton(title: "Пропустить", prominent: false, minWidth: 112, height: 32) { model.next() }
                        CardPillButton(title: "Разрешить", prominent: true, minWidth: 112, height: 32) { model.askMicrophone() }
                    }
                }
            }
        case .accessibility:
            VStack(spacing: 14) {
                if model.accessibilityGranted {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 24)).foregroundStyle(.green)
                } else {
                    HStack(spacing: 10) {
                        CardPillButton(title: "Пропустить", prominent: false, minWidth: 112, height: 32) { model.next() }
                        CardPillButton(title: "Открыть настройки", prominent: true, minWidth: 148, height: 32) { model.askAccessibility() }
                    }
                }
            }
        case .apps:
            VStack(spacing: 10) {
                if viewModel.scanTotal > 0 {
                    ProgressView(value: Double(viewModel.scanDone), total: Double(max(1, viewModel.scanTotal)))
                        .tint(.accentColor)
                        .frame(width: 248)
                    Text("\(viewModel.scanDone) из \(viewModel.scanTotal)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        case .test:
            VStack(spacing: 14) {
                Text("«\(FirstRunModel.testCommand)»")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: Capsule())

                if let r = model.testResult {
                    Text(r)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(width: 300)
                }

                let ran = model.testResult != nil
                HStack(spacing: 10) {
                    CardPillButton(
                        title: ran ? "Ещё раз" : "Выполнить",
                        prominent: !ran,
                        disabled: model.testRunning || viewModel.runtime == nil,
                        minWidth: 112,
                        height: 32
                    ) { model.runTest() }

                    CardPillButton(
                        title: "Готово",
                        prominent: ran,
                        minWidth: 112,
                        height: 32
                    ) { model.finish() }
                }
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
