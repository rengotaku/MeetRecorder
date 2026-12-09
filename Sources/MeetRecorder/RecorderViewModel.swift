import AppKit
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

    @Published var isMonitoring = false
    @Published var isRecording = false
    /// True while CAF files are being encoded to M4A after recording stops.
    @Published var isFinalizing = false
    @Published var elapsedSeconds: Int = 0

    @Published var captureScope: SafariCaptureScope = .safariOnly {
        didSet { toneTestState = .idle }
    }
    @Published var toneTestState: ToneTestState = .idle
    @Published var saveSeparateTracks: Bool = false
    @Published var safariGain: Double = 1.0 {
        didSet { mixer.updateGains(safari: Float(safariGain), mic: Float(micGain)) }
    }
    @Published var micGain: Double = 1.0 {
        didSet { mixer.updateGains(safari: Float(safariGain), mic: Float(micGain)) }
    }

    @Published var saveDirectory: URL
    @Published var lastRecordingOutput: RecordingOutput?

    private let safariBuffer = StereoRingBuffer()
    private let micBuffer = StereoRingBuffer()
    private lazy var safariCapture = SafariAudioCapture(ringBuffer: safariBuffer)
    private lazy var micCapture = MicAudioCapture(ringBuffer: micBuffer)
    private lazy var mixer = AudioMixerRecorder(safariBuffer: safariBuffer, micBuffer: micBuffer)

    private var uiTimer: Timer?
    private var recordingStartDate: Date?
    private var finalizeTask: Task<Void, Never>?
    private var micRestartTask: Task<Void, Never>?
    /// True while `startRecording()` waits for monitoring to start; blocks the tone test.
    @Published private(set) var isStartingRecording = false
    /// True while captures are being started; the stop button is disabled so a stop cannot race the start.
    @Published private(set) var isStartingMonitoring = false

    private static let micRestartAttempts = 5

    init() {
        let musicDir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        self.saveDirectory = musicDir.appendingPathComponent("MeetRecorder", isDirectory: true)

        safariCapture.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.safariStatus = status }
        }
        safariCapture.onError = { [weak self] err in
            Task { @MainActor in
                self?.errorMessage = err
                self?.safariStatus = "停止"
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
            micStatus = "エラー"
            errors.append(error.localizedDescription)
        }

        do {
            try await safariCapture.start(scope: captureScope)
        } catch {
            safariStatus = "エラー"
            errors.append(error.localizedDescription)
        }

        startUITimer()

        if !errors.isEmpty {
            errorMessage = errors.joined(separator: "\n")
        }
    }

    func restartSafariCapture() async {
        errorMessage = nil
        do {
            try await safariCapture.start(scope: captureScope)
        } catch {
            safariStatus = "エラー"
            errorMessage = error.localizedDescription
        }
    }

    private func scheduleMicRestart() {
        micRestartTask?.cancel()
        micRestartTask = Task { @MainActor [weak self] in
            await self?.restartMicCapture()
        }
    }

    /// Re-creates the mic engine after the input device changed; AVAudioEngine stops itself in that case.
    /// Retries a few times because the new device may not be ready yet (e.g. while Bluetooth switches).
    private func restartMicCapture() async {
        var lastError: Error?
        for attempt in 1...Self.micRestartAttempts {
            guard isMonitoring, !Task.isCancelled else { return }
            micStatus = "入力デバイスの変更を検知。再接続中（\(attempt)/\(Self.micRestartAttempts)）"
            do {
                try await micCapture.start()
                if !isMonitoring {
                    // Monitoring was stopped while the engine was starting.
                    micCapture.stop()
                }
                return
            } catch {
                lastError = error
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard isMonitoring else { return }
        micStatus = "エラー"
        errorMessage = "マイクの再接続に失敗しました: \(lastError?.localizedDescription ?? "不明なエラー")"
    }

    /// Seconds to wait for the tone after starting playback (tone length + capture latency).
    private static let toneTestTimeout: Double = 5

    /// Plays a 1 kHz tone with afplay and checks that the system-wide capture picks it up.
    /// Only for `.systemWide`: Safari-only capture never hears a tone played by another app.
    func runToneTest() async {
        guard captureScope == .systemWide, !isRecording, !isStartingRecording, toneTestState != .running else { return }
        toneTestState = .running
        if !isMonitoring {
            await startMonitoring()
        }
        guard isMonitoring, safariStatus != "エラー" else {
            toneTestState = .failed("音声の取得を開始できませんでした。上のエラーを確認してください。")
            return
        }

        let detector = ToneDetector()
        safariCapture.setToneDetector(detector)
        defer { safariCapture.setToneDetector(nil) }

        let process: Process
        do {
            process = try TestTonePlayer.play()
        } catch {
            toneTestState = .failed("テスト音を再生できませんでした: \(error.localizedDescription)")
            return
        }
        defer {
            if process.isRunning { process.terminate() }
        }

        let deadline = Date().addingTimeInterval(Self.toneTestTimeout)
        while Date() < deadline {
            if detector.isDetected {
                toneTestState = .passed
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        toneTestState = .failed("テスト音を検出できませんでした。出力デバイスと音量、画面収録の権限を確認してください。")
    }

    func stopMonitoring() async {
        if isRecording {
            await stopRecording()
        }
        isMonitoring = false
        micRestartTask?.cancel()
        micRestartTask = nil
        uiTimer?.invalidate()
        uiTimer = nil
        micCapture.stop()
        await safariCapture.stop()
        safariBuffer.reset()
        micBuffer.reset()
        safariLevel = 0
        micLevel = 0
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
        if !isMonitoring {
            await startMonitoring()
        }
        // The tone test may have started while monitoring was starting; never record its tone.
        guard toneTestState != .running else {
            errorMessage = "テスト音の確認中は録音を開始できません。"
            return
        }

        do {
            mixer.updateGains(safari: Float(safariGain), mic: Float(micGain))
            let output = try mixer.startRecording(in: saveDirectory, saveSeparateTracks: saveSeparateTracks)
            lastRecordingOutput = output
            recordingStartDate = Date()
            elapsedSeconds = 0
            isRecording = true
            startUITimer()
        } catch {
            errorMessage = "録音開始に失敗しました: \(error.localizedDescription)"
        }
    }

    func stopRecording() async {
        let recorded = mixer.stopRecording()
        isRecording = false
        recordingStartDate = nil
        guard let recorded else { return }

        lastRecordingOutput = recorded
        isFinalizing = true
        let task = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                RecordingFinalizer.finalize(recorded)
            }.value
            guard let self else { return }
            self.lastRecordingOutput = result.output
            if !result.failures.isEmpty {
                self.errorMessage = result.failures.joined(separator: "\n")
            }
            self.isFinalizing = false
            self.finalizeTask = nil
        }
        finalizeTask = task
        await task.value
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
        guard let url = lastRecordingOutput?.mixedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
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
                self.safariLevel = min(1, self.safariBuffer.currentLevel() * Float(self.safariGain))
                self.micLevel = min(1, self.micBuffer.currentLevel() * Float(self.micGain))
                if self.isRecording, let start = self.recordingStartDate {
                    self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                }
            }
        }
    }
}
