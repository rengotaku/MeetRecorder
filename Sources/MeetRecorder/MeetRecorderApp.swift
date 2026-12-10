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
            // 区画の高さを固定しているので、ウィンドウの大きさは中身で決まり、状態が変わっても変わらない
            ContentView(vm: appDelegate.viewModel)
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

    /// 区画の高さ。全状態で同じ高さにして、状態や表示内容が変わっても要素が上下に動かないようにする。
    private enum SlotHeight {
        static let header: CGFloat = 44
        static let time: CGFloat = 56
        static let source: CGFloat = 86
        static let message: CGFloat = 52
        static let main: CGFloat = 44
        static let secondary: CGFloat = 28
    }

    private var phase: ScreenPhase {
        if vm.isFinalizing { return .finalizing }
        if vm.isRecording { return .recording }
        if vm.isMonitoring { return .ready }
        return .preparing
    }

    private var safariLabel: String {
        vm.captureScope == .systemWide ? "相手の声（システム）" : "相手の声（Safari）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
                .frame(height: SlotHeight.header, alignment: .leading)
            elapsedTimeView
                .frame(maxWidth: .infinity)
                .frame(height: SlotHeight.time)
            VStack(spacing: 8) {
                sourceBox(
                    label: safariLabel,
                    issue: safariIssue,
                    level: vm.safariLevel,
                    state: sourceState(
                        waiting: vm.isWaitingForSafari,
                        reconnecting: vm.isSafariReconnecting,
                        notCapturing: vm.isSafariNotCapturing,
                        level: vm.safariLevel
                    ),
                    gain: $vm.safariGain
                )
                sourceBox(
                    label: "自分の声（マイク）",
                    issue: micIssue,
                    level: vm.micLevel,
                    state: sourceState(
                        waiting: false,
                        reconnecting: vm.isMicReconnecting,
                        notCapturing: vm.isMicNotCapturing,
                        level: vm.micLevel
                    ),
                    gain: $vm.micGain
                )
            }
            messageSlot
                .frame(height: SlotHeight.message)
            mainButton
                .frame(height: SlotHeight.main)
            secondaryRow
                .frame(height: SlotHeight.secondary)
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { vm.refreshPermissions() }
        .sheet(isPresented: $vm.isShowingAdvancedSettings) {
            AdvancedSettingsView(vm: vm)
        }
    }

    // MARK: - ① Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("MeetRecorder")
                .font(.title2.bold())
            Text("Safari（Google Meet）の音声 + マイク音声を録音")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - ② Elapsed time

    private var elapsedTimeView: some View {
        let recording = phase == .recording
        // 保存中は録音した長さを残す。録音していないときは薄い 0:00:00 にする
        let text = (recording || phase == .finalizing) ? vm.formattedElapsedTimeHMS : "0:00:00"
        return HStack(spacing: 10) {
            Circle()
                .fill(recording ? Color.red : Color.clear)
                .frame(width: 14, height: 14)
            Text(text)
                .font(.system(size: 40, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(recording ? .primary : Color.secondary.opacity(0.35))
        }
    }

    // MARK: - ③ Sources

    private struct SourceIssue {
        let message: String
        let actionTitle: String
        let action: () -> Void
    }

    private var safariIssue: SourceIssue? {
        if !vm.screenAuthorized {
            return SourceIssue(message: "画面収録の権限がありません", actionTitle: "設定を開く") {
                vm.openScreenRecordingSettings()
            }
        }
        if vm.captureScope != .systemWide && !vm.safariRunning {
            return SourceIssue(message: "Safari が起動していません", actionTitle: "Safari を開く") {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            }
        }
        return nil
    }

    private var micIssue: SourceIssue? {
        guard !vm.micAuthorized else { return nil }
        return SourceIssue(message: "マイクの権限がありません", actionTitle: "設定を開く") {
            vm.openMicrophoneSettings()
        }
    }

    /// 準備前はメーターを出さず、使えるかどうかだけを出す。
    private var showsMeter: Bool { phase == .ready || phase == .recording }

    private func sourceBox(
        label: String,
        issue: SourceIssue?,
        level: Float,
        state: (text: String, color: Color),
        gain: Binding<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.subheadline.bold())
                Spacer()
                if let issue = issue {
                    Label(issue.message, systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                    Button(issue.actionTitle, action: issue.action)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Text(state.text)
                        .font(.caption)
                        .foregroundColor(state.color)
                }
            }
            .frame(height: 22)
            if showsMeter {
                LevelMeterView(level: level)
            } else {
                Color.clear.frame(height: 10)
            }
            gainRow(value: gain)
        }
        .padding(.horizontal, 10)
        .frame(height: SlotHeight.source)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.25))
        )
    }

    private func sourceState(waiting: Bool, reconnecting: Bool, notCapturing: Bool, level: Float) -> (text: String, color: Color) {
        switch phase {
        case .preparing:
            return ("✓ 使えます", .green)
        case .finalizing:
            return ("停止", .secondary)
        case .ready, .recording:
            if waiting { return ("Safari の起動を待っています", .secondary) }
            if reconnecting { return ("再接続中", .orange) }
            if notCapturing { return ("停止", .orange) }
            if level < RecorderViewModel.silenceLevelThreshold { return ("無音", .secondary) }
            return ("聞こえています", .green)
        }
    }

    private func gainRow(value: Binding<Double>) -> some View {
        HStack {
            Text("音量")
                .font(.caption)
                .foregroundColor(.secondary)
            Slider(value: value, in: 0...2, step: 0.05)
                .controlSize(.small)
            Text("\(Int(value.wrappedValue * 100))%")
                .font(.caption.monospacedDigit())
                .frame(width: 42, alignment: .trailing)
        }
    }

    // MARK: - ④ Message

    private enum MessageKind { case error, warning, success, progress, info }

    private struct MessageButton {
        let title: String
        let action: () -> Void
    }

    private struct Message {
        let kind: MessageKind
        let text: String
        var buttons: [MessageButton] = []
    }

    /// お知らせ欄に出すのは 1 件だけ。優先順はエラー → 録音中の警告 → テスト音 → 保存完了 → 案内。
    private var currentMessage: Message {
        if let error = vm.errorMessage {
            return Message(kind: .error, text: error, buttons: errorButtons(for: error))
        }
        if phase == .recording, let warning = silenceWarning {
            return Message(kind: .warning, text: warning)
        }
        if phase == .ready, vm.captureScope == .systemWide {
            switch vm.toneTestState {
            case .idle:
                break
            case .running:
                return Message(kind: .progress, text: "テスト音を再生中…")
            case .passed:
                return Message(kind: .success, text: "テスト音を取得できました")
            case .failed(let message):
                return Message(kind: .error, text: message)
            }
        }
        if phase == .ready, let last = vm.lastRecordingOutput {
            var text = "保存しました: \(last.mixedURL.lastPathComponent)"
            if let s = last.safariURL, let m = last.micURL {
                text += "（個別: \(s.lastPathComponent), \(m.lastPathComponent)）"
            }
            return Message(kind: .success, text: text, buttons: [
                MessageButton(title: "再生") { vm.revealOrOpenLastRecording() },
                MessageButton(title: "Finder で表示") { vm.revealLastRecording() },
            ])
        }
        switch phase {
        case .preparing:
            return Message(kind: .info, text: "録音を始めると、ここに状況を表示します")
        case .ready:
            return Message(kind: .info, text: "相手と自分の声が「聞こえています」になれば録音できます")
        case .recording:
            return Message(kind: .info, text: "取得が止まったり無音が続いたりすると、ここに表示します")
        case .finalizing:
            return Message(kind: .progress, text: "保存が終わるとファイル名を表示します")
        }
    }

    private func errorButtons(for message: String) -> [MessageButton] {
        let mentionsPermission = message.contains("権限") || message.contains("許可")
        let showScreen = !vm.screenAuthorized
            || (mentionsPermission && (message.contains("画面収録") || message.contains("Safari") || message.contains("システム")))
        let showMic = !vm.micAuthorized || (mentionsPermission && message.contains("マイク"))
        var buttons: [MessageButton] = []
        if showScreen {
            buttons.append(MessageButton(title: "画面収録の設定") { vm.openScreenRecordingSettings() })
        }
        if showMic {
            buttons.append(MessageButton(title: "マイクの設定") { vm.openMicrophoneSettings() })
        }
        return buttons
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

    private var messageSlot: some View {
        let message = currentMessage
        let color: Color
        let icon: String?
        switch message.kind {
        case .error: color = .red; icon = "xmark.circle.fill"
        case .warning: color = .orange; icon = "exclamationmark.triangle.fill"
        case .success: color = .green; icon = "checkmark.circle.fill"
        case .progress: color = .secondary; icon = nil
        case .info: color = .secondary; icon = nil
        }
        let filled = message.kind != .info && message.kind != .progress
        return HStack(spacing: 8) {
            if message.kind == .progress {
                ProgressView()
                    .controlSize(.small)
            } else if let icon = icon {
                Image(systemName: icon)
                    .foregroundColor(color)
            }
            Text(message.text)
                .font(.caption)
                .foregroundColor(filled ? color : .secondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(message.text)
            Spacer(minLength: 0)
            ForEach(message.buttons.indices, id: \.self) { i in
                Button(message.buttons[i].title, action: message.buttons[i].action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(filled ? color.opacity(0.1) : Color.clear)
        )
    }

    // MARK: - ⑤ Main button

    private var mainButton: some View {
        let title: String
        switch phase {
        case .preparing: title = "● 録音開始"
        case .ready: title = vm.lastRecordingOutput != nil ? "● 新しく録音" : "● 録音開始"
        case .recording: title = "■ 録音停止"
        case .finalizing: title = "保存しています…"
        }
        let disabled: Bool
        switch phase {
        case .preparing, .ready:
            disabled = vm.isStartingRecording || vm.isStartingMonitoring || vm.toneTestState == .running
        case .recording:
            disabled = false
        case .finalizing:
            disabled = true
        }
        return Button {
            Task { await vm.toggleRecording() }
        } label: {
            Text(title)
                .font(.title3.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(.red)
        .keyboardShortcut("r", modifiers: .command)
        .disabled(disabled)
    }

    // MARK: - ⑥ Secondary buttons

    private var secondaryRow: some View {
        let busy = phase == .recording || phase == .finalizing
        return HStack(spacing: 10) {
            if vm.isMonitoring {
                Button("音声テスト停止") {
                    Task { await vm.stopMonitoring() }
                }
                .disabled(busy || vm.isStartingMonitoring || vm.toneTestState == .running)
            } else {
                Button("音声テスト開始") {
                    Task { await vm.startMonitoring() }
                }
                .disabled(busy || vm.isStartingRecording || vm.isStartingMonitoring)
            }
            if phase == .ready && vm.captureScope == .systemWide {
                Button("テスト音で確認") {
                    Task { await vm.runToneTest() }
                }
                .disabled(vm.isStartingRecording || vm.toneTestState == .running)
            }
            Spacer()
            Button("詳細設定…") {
                vm.isShowingAdvancedSettings = true
            }
            .disabled(busy)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

/// 詳細設定。画面の中で開閉すると高さが変わるので、シートで開く。
struct AdvancedSettingsView: View {
    @ObservedObject var vm: RecorderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("詳細設定")
                .font(.headline)

            Picker("取得範囲", selection: $vm.captureScope) {
                ForEach(SafariCaptureScope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.menu)
            // Changing scope mid-test would restart the capture under a running test.
            .disabled(vm.toneTestState == .running)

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

            HStack {
                Spacer()
                Button("閉じる") {
                    vm.isShowingAdvancedSettings = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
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
