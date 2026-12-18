import AVFoundation
import Foundation

/// 変換をやめる指示を、画面側（メインスレッド）から変換中のスレッドへ渡す。
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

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
        /// 途中で変換をやめたか。やめた時点で変換し終えていないファイルは CAF のまま残る。
        var cancelled = false
    }

    /// Encodes every CAF in `recording` to M4A and removes the CAF on success.
    /// `isCancelled` is polled about once per second of audio; once it returns true, the file being
    /// encoded and every file not yet encoded are left as CAF.
    static func finalize(_ recording: RecordingOutput, isCancelled: () -> Bool = { false }) -> Result {
        var failures: [String] = []
        var cancelled = false

        func finalizeOne(_ source: URL) -> URL {
            if cancelled || isCancelled() {
                cancelled = true
                return source
            }
            let destination = source.deletingPathExtension().appendingPathExtension(finalExtension)
            do {
                return try convertToM4A(source: source, destination: destination, isCancelled: isCancelled)
            } catch FinalizerError.cancelled {
                cancelled = true
                return source
            } catch {
                failures.append("\(source.lastPathComponent) の m4a 変換に失敗しました（CAF のまま残しています）: \(error.localizedDescription)")
                return source
            }
        }

        let output = RecordingOutput(
            folderURL: recording.folderURL,
            mixedURL: finalizeOne(recording.mixedURL),
            safariURL: recording.safariURL.map(finalizeOne),
            micURL: recording.micURL.map(finalizeOne)
        )
        return Result(output: output, failures: failures, cancelled: cancelled)
    }

    /// Encodes `source` to a temporary file next to it, then moves it to `destination`
    /// (or a numbered name if that already exists) without overwriting anything.
    /// Returns the URL actually written. The source is removed only after the move succeeds.
    @discardableResult
    static func convertToM4A(source: URL, destination: URL, isCancelled: () -> Bool = { false }) throws -> URL {
        let fileManager = FileManager.default
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial.\(finalExtension)")
        do {
            try encode(source: source, destination: temporary, isCancelled: isCancelled)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }

        let finalURL = availableURL(for: destination)
        do {
            // moveItem fails instead of overwriting when finalURL already exists.
            try fileManager.moveItem(at: temporary, to: finalURL)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        try fileManager.removeItem(at: source)
        return finalURL
    }

    /// Returns `url` if nothing exists there, otherwise `name_2.ext`, `name_3.ext`, ...
    static func availableURL(for url: URL) -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var index = 2
        while true {
            let candidate = directory.appendingPathComponent("\(base)_\(index)").appendingPathExtension(ext)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    /// Kept as a separate function so both AVAudioFile objects are released (and the M4A is
    /// finalized) before the caller removes the source.
    private static func encode(source: URL, destination: URL, isCancelled: () -> Bool) throws {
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
            if isCancelled() { throw FinalizerError.cancelled }
            try input.read(into: buffer, frameCount: chunkFrames)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
    }

    enum FinalizerError: LocalizedError {
        case bufferAllocationFailed
        case cancelled

        var errorDescription: String? {
            switch self {
            case .bufferAllocationFailed:
                return "変換用のバッファを確保できませんでした。"
            case .cancelled:
                return "変換をやめました。"
            }
        }
    }
}
