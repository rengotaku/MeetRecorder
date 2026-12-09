import AVFoundation
import Foundation

/// Detects a sustained sine tone at a fixed frequency in 48 kHz audio using the Goertzel algorithm.
///
/// Audio is analysed in blocks of `blockSize` frames. A block "hits" when the tone carries most of
/// the block's energy and the block is louder than `minimumRMS`. The tone counts as detected after
/// `requiredConsecutiveBlocks` hits in a row, so speech or music in the same stream does not pass.
/// Thread-safe: `feed` is called from the capture queue, `isDetected` from the main actor.
final class ToneDetector {
    static let defaultFrequency: Double = 1_000

    private let blockSize: Int
    private let coefficient: Float
    private let minimumRMS: Float
    private let minimumToneRatio: Float
    private let requiredConsecutiveBlocks: Int

    private let lock = NSLock()
    private var pending: [Float] = []
    private var consecutiveHits = 0
    private var detected = false

    /// - Parameters:
    ///   - blockSize: 960 frames = 20 ms at 48 kHz, which holds exactly 20 cycles of 1 kHz.
    ///   - minimumRMS: about -46 dBFS.
    ///   - minimumToneRatio: share of the block's energy that must be at `frequency` (1.0 = pure tone).
    ///   - requiredConsecutiveBlocks: 5 blocks = 100 ms.
    init(
        frequency: Double = defaultFrequency,
        sampleRate: Double = CanonicalAudio.sampleRate,
        blockSize: Int = 960,
        minimumRMS: Float = 0.005,
        minimumToneRatio: Float = 0.5,
        requiredConsecutiveBlocks: Int = 5
    ) {
        self.blockSize = blockSize
        let k = (Double(blockSize) * frequency / sampleRate).rounded()
        self.coefficient = Float(2 * cos(2 * Double.pi * k / Double(blockSize)))
        self.minimumRMS = minimumRMS
        self.minimumToneRatio = minimumToneRatio
        self.requiredConsecutiveBlocks = requiredConsecutiveBlocks
        pending.reserveCapacity(blockSize * 2)
    }

    var isDetected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return detected
    }

    /// Feeds a canonical (48 kHz, non-interleaved Float32) buffer; channels are averaged.
    func feed(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channels = buffer.floatChannelData else { return }
        let channelCount = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: count)
        for ch in 0..<channelCount {
            let data = channels[ch]
            for i in 0..<count {
                mono[i] += data[i]
            }
        }
        if channelCount > 1 {
            let scale = 1 / Float(channelCount)
            for i in 0..<count {
                mono[i] *= scale
            }
        }
        feed(samples: mono)
    }

    func feed(samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        guard !detected else { return }

        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= blockSize {
            let hit = pending.withUnsafeBufferPointer { analyse(UnsafeBufferPointer(rebasing: $0[offset..<offset + blockSize])) }
            offset += blockSize
            consecutiveHits = hit ? consecutiveHits + 1 : 0
            if consecutiveHits >= requiredConsecutiveBlocks {
                detected = true
                pending.removeAll()
                return
            }
        }
        pending.removeFirst(offset)
    }

    private func analyse(_ block: UnsafeBufferPointer<Float>) -> Bool {
        var s1: Float = 0
        var s2: Float = 0
        var energy: Float = 0
        for x in block {
            let s0 = x + coefficient * s1 - s2
            s2 = s1
            s1 = s0
            energy += x * x
        }
        let n = Float(block.count)
        let rms = sqrtf(energy / n)
        guard rms >= minimumRMS else { return false }
        let tonePower = s1 * s1 + s2 * s2 - coefficient * s1 * s2
        // A pure sine on the bin gives tonePower == energy * n / 2, so the ratio is ~1.
        let ratio = tonePower / (energy * n / 2)
        return ratio >= minimumToneRatio
    }
}
