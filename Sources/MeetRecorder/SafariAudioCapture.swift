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
    /// Bumped by every start/stop. A start whose generation is no longer current gives up its stream,
    /// so a slow, superseded start cannot replace the stream of a newer one.
    private var generation = 0
    /// The active stream. Guarded by a lock because the delegate and outputs read it on SCStream's queues.
    private var stream: SCStream? {
        streamLock.lock()
        defer { streamLock.unlock() }
        return _stream
    }

    private func beginGeneration() -> Int {
        streamLock.lock()
        defer { streamLock.unlock() }
        generation += 1
        return generation
    }

    private func adopt(_ newStream: SCStream, generation expected: Int) -> Bool {
        streamLock.lock()
        defer { streamLock.unlock() }
        guard generation == expected else { return false }
        _stream = newStream
        return true
    }

    private func takeStream() -> SCStream? {
        streamLock.lock()
        defer { streamLock.unlock() }
        let existing = _stream
        _stream = nil
        return existing
    }
    private let audioQueue = DispatchQueue(label: "com.takuyakishira.MeetRecorder.safariAudio", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "com.takuyakishira.MeetRecorder.safariVideo", qos: .background)
    private let converter = CanonicalAudioConverter()
    private let ringBuffer: StereoRingBuffer
    private let detectorLock = NSLock()
    private var toneDetector: ToneDetector?

    var onStatusChange: ((String) -> Void)?
    /// Called when the active stream stops on its own, with the original error (e.g. SCStreamErrorDomain).
    var onError: ((Error) -> Void)?

    init(ringBuffer: StereoRingBuffer) {
        self.ringBuffer = ringBuffer
        super.init()
    }

    /// Throws `CancellationError` when a newer `start` or a `stop` happened while this one was starting.
    func start(scope: SafariCaptureScope) async throws {
        let myGeneration = beginGeneration()
        await stopStream()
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
        guard adopt(newStream, generation: myGeneration) else {
            try? await newStream.stopCapture()
            throw CancellationError()
        }

        let targetLabel = scope == .safariOnly ? "Safari（Google Meet）" : "システム全体"
        onStatusChange?("\(targetLabel) の音声を監視中")
    }

    func stop() async {
        _ = beginGeneration()
        await stopStream()
    }

    private func stopStream() async {
        guard let existing = takeStream() else { return }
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
        // Drop samples from a stream that was replaced or stopped.
        guard type == .audio, sampleBuffer.isValid, stream === self.stream else { return }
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
        onError?(error)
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
