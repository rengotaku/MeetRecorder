import AVFoundation
import Foundation

/// Recording is written to 16-bit PCM CAF first, so an interrupted session (crash, force quit)
/// still leaves a readable file. After recording stops, each CAF is encoded to AAC M4A.
enum RecordingFinalizer {
    static let intermediateExtension = "caf"
    static let finalExtension = "m4a"

    static var intermediateSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: CanonicalAudio.sampleRate,
            AVNumberOfChannelsKey: Int(CanonicalAudio.channelCount),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    struct Result: Sendable {
        /// URLs that exist after finalization: M4A when encoding succeeded, CAF when it failed.
        let output: RecordingOutput
        let failures: [String]
    }

    /// Encodes every CAF in `recording` to M4A and removes the CAF on success.
    static func finalize(_ recording: RecordingOutput) -> Result {
        var failures: [String] = []

        func finalizeOne(_ source: URL) -> URL {
            let destination = source.deletingPathExtension().appendingPathExtension(finalExtension)
            do {
                try convertToM4A(source: source, destination: destination)
                return destination
            } catch {
                failures.append("\(source.lastPathComponent) の m4a 変換に失敗しました（CAF のまま残しています）: \(error.localizedDescription)")
                return source
            }
        }

        let output = RecordingOutput(
            mixedURL: finalizeOne(recording.mixedURL),
            safariURL: recording.safariURL.map(finalizeOne),
            micURL: recording.micURL.map(finalizeOne)
        )
        return Result(output: output, failures: failures)
    }

    static func convertToM4A(source: URL, destination: URL) throws {
        do {
            try encode(source: source, destination: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        try FileManager.default.removeItem(at: source)
    }

    /// Kept as a separate function so both AVAudioFile objects are released (and the M4A is
    /// finalized) before the caller removes the source.
    private static func encode(source: URL, destination: URL) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderBitRateKey: 192_000
        ]
        let output = try AVAudioFile(
            forWriting: destination,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        let chunkFrames: AVAudioFrameCount = 48_000
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw FinalizerError.bufferAllocationFailed
        }
        while input.framePosition < input.length {
            try input.read(into: buffer, frameCount: chunkFrames)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
    }

    enum FinalizerError: LocalizedError {
        case bufferAllocationFailed

        var errorDescription: String? {
            switch self {
            case .bufferAllocationFailed:
                return "変換用のバッファを確保できませんでした。"
            }
        }
    }
}
