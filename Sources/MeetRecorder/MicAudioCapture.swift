import AVFoundation
import Foundation

/// Captures the user's microphone audio via AVAudioEngine without routing back to speakers (no echo).
final class MicAudioCapture {
    private var engine: AVAudioEngine?
    private var configurationObserver: NSObjectProtocol?
    private let converter = CanonicalAudioConverter()
    private let ringBuffer: StereoRingBuffer

    var onStatusChange: ((String) -> Void)?
    /// Called on the main actor when the input device or its format changes (e.g. AirPods connected).
    /// AVAudioEngine stops itself in that case, so the owner must call `start()` again.
    /// Set it before `start()`; the value at `start()` time is used.
    var onConfigurationChange: (@MainActor @Sendable () -> Void)?

    init(ringBuffer: StereoRingBuffer) {
        self.ringBuffer = ringBuffer
    }

    static func ensurePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func start() async throws {
        stop()
        ringBuffer.reset()

        let granted = await Self.ensurePermission()
        guard granted else {
            throw MicError.permissionDenied
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let hwFormat = inputNode.inputFormat(forBus: 0)

        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            throw MicError.noMicrophone
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            if let converted = self.converter.convert(pcmBuffer: buffer) {
                self.ringBuffer.write(canonicalBuffer: converted)
            }
        }

        // Only inputNode tap is used; mainMixerNode is not connected to outputNode so there is no monitoring echo.
        newEngine.prepare()
        try newEngine.start()
        self.engine = newEngine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [onConfigurationChange] _ in
            // MainActor.assumeIsolated would avoid the hop but needs Swift 5.9; README targets Swift 5.8.
            Task { @MainActor in
                onConfigurationChange?()
            }
        }

        let deviceName = AVCaptureDevice.default(for: .audio)?.localizedName ?? "デフォルトマイク"
        onStatusChange?("マイク監視中（\(deviceName)）")
    }

    func stop() {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        guard let existing = engine else { return }
        existing.inputNode.removeTap(onBus: 0)
        existing.stop()
        engine = nil
    }

    enum MicError: LocalizedError {
        case permissionDenied
        case noMicrophone

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "「マイク」の権限が必要です。システム設定 ＞ プライバシーとセキュリティ ＞ マイク で MeetRecorder を許可してください。"
            case .noMicrophone:
                return "利用可能なマイクが見つかりませんでした。"
            }
        }
    }
}
