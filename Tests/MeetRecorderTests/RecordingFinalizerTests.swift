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

        let result = RecordingFinalizer.finalize(RecordingOutput(folderURL: dir, mixedURL: caf, safariURL: nil, micURL: nil))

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

        let result = RecordingFinalizer.finalize(RecordingOutput(folderURL: dir, mixedURL: broken, safariURL: nil, micURL: nil))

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

        let result = RecordingFinalizer.finalize(RecordingOutput(folderURL: dir, mixedURL: caf, safariURL: nil, micURL: nil))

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

        let result = RecordingFinalizer.finalize(RecordingOutput(folderURL: dir, mixedURL: broken, safariURL: nil, micURL: nil))

        #expect(result.failures.count == 1)
        #expect(try Data(contentsOf: existing) == earlier)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("partial") }
        #expect(leftovers.isEmpty)
    }

    @Test func recordingFolderSkipsExistingFolders() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try AudioMixerRecorder.createRecordingFolder("meet_x", in: dir)
        #expect(first.lastPathComponent == "meet_x")
        let marker = first.appendingPathComponent("mixed.m4a")
        try Data([1]).write(to: marker)
        let second = try AudioMixerRecorder.createRecordingFolder("meet_x", in: dir)
        #expect(second.lastPathComponent == "meet_x-2")
        let third = try AudioMixerRecorder.createRecordingFolder("meet_x", in: dir)
        #expect(third.lastPathComponent == "meet_x-3")
        #expect(try Data(contentsOf: marker) == Data([1]))
    }

    @Test func recordingLayoutNamesFilesInsideFolder() {
        let folder = URL(fileURLWithPath: "/tmp/meet_x", isDirectory: true)
        let full = AudioMixerRecorder.outputLayout(folder: folder, saveSeparateTracks: true)
        #expect(full.folderURL == folder)
        #expect(full.mixedURL.lastPathComponent == "mixed.caf")
        #expect(full.safariURL?.lastPathComponent == "remote.caf")
        #expect(full.micURL?.lastPathComponent == "mic.caf")
        #expect(full.mixedURL.deletingLastPathComponent().lastPathComponent == "meet_x")

        let mixedOnly = AudioMixerRecorder.outputLayout(folder: folder, saveSeparateTracks: false)
        #expect(mixedOnly.mixedURL.lastPathComponent == "mixed.caf")
        #expect(mixedOnly.safariURL == nil)
        #expect(mixedOnly.micURL == nil)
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

    @Test func cancelDuringEncodingKeepsCAFAndRemovesPartial() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let caf = dir.appendingPathComponent("meet_test_mixed.caf")
        try writeCAF(to: caf, frames: 48_000 * 5)

        // 2 回目の確認（1 秒分を書いたあと）でやめる
        var checks = 0
        let result = RecordingFinalizer.finalize(
            RecordingOutput(folderURL: dir, mixedURL: caf, safariURL: nil, micURL: nil),
            isCancelled: { checks += 1; return checks >= 2 }
        )

        #expect(result.cancelled)
        #expect(result.failures.isEmpty)
        #expect(result.output.mixedURL == caf)
        #expect(try AVAudioFile(forReading: caf).length == 48_000 * 5)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(leftovers == ["meet_test_mixed.caf"])
    }

    @Test func cancelKeepsAlreadyEncodedFilesAndSkipsTheRest() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mixed = dir.appendingPathComponent("meet_test_mixed.caf")
        let remote = dir.appendingPathComponent("meet_test_remote.caf")
        let mic = dir.appendingPathComponent("meet_test_mic.caf")
        for url in [mixed, remote, mic] {
            try writeCAF(to: url, frames: 48_000)
        }

        // mixed の変換が終わった（m4a ができた）時点でやめる
        let mixedM4A = mixed.deletingPathExtension().appendingPathExtension("m4a")
        let result = RecordingFinalizer.finalize(
            RecordingOutput(folderURL: dir, mixedURL: mixed, safariURL: remote, micURL: mic),
            isCancelled: { FileManager.default.fileExists(atPath: mixedM4A.path) }
        )

        #expect(result.cancelled)
        #expect(result.failures.isEmpty)
        #expect(result.output.mixedURL == mixedM4A)
        #expect(result.output.safariURL == remote)
        #expect(result.output.micURL == mic)
        #expect(!FileManager.default.fileExists(atPath: mixed.path))
        #expect(FileManager.default.fileExists(atPath: remote.path))
        #expect(FileManager.default.fileExists(atPath: mic.path))
    }

    @Test func notCancelledReportsCancelledFalse() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let caf = dir.appendingPathComponent("meet_test_mixed.caf")
        try writeCAF(to: caf, frames: 48_000)

        let result = RecordingFinalizer.finalize(RecordingOutput(folderURL: dir, mixedURL: caf, safariURL: nil, micURL: nil))

        #expect(!result.cancelled)
        #expect(result.output.mixedURL.pathExtension == "m4a")
    }

    @Test func cancellationFlagStartsUncancelled() {
        let flag = CancellationFlag()
        #expect(!flag.isCancelled)
        flag.cancel()
        #expect(flag.isCancelled)
    }
}
