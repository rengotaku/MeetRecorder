import AVFoundation
import Foundation

struct RecordingOutput: Sendable {
    /// Folder holding every file of one recording (`meet_<timestamp>/`).
    let folderURL: URL
    let mixedURL: URL
    let safariURL: URL?
    let micURL: URL?
}

/// Mixes Safari and microphone ring buffers on a monotonic wall-clock schedule and writes 16-bit PCM CAF files.
/// The CAF files are encoded to M4A by RecordingFinalizer after recording stops.
final class AudioMixerRecorder {
    private let safariBuffer: StereoRingBuffer
    private let micBuffer: StereoRingBuffer
    private let queue = DispatchQueue(label: "com.takuyakishira.MeetRecorder.mixer", qos: .userInteractive)

    private var timer: DispatchSourceTimer?
    private var mixedFile: AVAudioFile?
    private var safariFile: AVAudioFile?
    private var micFile: AVAudioFile?
    private var currentOutput: RecordingOutput?

    private var startUptimeNs: UInt64 = 0
    private var writtenFrames: Int = 0
    private var safariGain: Float = 1.0
    private var micGain: Float = 1.0

    var onError: ((String) -> Void)?

    init(safariBuffer: StereoRingBuffer, micBuffer: StereoRingBuffer) {
        self.safariBuffer = safariBuffer
        self.micBuffer = micBuffer
    }

    func updateGains(safari: Float, mic: Float) {
        queue.async {
            self.safariGain = safari
            self.micGain = mic
        }
    }

    /// Intermediate (CAF) file URLs for one recording folder: `mixed`, plus `remote` and `mic` when saving separate tracks.
    static func outputLayout(folder: URL, saveSeparateTracks: Bool) -> RecordingOutput {
        let ext = RecordingFinalizer.intermediateExtension
        return RecordingOutput(
            folderURL: folder,
            mixedURL: folder.appendingPathComponent("mixed.\(ext)"),
            safariURL: saveSeparateTracks ? folder.appendingPathComponent("remote.\(ext)") : nil,
            micURL: saveSeparateTracks ? folder.appendingPathComponent("mic.\(ext)") : nil
        )
    }

    /// Starts recording and returns the CAF URLs being written.
    func startRecording(in directory: URL, saveSeparateTracks: Bool) throws -> RecordingOutput {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = formatter.string(from: Date())

        let folderURL = try Self.createRecordingFolder("meet_\(timestamp)", in: directory)
        let output = Self.outputLayout(folder: folderURL, saveSeparateTracks: saveSeparateTracks)
        let mixedURL = output.mixedURL
        let safariURL = output.safariURL
        let micURL = output.micURL

        let settings = RecordingFinalizer.intermediateSettings

        let newMixed = try AVAudioFile(
            forWriting: mixedURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let newSafari = try safariURL.map {
            try AVAudioFile(forWriting: $0, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        let newMic = try micURL.map {
            try AVAudioFile(forWriting: $0, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }

        queue.sync {
            self.safariBuffer.reset()
            self.micBuffer.reset()
            self.mixedFile = newMixed
            self.safariFile = newSafari
            self.micFile = newMic
            self.currentOutput = output
            self.startUptimeNs = DispatchTime.now().uptimeNanoseconds
            self.writtenFrames = 0

            let newTimer = DispatchSource.makeTimerSource(queue: self.queue)
            newTimer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            newTimer.setEventHandler { [weak self] in
                self?.processTick()
            }
            self.timer = newTimer
            newTimer.resume()
        }

        return output
    }

    /// Stops recording, closes the CAF files and returns their URLs.
    func stopRecording() -> RecordingOutput? {
        queue.sync {
            timer?.cancel()
            timer = nil
            mixedFile = nil
            safariFile = nil
            micFile = nil
            let output = currentOutput
            currentOutput = nil
            return output
        }
    }

    private func processTick() {
        guard let mixedFile else { return }

        let elapsedNs = DispatchTime.now().uptimeNanoseconds - startUptimeNs
        let targetFrames = Int(Double(elapsedNs) / 1_000_000_000.0 * CanonicalAudio.sampleRate)
        let neededFrames = targetFrames - writtenFrames
        guard neededFrames >= 240 else { return }

        // Cap chunk size to prevent huge allocations if thread stalled briefly
        let frameCount = min(neededFrames, 4800)
        guard let safariBuf = makeBuffer(frameCount: frameCount),
              let micBuf = makeBuffer(frameCount: frameCount),
              let mixedBuf = makeBuffer(frameCount: frameCount),
              let sCh = safariBuf.floatChannelData,
              let mCh = micBuf.floatChannelData,
              let outCh = mixedBuf.floatChannelData else {
            return
        }

        safariBuffer.read(frameCount: frameCount, intoLeft: sCh[0], intoRight: sCh[1])
        micBuffer.read(frameCount: frameCount, intoLeft: mCh[0], intoRight: mCh[1])

        for ch in 0..<2 {
            let sPtr = sCh[ch]
            let mPtr = mCh[ch]
            let oPtr = outCh[ch]
            for i in 0..<frameCount {
                let s = sPtr[i] * safariGain
                let m = mPtr[i] * micGain
                sPtr[i] = max(-1.0, min(1.0, s))
                mPtr[i] = max(-1.0, min(1.0, m))
                oPtr[i] = SoftClipper.apply(s + m)
            }
        }

        do {
            try mixedFile.write(from: mixedBuf)
            try safariFile?.write(from: safariBuf)
            try micFile?.write(from: micBuf)
            writtenFrames += frameCount
        } catch {
            onError?("音声ファイルの書き込みに失敗しました: \(error.localizedDescription)")
        }
    }

    /// Creates a new folder for a recording that started in the same second as an earlier one: `base`, `base-2`, `base-3`, ...
    /// `createDirectory` without intermediate directories fails if the folder exists, so an existing folder is never reused.
    static func createRecordingFolder(_ base: String, in directory: URL) throws -> URL {
        let fileManager = FileManager.default
        var index = 1
        while true {
            let name = index == 1 ? base : "\(base)-\(index)"
            let url = directory.appendingPathComponent(name, isDirectory: true)
            if fileManager.fileExists(atPath: url.path) {
                index += 1
                continue
            }
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
    }

    private func makeBuffer(frameCount: Int) -> AVAudioPCMBuffer? {
        guard let buf = AVAudioPCMBuffer(
            pcmFormat: CanonicalAudio.format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(frameCount)
        return buf
    }
}
