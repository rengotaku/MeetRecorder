import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import SwiftUI

enum ToneTestState: Equatable {
    case idle
    case running
    case passed
    case failed(String)
}

@MainActor
final class RecorderViewModel: ObservableObject {
    @Published var safariLevel: Float = 0
    @Published var micLevel: Float = 0

    @Published var safariStatus: String = "未開始"
    @Published var micStatus: String = "未開始"
    @Published var errorMessage: String?

    /// Pre-flight checklist state, refreshed when the app becomes active and every 2 s while idle.
    @Published private(set) var micAuthorized = false
    @Published private(set) var screenAuthorized = false

    @Published var isMonitoring = false
    /// 画面上の「音声テスト」中か。録音のために取得しているときは false にして、録音とテストを分ける。
    @Published private(set) var isTesting = false
    @Published var isRecording = false
    /// True while CAF files are being encoded to M4A after recording stops.
    @Published var isFinalizing = false
    @Published var elapsedSeconds: Int = 0
    /// Seconds each source has stayed below `silenceLevelThreshold` while monitoring.
    @Published private(set) var safariSilentSeconds: Double = 0
    @Published private(set) var micSilentSeconds: Double = 0

    /// True while the Safari / system-wide stream is running (not waiting, reconnecting or failed).
    @Published private(set) var isSafariCapturing = false
    @Published var toneTestState: ToneTestState = .idle
    /// 文字起こしで話者（自分 / 相手）を分けられるよう、個別ファイルも既定で保存する
    @Published var saveSeparateTracks: Bool = true
    @Published var safariGain: Double = 1.0 {
        didSet { mixer.updateGains(safari: Float(safariGain), mic: Float(micGain)) }
    }
    @Published var micGain: Double = 1.0 {
        didSet { mixer.updateGains(safari: Float(safariGain), mic: Float(micGain)) }
    }

    @Published var saveDirectory: URL
    @Published var lastRecordingOutput: RecordingOutput?
    /// 直前の録音の変換を途中でやめ、CAF のまま残したファイルがあるか
    @Published var lastRecordingKeptAsCAF = false
    /// 変換をやめるボタンを押し、変換が止まるのを待っているか
    @Published var isCancellingFinalize = false
    /// 詳細設定のシートを開いているか（このビルド環境では View 側の @State が使えないため、ここで持つ）
    @Published var isShowingAdvancedSettings = false

    private let safariBuffer = StereoRingBuffer()
    private let micBuffer = StereoRingBuffer()
    private lazy var safariCapture = SafariAudioCapture(ringBuffer: safariBuffer)
    private lazy var micCapture = MicAudioCapture(ringBuffer: micBuffer)
    private lazy var mixer = AudioMixerRecorder(safariBuffer: safariBuffer, micBuffer: micBuffer)

    private var uiTimer: Timer?
    private var permissionTimer: Timer?
    private var activeObserver: NSObjectProtocol?
    private var recordingStartDate: Date?
    private var finalizeTask: Task<Void, Never>?
    private var finalizeCancellation: CancellationFlag?
    private var micRestartTask: Task<Void, Never>?
    private var safariReconnectTask: Task<Void, Never>?
    /// True while `startRecording()` waits for monitoring to start; blocks the tone test.
    @Published private(set) var isStartingRecording = false
    /// True while captures are being started; the stop button is disabled so a stop cannot race the start.
    @Published private(set) var isStartingMonitoring = false

