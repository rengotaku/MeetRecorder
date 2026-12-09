import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

enum SafariCaptureScope: String, CaseIterable, Identifiable {
    case safariOnly = "Safariのみ"
    case systemWide = "システム全体（Safariで拾えない場合）"

    var id: String { rawValue }
}

/// Captures Safari (or system-wide) audio on macOS 13+ via ScreenCaptureKit.
final class SafariAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let streamLock = NSLock()
    private var _stream: SCStream?
    /// The active stream. Guarded by a lock because the delegate reads it on SCStream's queue.
    private var stream: SCStream? {
        get { streamLock.lock(); defer { streamLock.unlock() }; return _stream }
        set { streamLock.lock(); _stream = newValue; streamLock.unlock() }
    }
    private let audioQueue = DispatchQueue(label: "com.takuyakishira.MeetRecorder.safariAudio", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "com.takuyakishira.MeetRecorder.safariVideo", qos: .background)
    private let converter = CanonicalAudioConverter()
    private let ringBuffer: StereoRingBuffer
    private let detectorLock = NSLock()
    private var toneDetector: ToneDetector?

    var onStatusChange: ((String) -> Void)?
    var onError: ((String) -> Void)?

    init(ringBuffer: StereoRingBuffer) {
        self.ringBuffer = ringBuffer
        super.init()
    }

    func start(scope: SafariCaptureScope) async throws {
        await stop()
        ringBuffer.reset()

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw CaptureError.permissionDenied("「画面収録」の権限が必要です。システム設定 ＞ プライバシーとセキュリティ ＞ 画面収録 で MeetRecorder を許可してください。（詳細: \(error.localizedDescription)）")
        }

        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }

        let filter: SCContentFilter
        switch scope {
        case .safariOnly:
            guard let safariApp = content.applications.first(where: { $0.bundleIdentifier == "com.apple.Safari" }) else {
                throw CaptureError.safariNotRunning
            }
            filter = SCContentFilter(display: display, including: [safariApp], exceptingWindows: [])
        case .systemWide:
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        // Minimal video footprint since we only need audio
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(CanonicalAudio.sampleRate)
        config.channelCount = Int(CanonicalAudio.channelCount)

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        // Registering a lightweight screen handler avoids macOS 13 SCStream warnings
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)

        try await newStream.startCapture()
        self.stream = newStream

        let targetLabel = scope == .safariOnly ? "Safari（Google Meet）" : "システム全体"
        onStatusChange?("\(targetLabel) の音声を監視中")
    }

    func stop() async {
        guard let existing = stream else { return }
        stream = nil
        do {
            try await existing.stopCapture()
        } catch {
            // Stream may already be stopped if Safari exited
        }
    }

    /// Routes captured audio to `detector` as well as the ring buffer; pass nil to stop.
    func setToneDetector(_ detector: ToneDetector?) {
        detectorLock.lock()
        toneDetector = detector
        detectorLock.unlock()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        if let converted = converter.convert(sampleBuffer: sampleBuffer) {
            ringBuffer.write(canonicalBuffer: converted)
            detectorLock.lock()
            let detector = toneDetector
            detectorLock.unlock()
            detector?.feed(converted)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Ignore a stream that was already replaced by a newer one.
        guard stream === self.stream else { return }
        onError?("Safari 音声ストリームが停止しました: \(error.localizedDescription)")
    }

    enum CaptureError: LocalizedError {
        case permissionDenied(String)
        case noDisplay
        case safariNotRunning

        var errorDescription: String? {
            switch self {
            case .permissionDenied(let msg):
                return msg
            case .noDisplay:
                return "ディスプレイが見つかりませんでした。"
            case .safariNotRunning:
                return "Safari が起動していません。Safari で Google Meet を開いてから再試行してください。"
            }
        }
    }
}
