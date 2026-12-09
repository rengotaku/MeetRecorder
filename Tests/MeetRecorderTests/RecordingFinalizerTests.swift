import AVFoundation
import Foundation
import Testing
@testable import MeetRecorder

struct RecordingFinalizerTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetRecorderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sineBuffer(frames: Int) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: CanonicalAudio.format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = try #require(buffer.floatChannelData)
        for i in 0..<frames {
            let v = 0.5 * sinf(2 * .pi * 440 * Float(i) / Float(CanonicalAudio.sampleRate))
            channels[0][i] = v
            channels[1][i] = v
        }
        return buffer
    }

    private func writeCAF(to url: URL, frames: Int) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: RecordingFinalizer.intermediateSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: sineBuffer(frames: frames))
    }

    @Test func convertsCAFToM4AAndRemovesSource() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let caf = dir.appendingPathComponent("meet_test_mixed.caf")
        try writeCAF(to: caf, frames: 48_000 * 2)

        let result = RecordingFinalizer.finalize(RecordingOutput(mixedURL: caf, safariURL: nil, micURL: nil))

        #expect(result.failures.isEmpty)
        #expect(result.output.mixedURL.pathExtension == "m4a")
        #expect(!FileManager.default.fileExists(atPath: caf.path))
        let m4a = try AVAudioFile(forReading: result.output.mixedURL)
        // AAC adds priming/padding frames, so allow a small difference.
        #expect(abs(Int(m4a.length) - 48_000 * 2) < 4096)
    }

    @Test func keepsCAFWhenConversionFails() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let broken = dir.appendingPathComponent("meet_test_mixed.caf")
        try Data("not audio".utf8).write(to: broken)

        let result = RecordingFinalizer.finalize(RecordingOutput(mixedURL: broken, safariURL: nil, micURL: nil))

        #expect(result.failures.count == 1)
        #expect(result.output.mixedURL == broken)
        #expect(FileManager.default.fileExists(atPath: broken.path))
        #expect(!FileManager.default.fileExists(atPath: broken.deletingPathExtension().appendingPathExtension("m4a").path))
    }

    @Test func doesNotOverwriteExistingM4A() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let caf = dir.appendingPathComponent("meet_test_mixed.caf")
        let existing = dir.appendingPathComponent("meet_test_mixed.m4a")
        let earlier = Data("earlier recording".utf8)
        try earlier.write(to: existing)
        try writeCAF(to: caf, frames: 48_000)

        let result = RecordingFinalizer.finalize(RecordingOutput(mixedURL: caf, safariURL: nil, micURL: nil))

        #expect(result.failures.isEmpty)
        #expect(result.output.mixedURL.lastPathComponent == "meet_test_mixed_2.m4a")
        #expect(try Data(contentsOf: existing) == earlier)
    }

    @Test func failedConversionKeepsExistingM4A() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let broken = dir.appendingPathComponent("meet_test_mixed.caf")
        let existing = dir.appendingPathComponent("meet_test_mixed.m4a")
        let earlier = Data("earlier recording".utf8)
        try earlier.write(to: existing)
        try Data("not audio".utf8).write(to: broken)

        let result = RecordingFinalizer.finalize(RecordingOutput(mixedURL: broken, safariURL: nil, micURL: nil))

        #expect(result.failures.count == 1)
        #expect(try Data(contentsOf: existing) == earlier)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("partial") }
        #expect(leftovers.isEmpty)
    }

    @Test func recordingBaseNameSkipsExistingFiles() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AudioMixerRecorder.unusedBaseName("meet_x", in: dir) == "meet_x")
        try Data().write(to: dir.appendingPathComponent("meet_x_mixed.caf"))
        #expect(AudioMixerRecorder.unusedBaseName("meet_x", in: dir) == "meet_x-2")
        try Data().write(to: dir.appendingPathComponent("meet_x-2_mic.m4a"))
        #expect(AudioMixerRecorder.unusedBaseName("meet_x", in: dir) == "meet_x-3")
    }

    /// Simulates a crash: the CAF is copied while its writer is still open (never finalized).
    @Test func unfinalizedCAFIsStillReadable() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let caf = dir.appendingPathComponent("open.caf")
        let snapshot = dir.appendingPathComponent("snapshot.caf")

        let file = try AVAudioFile(
            forWriting: caf,
            settings: RecordingFinalizer.intermediateSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        for _ in 0..<5 {
            try file.write(from: sineBuffer(frames: 48_000))
        }
        try FileManager.default.copyItem(at: caf, to: snapshot)
        withExtendedLifetime(file) {}

        let reopened = try AVAudioFile(forReading: snapshot)
        #expect(reopened.length > 48_000 * 4)
    }
}