    init() {
        let musicDir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        self.saveDirectory = musicDir.appendingPathComponent("MeetRecorder", isDirectory: true)

        safariCapture.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.safariStatus = status }
        }
        safariCapture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self, self.isMonitoring else { return }
                self.isSafariCapturing = false
                guard ReconnectPolicy.isRetryable(error) else {
                    // e.g. stopped by the user from the OS: stay stopped until monitoring is started again.
                    self.safariReconnectTask?.cancel()
                    self.safariStatus = "停止"
                    self.errorMessage = "Safari（システム）音声の取得が停止しました: \(error.localizedDescription)"
                    return
                }
                self.safariStatus = "停止。再接続します"
                self.scheduleSafariReconnect()
            }
        }
        micCapture.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.micStatus = status }
        }
        micCapture.onConfigurationChange = { [weak self] in
            self?.scheduleMicRestart()
        }
        mixer.onError = { [weak self] err in
            Task { @MainActor in self?.errorMessage = err }
        }

        refreshPermissions()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isRecording, !self.isFinalizing else { return }
                self.refreshPermissions()
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshPermissions() }
        }
    }

    func refreshPermissions() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let screen = CGPreflightScreenCaptureAccess()
        if mic != micAuthorized { micAuthorized = mic }
        if screen != screenAuthorized { screenAuthorized = screen }
    }

    func startMonitoring() async {
        errorMessage = nil
        var errors: [String] = []
        // Set before starting captures so a device change during startup still triggers a mic restart.
        isMonitoring = true
        isStartingMonitoring = true
        defer { isStartingMonitoring = false }

        do {
            try await micCapture.start()
        } catch {
            if ReconnectPolicy.isRetryable(error) {
                scheduleMicRestart()
            } else {
                micStatus = "エラー"
                errors.append(error.localizedDescription)
            }
        }

        // First attempt inline so the result is known when this returns; retries continue in the background.
        do {
            try await safariCapture.start()
            isSafariCapturing = true
        } catch is CancellationError {
            // Superseded by a newer start or a stop; that one reports its own result.
        } catch {
            if ReconnectPolicy.isRetryable(error) {
                scheduleSafariReconnect()
            } else {
                safariStatus = "エラー"
                errors.append(error.localizedDescription)
            }
        }

        startUITimer()

        if !errors.isEmpty {
            errorMessage = errors.joined(separator: "\n")
        }
    }

    private func scheduleMicRestart() {
        micRestartTask?.cancel()
        micRestartTask = Task { @MainActor [weak self] in
            await self?.restartMicCapture()
        }
    }

    /// Re-creates the mic engine until it runs again: after an input device change (AVAudioEngine stops
    /// itself then), or when the mic could not be started. Retries while monitoring, backing off up to 5 s,
    /// because the new device may take a while to appear (e.g. while Bluetooth switches).
    private func restartMicCapture() async {
        var failures = 0
        var reportedMessage: String?
        while isMonitoring, !Task.isCancelled {
            micStatus = failures == 0 ? "マイクを再接続中" : "マイクを再接続中（\(failures + 1) 回目）"
            do {
                try await micCapture.start()
                if !isMonitoring {
                    // Monitoring was stopped while the engine was starting.
                    micCapture.stop()
                } else {
                    clearErrorMessage(ifEqualTo: reportedMessage)
                }
                return
            } catch {
                guard ReconnectPolicy.isRetryable(error) else {
                    micStatus = "エラー"
                    errorMessage = error.localizedDescription
                    return
                }
                failures += 1
                if failures == ReconnectPolicy.failuresBeforeReporting {
                    reportedMessage = "マイクに再接続できていません（再試行を続けます）: \(error.localizedDescription)"
                    errorMessage = reportedMessage
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(ReconnectPolicy.delay(afterFailures: failures) * 1_000_000_000))
        }
    }

    /// Clears the banner only if it still shows `message`, so other errors (e.g. a failed save) stay visible.
    private func clearErrorMessage(ifEqualTo message: String?) {
        if let message, errorMessage == message {
            errorMessage = nil
        }
    }

    private func scheduleSafariReconnect() {
        safariReconnectTask?.cancel()
        safariReconnectTask = Task { @MainActor [weak self] in
            await self?.reconnectSafariCapture()
        }
    }

    /// Starts the system-wide capture and keeps retrying until it runs, backing off up to 5 s between failed attempts.
    private func reconnectSafariCapture() async {
        var failures = 0
        var reportedMessage: String?
        while isMonitoring, !Task.isCancelled {
            do {
                try await safariCapture.start()
                if !isMonitoring {
                    // Monitoring was stopped while the stream was starting.
                    await safariCapture.stop()
                    return
                }
                isSafariCapturing = true
                clearErrorMessage(ifEqualTo: reportedMessage)
                return
            } catch is CancellationError {
                return // superseded by a newer start or a stop
            } catch {
                isSafariCapturing = false
                guard ReconnectPolicy.isRetryable(error) else {
                    safariStatus = "エラー"
                    errorMessage = error.localizedDescription
                    return
                }
                failures += 1
                safariStatus = "再接続中（\(failures) 回目）"
                if failures == ReconnectPolicy.failuresBeforeReporting {
                    reportedMessage = "システム全体の音声に再接続できていません（再試行を続けます）: \(error.localizedDescription)"
                    errorMessage = reportedMessage
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(ReconnectPolicy.delay(afterFailures: failures) * 1_000_000_000))
        }
    }

    /// Seconds to wait for the tone after starting playback (tone length + capture latency).
    private static let toneTestTimeout: Double = 5

    /// 音声テストを始める。録音中・保存中は始めない。
    func startTest() async {
        guard !isRecording, !isFinalizing, !isStartingRecording else { return }
        isTesting = true
        if !isMonitoring {
            await startMonitoring()
        }
    }

    /// 音声テストを止め、取得も止める。
    func stopTest() async {
        guard isTesting, !isRecording, !isStartingRecording else { return }
        isTesting = false
        await stopMonitoring()
    }

    /// Plays a 1 kHz tone with afplay and checks that the system-wide capture picks it up.
    /// 待機中に押されたときは、鳴らす間だけ取得して終わったら止める（画面上の音声テストは始めない）。
    func runToneTest() async {
        guard !isRecording, !isFinalizing, !isStartingRecording, toneTestState != .running else { return }
        toneTestState = .running
        let startedCaptureForTone = !isMonitoring
        if startedCaptureForTone {
            await startMonitoring()
        }
        let result = await playAndDetectTone()
        // 鳴らしている間にユーザーが音声テストを始めていたら、取得は止めない。
        // 結果を出す前に止める（先に出すと録音を始められ、その録音の取得を止めてしまうため）。
        if startedCaptureForTone && !isTesting && !isRecording && !isStartingRecording {
            await stopMonitoring()
        }
        toneTestState = result
    }

    private func playAndDetectTone() async -> ToneTestState {
        guard isMonitoring, isSafariCapturing else {
            return .failed("システム全体の音声を取得できていません。上の状態表示とエラーを確認してください。")
        }

        let detector = ToneDetector()
        safariCapture.setToneDetector(detector)
        defer { safariCapture.setToneDetector(nil) }

        let process: Process
        do {
            process = try TestTonePlayer.play()
        } catch {
            return .failed("テスト音を再生できませんでした: \(error.localizedDescription)")
        }
        defer {
            if process.isRunning { process.terminate() }
        }

        let deadline = Date().addingTimeInterval(Self.toneTestTimeout)
        while Date() < deadline {
            if detector.isDetected {
                return .passed
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return .failed("テスト音を検出できませんでした。出力デバイスと音量、画面収録の権限を確認してください。")
    }

    func stopMonitoring() async {
        if isRecording {
            await stopRecording()
        }
        isMonitoring = false
        micRestartTask?.cancel()
        micRestartTask = nil
        safariReconnectTask?.cancel()
        safariReconnectTask = nil
        isSafariCapturing = false
        uiTimer?.invalidate()
        uiTimer = nil
        micCapture.stop()
        await safariCapture.stop()
        safariBuffer.reset()
        micBuffer.reset()
        safariLevel = 0
        micLevel = 0
        safariSilenceStart = nil
        micSilenceStart = nil
        safariSilentSeconds = 0
        micSilentSeconds = 0
        safariStatus = "停止中"
        micStatus = "停止中"
    }

    func toggleRecording() async {
        if isRecording {
            await stopRecording()
        } else {
            await startRecording()
        }
    }

    func startRecording() async {
        guard toneTestState != .running else { return }
        // Reject repeated taps while monitoring is still starting, and while a previous recording is being saved.
        guard !isFinalizing, !isRecording, !isStartingRecording else { return }
        isStartingRecording = true
        defer { isStartingRecording = false }
        errorMessage = nil
        // 録音のために取得を始めたときは、録音を始められなかったら取得も止める
        let startedCaptureForRecording = !isMonitoring
        if startedCaptureForRecording {
            await startMonitoring()
        }
        // The tone test may have started while monitoring was starting; never record its tone.
        guard toneTestState != .running else {
            errorMessage = "テスト音の確認中は録音を開始できません。"
            if startedCaptureForRecording && !isTesting { await stopMonitoring() }
            return
        }

        do {
            mixer.updateGains(safari: Float(safariGain), mic: Float(micGain))
            let output = try mixer.startRecording(in: saveDirectory, saveSeparateTracks: saveSeparateTracks)
            lastRecordingOutput = output
            lastRecordingKeptAsCAF = false
            recordingStartDate = Date()
            elapsedSeconds = 0
            isRecording = true
            // テスト中に録音を始めたら、取得はそのまま録音に引き継ぎ、画面上のテストは終える
            isTesting = false
            // 前回のテスト音の結果は、録音後の保存完了の表示より古いので消す
            toneTestState = .idle
            startUITimer()
        } catch {
            errorMessage = "録音開始に失敗しました: \(error.localizedDescription)"
            if startedCaptureForRecording && !isTesting { await stopMonitoring() }
        }
    }

    func stopRecording() async {
        let recorded = mixer.stopRecording()
        isRecording = false
        recordingStartDate = nil
        if let recorded {
            lastRecordingOutput = recorded
            lastRecordingKeptAsCAF = false
            // 取得を止めている間も「保存中」と出し、変換をやめるボタンも押せるようにするため、先に立てる
            finalizeCancellation = CancellationFlag()
            isCancellingFinalize = false
            isFinalizing = true
        }
        // 録音を止めたら取得も止める（テストには戻らない）。録音ファイルは閉じ終えているので保存に影響しない
        await stopMonitoring()
        guard let recorded, let cancellation = finalizeCancellation else { return }
        let task = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                RecordingFinalizer.finalize(recorded, isCancelled: { cancellation.isCancelled })
            }.value
            guard let self else { return }
            self.lastRecordingOutput = result.output
            self.lastRecordingKeptAsCAF = result.cancelled
            if !result.failures.isEmpty {
                self.errorMessage = result.failures.joined(separator: "\n")
            }
            self.isFinalizing = false
            self.isCancellingFinalize = false
            self.finalizeCancellation = nil
            self.finalizeTask = nil
        }
        finalizeTask = task
        await task.value
    }

    /// 保存中の m4a への変換をやめる。変換し終えたファイルは m4a、それ以外は CAF のまま残る。
    /// 変換は 1 秒分ずつ進むので、押してから 1 秒ほどで録音を始められる画面に戻る。
    func cancelFinalizing() {
        guard isFinalizing, let cancellation = finalizeCancellation else { return }
        cancellation.cancel()
        isCancellingFinalize = true
    }

    /// Stops any recording in progress and waits until its files are finalized. Used before the app quits.
    func finishForTermination() async {
        if isRecording {
            await stopRecording()
        }
        await finalizeTask?.value
    }

    func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "選択"
        panel.directoryURL = saveDirectory
        if panel.runModal() == .OK, let url = panel.url {
            saveDirectory = url
        }
    }

    func openSaveDirectory() {
        try? FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveDirectory)
    }

    func revealLastRecording() {
        guard let url = lastRecordingOutput?.folderURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Level (after gain) below which a source counts as silent.
    static let silenceLevelThreshold: Float = 0.01
    /// Silence of at least this many seconds while recording triggers the warning.
    static let silenceWarningSeconds: Double = 30

    private var safariSilenceStart: Date?
    private var micSilenceStart: Date?

    var isMicCapturing: Bool { isMonitoring && micStatus.hasPrefix("マイク監視中") }
    var isSafariNotCapturing: Bool { isMonitoring && !isSafariCapturing }
    var isMicNotCapturing: Bool { isMonitoring && !isMicCapturing }

    var isSafariReconnecting: Bool { isMonitoring && safariStatus.contains("再接続") }
    var isMicReconnecting: Bool { isMonitoring && micStatus.contains("再接続") }

    var formattedElapsedTimeHMS: String {
        let h = elapsedSeconds / 3600
        let m = (elapsedSeconds % 3600) / 60
        let s = elapsedSeconds % 60
        return String(format: "%d:%02d:%02d", h, m, s)
    }

    func revealOrOpenLastRecording() {
        guard let url = lastRecordingOutput?.mixedURL else { return }
        NSWorkspace.shared.open(url)
    }

    var formattedElapsedTime: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func startUITimer() {
        uiTimer?.invalidate()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Levels are post-gain, and zero while the source is not capturing (no stale readings).
                let safariLevel = self.isSafariCapturing ? min(1, self.safariBuffer.currentLevel() * Float(self.safariGain)) : 0
                let micLevel = self.isMicCapturing ? min(1, self.micBuffer.currentLevel() * Float(self.micGain)) : 0
                self.safariLevel = safariLevel
                self.micLevel = micLevel
                self.updateSilence(rawSafari: safariLevel, rawMic: micLevel)
                if self.isRecording, let start = self.recordingStartDate {
                    self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                }
            }
        }
    }

    private func updateSilence(rawSafari: Float, rawMic: Float) {
        let now = Date()
        if rawSafari < Self.silenceLevelThreshold {
            if safariSilenceStart == nil { safariSilenceStart = now }
        } else {
            safariSilenceStart = nil
        }
        if rawMic < Self.silenceLevelThreshold {
            if micSilenceStart == nil { micSilenceStart = now }
        } else {
            micSilenceStart = nil
        }
        // Whole seconds only, so the published value changes once per second rather than every tick.
        let safariSecs = safariSilenceStart.map { Double(Int(now.timeIntervalSince($0))) } ?? 0
        let micSecs = micSilenceStart.map { Double(Int(now.timeIntervalSince($0))) } ?? 0
        if safariSecs != safariSilentSeconds { safariSilentSeconds = safariSecs }
        if micSecs != micSilentSeconds { micSilentSeconds = micSecs }
    }
}
