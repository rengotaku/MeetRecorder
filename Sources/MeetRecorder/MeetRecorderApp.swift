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
                .frame(minWidth: 500, minHeight: 500)
        }
        .windowResizability(.contentSize)
    }
}

struct ContentView: View {
    @ObservedObject var vm: RecorderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            safariSection
            micSection
            recordingOptionsSection
            controlsSection

            if let errorMessage = vm.errorMessage {
                errorBanner(errorMessage)
            }

            if vm.isFinalizing {
                finalizingBanner
            } else if let last = vm.lastRecordingOutput, !vm.isRecording {
                savedFileBanner(last)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: vm.captureScope) { _ in
            if vm.isMonitoring {
                Task { await vm.restartSafariCapture() }
            }
        }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("MeetRecorder")
                    .font(.title2.bold())
                Text("Safari（Google Meet）の音声 + マイク音声を録音")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if vm.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                    Text(vm.formattedElapsedTime)
                        .font(.system(.title3, design: .monospaced).bold())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.12))
                .cornerRadius(8)
            }
        }
    }

    private var safariSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Safari（Google Meet）音声", systemImage: "safari")
                        .font(.headline)
                    Spacer()
                    Text(vm.safariStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Picker("取得範囲", selection: $vm.captureScope) {
                    ForEach(SafariCaptureScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.menu)
                // Changing scope mid-test would restart the capture under a running test.
                .disabled(vm.toneTestState == .running)

                LevelMeterView(level: vm.safariLevel)

                toneTestRow

                HStack {
                    Text("音量")
                        .font(.caption)
                        .frame(width: 34, alignment: .leading)
                    Slider(value: $vm.safariGain, in: 0...2, step: 0.05)
                    Text("\(Int(vm.safariGain * 100))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 42, alignment: .trailing)
                }
            }
            .padding(6)
        }
    }

    private var toneTestRow: some View {
        HStack(spacing: 8) {
            Button("テスト音で確認") {
                Task { await vm.runToneTest() }
            }
            .font(.caption)
            .disabled(vm.captureScope != .systemWide || vm.isRecording || vm.isStartingRecording
                      || vm.toneTestState == .running)

            switch vm.toneTestState {
            case .idle:
                Text(vm.captureScope == .systemWide
                     ? "1kHz のテスト音を鳴らして、取得できるか確かめます"
                     : "取得範囲が「システム全体」のときに使えます")
                    .font(.caption)
                    .foregroundColor(.secondary)
            case .running:
                ProgressView()
                    .controlSize(.small)
                Text("テスト音を再生中…")
                    .font(.caption)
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
    }

    private var micSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("マイク（自分の声）", systemImage: "mic.fill")
                        .font(.headline)
                    Spacer()
                    Text(vm.micStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                LevelMeterView(level: vm.micLevel)

                HStack {
                    Text("音量")
                        .font(.caption)
                        .frame(width: 34, alignment: .leading)
                    Slider(value: $vm.micGain, in: 0...2, step: 0.05)
                    Text("\(Int(vm.micGain * 100))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 42, alignment: .trailing)
                }
            }
            .padding(6)
        }
    }

    private var recordingOptionsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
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
            .padding(6)
        }
    }

    private var controlsSection: some View {
        HStack(spacing: 12) {
            Button(vm.isMonitoring ? "監視を再接続" : "音声テスト開始") {
                Task { await vm.startMonitoring() }
            }
            .disabled(vm.isRecording)

            if vm.isMonitoring && !vm.isRecording {
                Button("監視停止") {
                    Task { await vm.stopMonitoring() }
                }
                .disabled(vm.isStartingMonitoring || vm.toneTestState == .running)
            }

            Spacer()

            Button {
                Task { await vm.toggleRecording() }
            } label: {
                Label(
                    vm.isRecording ? "録音停止" : "録音開始",
                    systemImage: vm.isRecording ? "stop.circle.fill" : "record.circle"
                )
                .frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .tint(vm.isRecording ? .red : .accentColor)
            .disabled(vm.isFinalizing)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.caption)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("画面収録の設定を開く") {
                    vm.openScreenRecordingSettings()
                }
                .font(.caption)
                Button("マイクの設定を開く") {
                    vm.openMicrophoneSettings()
                }
                .font(.caption)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08))
        .cornerRadius(8)
    }

    private var finalizingBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("m4a に変換中…")
                .font(.caption)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.1))
        .cornerRadius(8)
    }

    private func savedFileBanner(_ output: RecordingOutput) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("保存完了: \(output.mixedURL.lastPathComponent)")
                    .font(.caption.bold())
                if let s = output.safariURL, let m = output.micURL {
                    Text("個別: \(s.lastPathComponent), \(m.lastPathComponent)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Button("Finderで表示") {
                vm.revealLastRecording()
            }
            .font(.caption)
        }
        .padding(10)
        .background(Color.green.opacity(0.1))
        .cornerRadius(8)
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
