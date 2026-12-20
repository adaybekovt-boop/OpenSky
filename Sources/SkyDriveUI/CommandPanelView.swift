import AppKit
import SkyDriveCore
import SwiftUI

public struct CommandPanelView: View {
    @ObservedObject var viewModel: SkyDriveViewModel
    let onDismiss: () -> Void
    let onQuit: () -> Void

    private let quickSamples: [String] = [
        "открой Brave",
        "открой в Brave YouTube и найди ролик про Unreal Engine",
        "открой папку Загрузки",
        "какая громкость",
        "снимок окна",
    ]

    public init(viewModel: SkyDriveViewModel, onDismiss: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onDismiss = onDismiss
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Spotlight-style command bar
            HStack(spacing: 10) {
                Image(systemName: viewModel.uiState == .running ? "bolt.badge.clock.fill" : "bolt.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(viewModel.uiState == .error ? .orange : .accentColor)

                TextField("Введите команду, например: открой Brave", text: $viewModel.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .regular))
                    .onSubmit {
                        viewModel.executeCurrentInput()
                    }

                if viewModel.uiState == .running {
                    Button("Стоп") {
                        viewModel.stopExecution()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button {
                        viewModel.toggleVoiceListening()
                    } label: {
                        Image(systemName: viewModel.isListening ? "mic.fill" : "mic")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(viewModel.isListening ? .red : .blue)
                    .controlSize(.small)
                    .help("Голосовой ввод (Parakeet v3 + Silero VAD)")

                    Button("Выполнить") {
                        viewModel.executeCurrentInput()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if viewModel.isListening || !viewModel.interimTranscript.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.red)
                    Text(viewModel.interimTranscript.isEmpty ? "Слушаю…" : "«\(viewModel.interimTranscript)»")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    if !viewModel.interimRoutePreview.isEmpty {
                        Text(viewModel.interimRoutePreview)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            // Quick sample chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickSamples, id: \.self) { sample in
                        // A sample is only put into the field: it runs on the real Mac when the person presses Return.
                        Button(sample) { viewModel.inputText = sample }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            // Status strip
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(viewModel.statusMessage)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if !viewModel.isAccessibilityTrusted {
                    Button("Выдать Accessibility") {
                        viewModel.requestAccessibilityPermission()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11, weight: .medium))
                } else {
                    Text("AX: OK")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Tab selector
            HStack {
                Picker("", selection: $viewModel.selectedTab) {
                    ForEach(PanelTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Spacer()

                Button("Скрыть (Esc)") { onDismiss() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Button("Выход") { onQuit() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            // Content area
            Group {
                switch viewModel.selectedTab {
                case .trace:
                    traceTabView
                case .snapshot:
                    snapshotTabView
                case .apps:
                    appsTabView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 720, height: 480)
        .onAppear {
            viewModel.refreshPermissions()
        }
        .onExitCommand {
            onDismiss()
        }
    }

    private var statusColor: Color {
        switch viewModel.uiState {
        case .ready: return .green
        case .listening: return .red
        case .running: return .blue
        case .error: return .orange
        }
    }

    // MARK: - Trace Tab

    private var traceTabView: some View {
        HSplitView {
            List(viewModel.traces, selection: $viewModel.selectedTraceID) { trace in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(trace.inputText)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Text(trace.status.rawValue)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(trace.status == .succeeded ? .green : .orange)
                    }
                    HStack(spacing: 8) {
                        Text(trace.routeName ?? "unmatched")
                        if let speechTotal = trace.speechToFirstActionMs {
                            Text("voice: \(String(format: "%.0f", speechTotal)) ms")
                        } else if let t1 = trace.textToFirstActionMs {
                            Text("act: \(String(format: "%.1f", t1)) ms")
                        }
                        if let t2 = trace.textToVisibleResultMs {
                            Text("vis: \(String(format: "%.1f", t2)) ms")
                        }
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .tag(trace.id)
            }
            .frame(minWidth: 260, idealWidth: 300)

            VStack(alignment: .leading, spacing: 8) {
                if let trace = viewModel.selectedTrace {
                    Text(trace.formattedTimeline())
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Spacer()
                } else {
                    Text("Введите команду выше, чтобы увидеть метки времени Trace.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(14)
                    Spacer()
                }

                if !viewModel.traceLogPath.isEmpty {
                    Divider()
                    Text("Журнал JSONL: \(viewModel.traceLogPath)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Snapshot Tab

    private var snapshotTabView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Снять активное окно (AX)") {
                    viewModel.captureSnapshotOfPreviousApp()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if let snap = viewModel.latestSnapshot {
                    Text("\(snap.appName) · \(snap.elements.count) элем. · \(String(format: "%.1f", snap.durationMs)) мс · \(snap.engineName)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            if !viewModel.isAccessibilityTrusted {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(.orange)
                    Text("Нет права Универсальный доступ (Accessibility). Для снимка чужих окон и кликов выдайте право в Системных настройках.")
                        .font(.system(size: 11))
                    Spacer()
                    Button("Открыть настройки") {
                        viewModel.requestAccessibilityPermission()
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
            }

            if let snap = viewModel.latestSnapshot {
                List(snap.elements) { elem in
                    HStack {
                        Text(elem.formattedLine)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                        Spacer()
                        Button("Нажать @\(elem.ref)") {
                            viewModel.clickSnapshotRef(elem.ref)
                        }
                        .controlSize(.mini)
                    }
                }
            } else {
                Spacer()
                HStack {
                    Spacer()
                    Text("Нажмите «Снять активное окно (AX)» или введите «снимок окна».")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer()
            }
        }
    }

    // MARK: - Apps Tab

    private var appsTabView: some View {
        VStack(spacing: 6) {
            HStack {
                TextField("Поиск по словарю приложений…", text: $viewModel.appSearchFilter)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                Button("Пересканировать") {
                    viewModel.rescanApplications()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            List(viewModel.filteredApps) { app in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(app.displayName)
                            .font(.system(size: 12, weight: .semibold))
                        if app.localizedName != app.englishName {
                            Text("(\(app.englishName))")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if app.hasScriptingDictionary {
                            Text("sdef")
                                .font(.system(size: 9, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.blue.opacity(0.15))
                                .clipShape(Capsule())
                        }
                        Text(app.bundleID)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if !app.urlSchemes.isEmpty {
                        Text("URL-схемы: \(app.urlSchemes.prefix(5).joined(separator: ", "))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
