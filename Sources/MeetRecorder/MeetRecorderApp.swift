import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Owned here (not by the App struct) so quitting can stop and save a recording in progress.
    let viewModel = RecorderViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard viewModel.isRecording || viewModel.isFinalizing else { return .terminateNow }

        if viewModel.isRecording {
            let alert = NSAlert()
            alert.messageText = "録音中です"
            alert.informativeText = "録音を停止して保存してから終了しますか？"
            alert.addButton(withTitle: "停止して終了")
            alert.addButton(withTitle: "キャンセル")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }

        Task { @MainActor in
            await self.viewModel.finishForTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct MeetRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("MeetRecorder") {
            ContentView(vm: appDelegate.viewModel)
                // 上揃えにして、詳細設定の開閉で上の要素が上下に動かないようにする
                .frame(minWidth: 500, minHeight: 500, alignment: .top)
        }
        .windowResizability(.contentSize)
    }
}

enum ScreenPhase {
    case preparing   // not monitoring
    case ready       // monitoring, idle (or just saved)
    case recording
    case finalizing
}

struct ContentView: View {
    @ObservedObject var vm: RecorderViewModel

    private var micAuthorized: Bool { vm.micAuthorized }
    private var screenAuthorized: Bool { vm.screenAuthorized }
    private var safariRunning: Bool { vm.safariRunning }

    private var phase: ScreenPhase {
        if vm.isFinalizing { return .finalizing }
        if vm.isRecording { return .recording }
        if vm.isMonitoring { return .ready }
        return .preparing
    }

    private var showsSavedCard: Bool {
        phase == .ready && vm.lastRecordingOutput != nil
    }

    private var safariLabel: String {
        vm.captureScope == .systemWide ? "相手の声（システム）" : "相手の声（Safari）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            if let errorMessage = vm.errorMessage {
                errorBanner(errorMessage)
            }

