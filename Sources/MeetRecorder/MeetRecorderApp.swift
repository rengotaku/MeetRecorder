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
        static let time: CGFloat = 56
        static let source: CGFloat = 86
        static let message: CGFloat = 52
        static let main: CGFloat = 44
        static let secondary: CGFloat = 28
    }

    private var phase: ScreenPhase {
        if vm.isFinalizing { return .finalizing }
        if vm.isRecording { return .recording }
        if vm.isTesting { return .ready }
        return .preparing
    }

    /// 相手の声は、パソコンから出る音（システム全体）として取得する。
    private let safariLabel = "相手の声（システム全体）"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            elapsedTimeView
                .frame(maxWidth: .infinity)
                .frame(height: SlotHeight.time)
            VStack(spacing: 8) {
                sourceBox(
                    label: safariLabel,
                    issue: safariIssue,
                    hasToneButton: true,
                    level: vm.safariLevel,
                    state: sourceState(
                        reconnecting: vm.isSafariReconnecting,
                        notCapturing: vm.isSafariNotCapturing,
                        level: vm.safariLevel
                    ),
                    gain: $vm.safariGain
                )
                sourceBox(
                    label: "自分の声（マイク）",
                    issue: micIssue,
                    hasToneButton: false,
                    level: vm.micLevel,
                    state: sourceState(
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
        return nil
    }

    private var micIssue: SourceIssue? {
        guard !vm.micAuthorized else { return nil }
        return SourceIssue(message: "マイクの権限がありません", actionTitle: "設定を開く") {
            vm.openMicrophoneSettings()
        }
    }

    /// メーターは常に出し、取り込みが動いている間だけ有効にする（待機中のテスト音でも動く）。
    private var isMeterActive: Bool { vm.isMonitoring }

    private func sourceBox(
        label: String,
        issue: SourceIssue?,
        hasToneButton: Bool,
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
                // 自分の声の区画にも同じ幅の見えないボタンを置き、状態の文字の右端を相手の声とそろえる
                toneIconButton(visible: hasToneButton && issue == nil && toneAvailable)
            }
            .frame(height: 22)
            LevelMeterView(level: isMeterActive ? level : 0)
                .opacity(isMeterActive ? 1 : 0.35)
            gainRow(value: gain)
        }
        .padding(.horizontal, 10)
        .frame(height: SlotHeight.source)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.25))
        )
    }

    /// テスト音は待機・テスト中だけ。録音中に鳴らすと録音に入るので出さない。
    private var toneAvailable: Bool { phase == .preparing || phase == .ready }

    private func toneIconButton(visible: Bool) -> some View {
        let tip = "テスト音（ピー音）を鳴らして、相手の声として拾えるか確かめる"
        return Button {
            Task { await vm.runToneTest() }
        } label: {
            Image(systemName: "speaker.wave.2")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(tip)
        .accessibilityLabel(tip)
        .disabled(!visible || vm.isStartingRecording || vm.isStartingMonitoring || vm.toneTestState == .running)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
    }

    private func sourceState(reconnecting: Bool, notCapturing: Bool, level: Float) -> (text: String, color: Color) {
        // 取り込みが動いていれば、画面の状態によらず今の音の様子を出す
        if isMeterActive {
            if reconnecting { return ("再接続中", .orange) }
            if notCapturing { return ("停止", .orange) }
            if level < RecorderViewModel.silenceLevelThreshold { return ("無音", .secondary) }
            return ("聞こえています", .green)
        }
        return phase == .finalizing ? ("停止", .secondary) : ("✓ 使えます", .green)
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
            // 録音中のエラーが残ったまま保存中になっても、変換はやめられるようにする
            var buttons = errorButtons(for: error)
            if phase == .finalizing && !vm.isCancellingFinalize {
                buttons.append(cancelFinalizingButton)
            }
            return Message(kind: .error, text: error, buttons: buttons)
        }
        if phase == .recording, let warning = silenceWarning {
            return Message(kind: .warning, text: warning)
        }
        if phase == .ready || phase == .preparing {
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
        if phase == .ready || phase == .preparing, let last = vm.lastRecordingOutput {
            let text = vm.lastRecordingKeptAsCAF
                ? "変換せずに保存しました（CAF）: \(last.folderURL.lastPathComponent)"
                : "保存しました: \(last.folderURL.lastPathComponent)"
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
            if vm.isCancellingFinalize {
                return Message(kind: .progress, text: "変換をやめています…")
            }
            return Message(kind: .progress, text: "m4a に変換しています。テスト録音ならやめても構いません", buttons: [
                cancelFinalizingButton,
            ])
        }
    }

    private var cancelFinalizingButton: MessageButton {
        MessageButton(title: "変換をやめる") { vm.cancelFinalizing() }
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
            problems.append("\(safariLabel)が取得できていません（再接続中・停止）")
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
        case .preparing, .ready: title = vm.lastRecordingOutput != nil ? "● 新しく録音" : "● 録音開始"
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
            if vm.isTesting {
                Button("音声テスト停止") {
                    Task { await vm.stopTest() }
                }
                .disabled(busy || vm.isStartingMonitoring || vm.toneTestState == .running)
            } else {
                Button("音声テスト開始") {
                    Task { await vm.startTest() }
                }
                .disabled(busy || vm.isStartingRecording || vm.isStartingMonitoring)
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

            Toggle("個別ファイル（相手の声 / 自分の声）も同時に保存する", isOn: $vm.saveSeparateTracks)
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
