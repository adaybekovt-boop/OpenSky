import AppKit
import SwiftUI
import SkyDriveCore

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

    public func saveKeyAndNext() {
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty {
            let s = ModelSettings.load()
            if KeychainStore.save(k, account: s.keyAccount) { keyDraft = ""; viewModel.runtime?.configureModel(settings: s) }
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
            // The progress bar reaches the end before the next step opens.
            try? await Task.sleep(for: .milliseconds(400))
            if step == .apps { next() }
        }
    }

    public func runTest() {
        guard let rt = viewModel.runtime, !testRunning else { return }
        testRunning = true
        testResult = nil
        Task {
            let t0 = ContinuousClock.now
            let out = await rt.run(command: Self.testCommand)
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

    public init(model: FirstRunModel) {
        self.model = model
        self.viewModel = model.viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            VStack(spacing: 18) {
                Image(systemName: symbol)
                    .font(.system(size: 52, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
                Text(title).font(.system(size: 22, weight: .semibold))
                content
            }
            .id(model.step)
            .transition(.opacity)
            Spacer(minLength: 8)
            HStack(spacing: 7) {
                ForEach(FirstRunStep.allCases, id: \.rawValue) { s in
                    Circle().fill(s.rawValue <= model.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.3)).frame(width: 6, height: 6)
                }
            }
            .padding(.bottom, 18)
        }
        .frame(width: 420, height: 380)
        .animation(.easeOut(duration: 0.2), value: model.step)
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
        case .key: return "Ключ модели"
        case .microphone: return "Микрофон"
        case .accessibility: return "Универсальный доступ"
        case .apps: return "Приложения"
        case .test: return "Проверка"
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .key:
            VStack(spacing: 14) {
                SecureField("", text: $model.keyDraft, prompt: Text("sk-…")).textFieldStyle(.roundedBorder).frame(width: 280)
                HStack {
                    Button("Пропустить") { model.next() }
                    Button("Сохранить") { model.saveKeyAndNext() }.buttonStyle(.borderedProminent).disabled(model.keyDraft.isEmpty)
                }
            }
        case .microphone:
            VStack(spacing: 14) {
                if model.microphoneGranted {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(.green)
                } else {
                    HStack {
                        Button("Пропустить") { model.next() }
                        Button("Разрешить") { model.askMicrophone() }.buttonStyle(.borderedProminent)
                    }
                }
            }
        case .accessibility:
            VStack(spacing: 14) {
                if model.accessibilityGranted {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(.green)
                } else {
                    HStack {
                        Button("Пропустить") { model.next() }
                        Button("Открыть настройки") { model.askAccessibility() }.buttonStyle(.borderedProminent)
                    }
                }
            }
        case .apps:
            VStack(spacing: 10) {
                if viewModel.scanTotal > 0 {
                    ProgressView(value: Double(viewModel.scanDone), total: Double(max(1, viewModel.scanTotal))).frame(width: 260)
                    Text("\(viewModel.scanDone) из \(viewModel.scanTotal)").font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        case .test:
            VStack(spacing: 14) {
                Text("«\(FirstRunModel.testCommand)»").font(.system(size: 15)).foregroundStyle(.secondary)
                if let r = model.testResult {
                    Text(r).font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center).frame(width: 320)
                }
                HStack {
                    Button(model.testResult == nil ? "Выполнить" : "Ещё раз") { model.runTest() }.disabled(model.testRunning || viewModel.runtime == nil)
                    Button("Готово") { model.finish() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