            switch phase {
            case .preparing:
                checklistSection(showOnlyFailures: false)
                primaryButton(title: "● 録音開始", tint: .red, shortcut: true) {
                    Task { await vm.toggleRecording() }
                }
                .disabled(vm.isStartingRecording || vm.isStartingMonitoring || vm.toneTestState == .running)
                HStack {
                    Spacer()
                    Button("音声テスト開始") {
                        Task { await vm.startMonitoring() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isStartingRecording || vm.isStartingMonitoring)
                }
            case .ready:
                metersSection
                checklistSection(showOnlyFailures: true)
                if showsSavedCard, let last = vm.lastRecordingOutput {
                    savedFileCard(last)
                }
                primaryButton(title: showsSavedCard ? "● 新しく録音" : "● 録音開始", tint: .red, shortcut: true) {
                    Task { await vm.toggleRecording() }
                }
                .disabled(vm.isStartingRecording || vm.isStartingMonitoring || vm.toneTestState == .running)
                secondaryActionsRow
            case .recording:
                elapsedTimeView
                metersSection
                HStack(spacing: 16) {
                    gainRow(title: "相手の声", value: $vm.safariGain)
                    gainRow(title: "自分の声", value: $vm.micGain)
                }
                if let warning = silenceWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                primaryButton(title: "■ 録音停止", tint: .red, shortcut: true) {
                    Task { await vm.toggleRecording() }
                }
            case .finalizing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("保存しています…")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
            }

            if phase != .recording {
                advancedSection
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { vm.refreshPermissions() }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("MeetRecorder")
                .font(.title2.bold())
            Text("Safari（Google Meet）の音声 + マイク音声を録音")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Primary button

    private func primaryButton(title: String, tint: Color?, shortcut: Bool, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            Text(title)
                .font(.title3.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(tint ?? .accentColor)
        return Group {
            if shortcut {
                button.keyboardShortcut("r", modifiers: .command)
            } else {
                button
            }
        }
    }

    /// Secondary controls in the ready state: tone test (system-wide only) and stopping the audio test.
    private var secondaryActionsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if vm.captureScope == .systemWide {
                    Button("テスト音で確認") {
                        Task { await vm.runToneTest() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isStartingRecording || vm.toneTestState == .running)
                }
                Spacer()
                Button("音声テスト停止") {
                    Task { await vm.stopMonitoring() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.isStartingMonitoring || vm.toneTestState == .running)
            }
            if vm.captureScope == .systemWide {
                toneTestStatus
            }
        }
    }

    @ViewBuilder
    private var toneTestStatus: some View {
        switch vm.toneTestState {
        case .idle:
            EmptyView()
        case .running:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("テスト音を再生中…")
                    .font(.caption)
            }
        case .passed:
            Label("テスト音を取得できました", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.green)
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Checklist

    private var showsSafariRow: Bool { vm.captureScope != .systemWide }

    @ViewBuilder
    private func checklistSection(showOnlyFailures: Bool) -> some View {
        let rows = checklistRows.filter { !showOnlyFailures || !$0.ok }
        if !rows.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, id: \.title) { row in
                        HStack(spacing: 8) {
                            Image(systemName: row.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(row.ok ? .green : .red)
                            Text(row.title)
                            Spacer()
                            if !row.ok {
                                Button(row.actionTitle, action: row.action)
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(6)
            }
        }
    }

    private struct ChecklistRow {
        let title: String
        let ok: Bool
        let actionTitle: String
        let action: () -> Void
    }

    private var checklistRows: [ChecklistRow] {
        var rows = [
            ChecklistRow(title: "マイクの権限", ok: micAuthorized, actionTitle: "設定を開く") {
                vm.openMicrophoneSettings()
            },
            ChecklistRow(title: "画面収録の権限", ok: screenAuthorized, actionTitle: "設定を開く") {
                vm.openScreenRecordingSettings()
            },
        ]
        if showsSafariRow {
            rows.append(ChecklistRow(title: "Safari の起動", ok: safariRunning, actionTitle: "Safari を開く") {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            })
        }
        return rows
    }

    // MARK: - Meters

    private var metersSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                meterRow(
                    label: safariLabel,
                    level: vm.safariLevel,
                    state: sourceState(
                        waiting: vm.isWaitingForSafari,
                        reconnecting: vm.isSafariReconnecting,
                        notCapturing: vm.isSafariNotCapturing,
                        level: vm.safariLevel
                    )
                )
                meterRow(
                    label: "自分の声（マイク）",
                    level: vm.micLevel,
                    state: sourceState(
                        waiting: false,
                        reconnecting: vm.isMicReconnecting,
                        notCapturing: vm.isMicNotCapturing,
                        level: vm.micLevel
                    )
                )
            }
            .padding(6)
        }
    }

    private func sourceState(waiting: Bool, reconnecting: Bool, notCapturing: Bool, level: Float) -> (text: String, color: Color) {
        if waiting { return ("Safari の起動を待っています", .secondary) }
        if reconnecting { return ("再接続中", .orange) }
        if notCapturing { return ("停止", .orange) }
        if level < RecorderViewModel.silenceLevelThreshold { return ("無音", .secondary) }
        return ("聞こえています", .green)
    }

    private func meterRow(label: String, level: Float, state: (text: String, color: Color)) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.subheadline.bold())
                Spacer()
                Text(state.text)
                    .font(.caption)
                    .foregroundColor(state.color)
            }
            LevelMeterView(level: level)
        }
    }

    // MARK: - Recording

    private var elapsedTimeView: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.red)
                .frame(width: 14, height: 14)
            Text(vm.formattedElapsedTimeHMS)
                .font(.system(size: 44, weight: .bold, design: .monospaced))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var silenceWarning: String? {
        let limit = RecorderViewModel.silenceWarningSeconds
        var problems: [String] = []
        if vm.isSafariNotCapturing {
            let reason = vm.isWaitingForSafari ? "Safari の起動待ち" : "再接続中・停止"
            problems.append("\(safariLabel)が取得できていません（\(reason)）")
        } else if vm.safariSilentSeconds >= limit {
            problems.append("\(safariLabel)が \(Int(vm.safariSilentSeconds)) 秒間無音です")
        }
        if vm.isMicNotCapturing {
            problems.append("自分の声（マイク）が取得できていません（再接続中・停止）")
        } else if vm.micSilentSeconds >= limit {
            problems.append("自分の声（マイク）が \(Int(vm.micSilentSeconds)) 秒間無音です")
        }
        return problems.isEmpty ? nil : problems.joined(separator: " / ")
    }

    // MARK: - Saved

    private func savedFileCard(_ output: RecordingOutput) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("保存しました: \(output.mixedURL.lastPathComponent)", systemImage: "checkmark.circle.fill")
                .font(.callout.bold())
                .foregroundColor(.green)
            if let s = output.safariURL, let m = output.micURL {
                Text("個別: \(s.lastPathComponent), \(m.lastPathComponent)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 10) {
                Button("再生") {
                    vm.revealOrOpenLastRecording()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Finder で表示") {
                    vm.revealLastRecording()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.1))
        .cornerRadius(8)
    }

    // MARK: - Error

    private func errorBanner(_ message: String) -> some View {
        let mentionsPermission = message.contains("権限") || message.contains("許可")
        let showScreen = !screenAuthorized
            || (mentionsPermission && (message.contains("画面収録") || message.contains("Safari") || message.contains("システム")))
        let showMic = !micAuthorized || (mentionsPermission && message.contains("マイク"))
        return VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.caption)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
            if showScreen || showMic {
                HStack(spacing: 10) {
                    if showScreen {
                        Button("画面収録の設定を開く") {
                            vm.openScreenRecordingSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if showMic {
                        Button("マイクの設定を開く") {
                            vm.openMicrophoneSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08))
        .cornerRadius(8)
    }

    // MARK: - Advanced settings

    private var advancedSection: some View {
        DisclosureGroup("詳細設定") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("取得範囲", selection: $vm.captureScope) {
                    ForEach(SafariCaptureScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.menu)
                // Changing scope mid-test would restart the capture under a running test.
                .disabled(vm.toneTestState == .running)

                gainRow(title: "相手の声の音量", value: $vm.safariGain)
                gainRow(title: "自分の声の音量", value: $vm.micGain)

                HStack {
                    Text("保存先:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(vm.saveDirectory.path)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("変更...") {
                        vm.chooseSaveDirectory()
                    }
                    Button("開く") {
                        vm.openSaveDirectory()
                    }
                }

                Toggle("個別ファイル（Safari / マイク）も同時に保存する", isOn: $vm.saveSeparateTracks)
                    .font(.subheadline)
            }
            .padding(.top, 8)
        }
    }

    private func gainRow(title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: 0...2, step: 0.05)
            Text("\(Int(value.wrappedValue * 100))%")
                .font(.caption.monospacedDigit())
                .frame(width: 42, alignment: .trailing)
        }
    }
}

struct LevelMeterView: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.18))
                RoundedRectangle(cornerRadius: 4)
                    .fill(meterColor)
                    .frame(width: max(0, geo.size.width * CGFloat(min(1, max(0, level)))))
                    .animation(.linear(duration: 0.05), value: level)
            }
        }
        .frame(height: 10)
    }

    private var meterColor: Color {
        if level > 0.85 { return .red }
        if level > 0.65 { return .orange }
        return .green
    }
}
