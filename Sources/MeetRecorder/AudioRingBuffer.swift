import AVFoundation
import CoreMedia
import Foundation

/// Canonical audio format used internally by the mixer and recorder (48 kHz, stereo, non-interleaved Float32).
enum CanonicalAudio {
    static let sampleRate: Double = 48_000
    static let channelCount: AVAudioChannelCount = 2

    static let format: AVAudioFormat = {
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        ) else {
            fatalError("Failed to create canonical 48kHz stereo Float32 AVAudioFormat")
        }
        return fmt
    }()
}

/// Thread-safe circular buffer for 48 kHz stereo Float32 audio with level metering.
final class StereoRingBuffer {
    private let capacity: Int
    private var leftBuffer: [Float]
    private var rightBuffer: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var availableFrames = 0
    private let lock = NSLock()
    private var smoothedLevel: Float = 0

    /// Maximum buffered frames before older audio is discarded to keep streams aligned.
    private let maxLatencyFrames: Int

    init(capacityFrames: Int = 48_000 * 2, maxLatencyFrames: Int = 24_000) {
        self.capacity = max(capacityFrames, 4096)
        self.maxLatencyFrames = min(maxLatencyFrames, self.capacity)
        self.leftBuffer = [Float](repeating: 0, count: self.capacity)
        self.rightBuffer = [Float](repeating: 0, count: self.capacity)
    }

    /// Appends stereo frames and updates the smoothed RMS level meter.
    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }

        var sumSquares: Float = 0
        for i in 0..<frameCount {
            let l = left[i]
            let r = right[i]
            sumSquares += 0.5 * (l * l + r * r)
        }
        let rms = sqrtf(sumSquares / Float(frameCount))
        // Convert RMS to a perceptually useful 0...1 range (-50 dB floor)
        let db = 20 * log10f(max(rms, 1e-5))
        let normalized = max(0, min(1, (db + 50) / 50))

        lock.lock()
        defer { lock.unlock() }

        smoothedLevel = smoothedLevel * 0.55 + normalized * 0.45

        let framesToWrite = min(frameCount, capacity)
        let startOffset = frameCount - framesToWrite

        // Drop oldest frames if writing would exceed maxLatencyFrames
        let overflow = (availableFrames + framesToWrite) - maxLatencyFrames
        if overflow > 0 {
            let drop = min(overflow, availableFrames)
            readIndex = (readIndex + drop) % capacity
            availableFrames -= drop
        }

        for i in 0..<framesToWrite {
            leftBuffer[writeIndex] = left[startOffset + i]
            rightBuffer[writeIndex] = right[startOffset + i]
            writeIndex = (writeIndex + 1) % capacity
        }
        availableFrames += framesToWrite
    }

    /// Appends frames from a canonical 48 kHz stereo non-interleaved Float32 AVAudioPCMBuffer.
    func write(canonicalBuffer buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channelData = buffer.floatChannelData else { return }
        let left = channelData[0]
        let right = buffer.format.channelCount > 1 ? channelData[1] : channelData[0]
        write(left: left, right: right, frameCount: count)
    }

    /// Reads exactly `frameCount` frames, padding with silence when fewer frames are buffered.
    func read(frameCount: Int, intoLeft: UnsafeMutablePointer<Float>, intoRight: UnsafeMutablePointer<Float>) {
        guard frameCount > 0 else { return }

        lock.lock()
        let toCopy = min(frameCount, availableFrames)
        for i in 0..<toCopy {
            intoLeft[i] = leftBuffer[readIndex]
            intoRight[i] = rightBuffer[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        availableFrames -= toCopy
        // Decay meter smoothly when no new audio is arriving
        if toCopy == 0 {
            smoothedLevel *= 0.85
        }
        lock.unlock()

        if toCopy < frameCount {
            for i in toCopy..<frameCount {
                intoLeft[i] = 0
                intoRight[i] = 0
            }
        }
    }

    func currentLevel() -> Float {
        lock.lock()
        let level = smoothedLevel
        lock.unlock()
        return level
    }

    func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        availableFrames = 0
        smoothedLevel = 0
        lock.unlock()
    }
}

/// Converts arbitrary PCM buffers or CMSampleBuffers into CanonicalAudio.format (48 kHz stereo Float32).
final class CanonicalAudioConverter {
    private var cachedInputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    func convert(sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let sourceFormat = AVAudioFormat(streamDescription: asbd) else {
            return nil
        }

        guard let sourceBuffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(numSamples)
        ) else {
            return nil
        }
        sourceBuffer.frameLength = AVAudioFrameCount(numSamples)

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numSamples),
            into: sourceBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }

        return convert(pcmBuffer: sourceBuffer)
    }

    func convert(pcmBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard pcmBuffer.frameLength > 0 else { return nil }
        let inputFormat = pcmBuffer.format

        // Fast path when buffer is already 48 kHz non-interleaved Float32 (1 or 2 channels)
        if inputFormat.sampleRate == CanonicalAudio.sampleRate,
           inputFormat.commonFormat == .pcmFormatFloat32,
           !inputFormat.isInterleaved,
           inputFormat.channelCount >= 1 {
            return pcmBuffer
        }

        if cachedInputFormat != inputFormat || converter == nil {
            cachedInputFormat = inputFormat
            converter = AVAudioConverter(from: inputFormat, to: CanonicalAudio.format)
        }

        guard let converter = converter else { return nil }

        let ratio = CanonicalAudio.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(ceil(Double(pcmBuffer.frameLength) * ratio)) + 16
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: CanonicalAudio.format,
            frameCapacity: outputCapacity
        ) else {
            return nil
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return pcmBuffer
        }

        guard conversionError == nil,
              status == .haveData || status == .inputRanDry,
              outputBuffer.frameLength > 0 else {
            return nil
        }

        return outputBuffer
    }
}
