import AVFoundation
import Foundation

/// Plays a 1 kHz test tone through `afplay`. It runs as a separate process so that the capture's
/// `excludesCurrentProcessAudio` does not filter it out.
enum TestTonePlayer {
    static let duration: Double = 2.0
    private static let amplitude: Float = 0.25 // about -12 dBFS
    private static let afplayPath = "/usr/bin/afplay"

    /// Writes the tone to the user's temporary directory (once) and returns its URL.
    static func toneFileURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetRecorder-test-tone-1khz.caf")
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        try writeTone(to: url)
        return url
    }

    static func writeTone(to url: URL) throws {
        let frames = Int(CanonicalAudio.sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: CanonicalAudio.format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else {
            throw TestToneError.bufferAllocationFailed
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        let fade = Int(CanonicalAudio.sampleRate * 0.01) // 10 ms fade to avoid clicks
        for i in 0..<frames {
            let envelope = Float(min(1, Double(min(i, frames - 1 - i)) / Double(fade)))
            let phase = 2 * Double.pi * ToneDetector.defaultFrequency * Double(i) / CanonicalAudio.sampleRate
            let value = amplitude * envelope * Float(sin(phase))
            channels[0][i] = value
            channels[1][i] = value
        }
        // Write to a temporary name and move, so a half-written file is never reused.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).caf")
        do {
            try writeFile(buffer, to: temporary)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: temporary, to: url)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func writeFile(_ buffer: AVAudioPCMBuffer, to url: URL) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: RecordingFinalizer.intermediateSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }

    /// Starts playback and returns the running process.
    static func play() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: afplayPath)
        process.arguments = [try toneFileURL().path]
        try process.run()
        return process
    }

    enum TestToneError: LocalizedError {
        case bufferAllocationFailed

        var errorDescription: String? {
            switch self {
            case .bufferAllocationFailed:
                return "テスト音のバッファを確保できませんでした。"
            }
        }
    }
}
