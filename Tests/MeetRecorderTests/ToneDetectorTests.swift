import Foundation
import Testing
@testable import MeetRecorder

struct ToneDetectorTests {
    private let sampleRate = 48_000.0

    private func sine(_ frequency: Double, amplitude: Float, seconds: Double) -> [Float] {
        let count = Int(sampleRate * seconds)
        return (0..<count).map { i in
            amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / sampleRate))
        }
    }

    /// Deterministic pseudo-random noise in [-amplitude, amplitude].
    private func noise(amplitude: Float, seconds: Double) -> [Float] {
        var state: UInt32 = 12345
        return (0..<Int(sampleRate * seconds)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return amplitude * (Float(state) / Float(UInt32.max) * 2 - 1)
        }
    }

    /// Feeds in uneven chunks, like capture callbacks do.
    private func detect(_ samples: [Float]) -> Bool {
        let detector = ToneDetector()
        var index = 0
        let chunkSizes = [512, 1024, 333, 2048]
        var turn = 0
        while index < samples.count {
            let size = min(chunkSizes[turn % chunkSizes.count], samples.count - index)
            detector.feed(samples: Array(samples[index..<index + size]))
            index += size
            turn += 1
        }
        return detector.isDetected
    }

    @Test func detectsTestTone() {
        #expect(detect(sine(1_000, amplitude: 0.25, seconds: 0.5)))
    }

    @Test func detectsQuietTestTone() {
        // About -26 dBFS, e.g. with the system volume turned down.
        #expect(detect(sine(1_000, amplitude: 0.05, seconds: 0.5)))
    }

    @Test func detectsToneUnderModerateNoise() {
        let tone = sine(1_000, amplitude: 0.25, seconds: 0.5)
        let background = noise(amplitude: 0.1, seconds: 0.5)
        #expect(detect(zip(tone, background).map { $0 + $1 }))
    }

    @Test func ignoresOtherFrequencies() {
        #expect(!detect(sine(440, amplitude: 0.25, seconds: 1)))
        #expect(!detect(sine(1_500, amplitude: 0.25, seconds: 1)))
    }

    @Test func ignoresNoise() {
        #expect(!detect(noise(amplitude: 0.3, seconds: 1)))
    }

    @Test func ignoresSilenceAndVeryQuietTone() {
        #expect(!detect([Float](repeating: 0, count: 48_000)))
        // About -66 dBFS: below the level threshold.
        #expect(!detect(sine(1_000, amplitude: 0.0005, seconds: 1)))
    }

    @Test func ignoresTooShortBurst() {
        // 60 ms is shorter than the required 100 ms.
        #expect(!detect(sine(1_000, amplitude: 0.25, seconds: 0.06)))
    }

    @Test func testToneFileIsDetected() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetRecorderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.caf")

        try TestTonePlayer.writeTone(to: url)

        let file = try AVAudioFileReader.read(url)
        #expect(detect(file))
    }
}

import AVFoundation

private enum AVAudioFileReader {
    static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
