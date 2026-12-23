import CoreMedia
import Foundation
import Testing
@testable import ScreenRecorder

/// These run the real ffmpeg.
@MainActor
final class RecordingTests {
    private let root: URL
    private let recording: SavedRecording
    private var destination: URL { root.appendingPathComponent("result.mp4") }
    private var video: URL { SavedRecording.videoTrack(in: recording.folder) }
    private var audio: URL { SavedRecording.audioTrack(in: recording.folder) }
    private var originalsExist: Bool { FileManager.default.fileExists(atPath: video.path) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenRecorderTests-\(UUID())")
        let folder = root.appendingPathComponent("recording")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        recording = SavedRecording(folder: folder, date: Date())
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeVideo(seconds: Int = 12) async throws {
        try await FFmpeg.run("ffmpeg", [
            "-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=15:d=\(seconds)"
        ] + FFmpeg.x264Arguments + ["-cluster_time_limit", "1000", "-f", "matroska", video.path])
    }

    private func makeAudio(seconds: Int = 12) async throws {
        try await FFmpeg.run("ffmpeg", [
            "-y", "-f", "lavfi", "-i", "sine=r=48000:d=\(seconds)", "-ac", "2", "-c:a", "aac",
            "-cluster_time_limit", "1000", "-f", "matroska", audio.path
        ])
    }

    /// Overwrites a stretch in the middle, as a failing disk would.
    private func damage(_ file: URL) throws {
        var data = try Data(contentsOf: file)
        let range = data.count * 3 / 10..<data.count * 8 / 10
        data.replaceSubrange(range, with: Data(repeating: 0, count: range.count))
        try data.write(to: file)
    }

    private func isPartial(_ result: SavedRecording.SaveResult) -> Bool {
        if case .partial = result { true } else { false }
    }

    // MARK: - Saving

    @Test func deletesTheOriginalsAfterACompleteSave() async throws {
        try await makeVideo()
        try await makeAudio()
        #expect(try await recording.save(to: destination) == .complete)
        #expect(!originalsExist)
        #expect(try await TrackContents.read(destination, stream: "v:0").packets == 180)
    }

    @Test func keepsTheOriginalsOfADamagedPicture() async throws {
        try await makeVideo()
        try await makeAudio()
        try damage(video)
        #expect(isPartial(try await recording.save(to: destination)))
        #expect(originalsExist)
    }

    @Test func keepsTheOriginalsOfDamagedSound() async throws {
        try await makeVideo()
        try await makeAudio()
        try damage(audio)
        #expect(isPartial(try await recording.save(to: destination)))
        #expect(originalsExist)
    }

    @Test func savesThePictureWithoutUnreadableSound() async throws {
        try await makeVideo()
        FileManager.default.createFile(atPath: audio.path, contents: nil)
        #expect(isPartial(try await recording.save(to: destination)))
        #expect(try await TrackContents.read(destination, stream: "v:0").packets == 180)
        #expect(originalsExist)
    }

    @Test func aFailedSaveLeavesTheExistingFileAlone() throws {
        let missing = root.appendingPathComponent("missing.mp4")
        try "old".write(to: destination, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try SavedRecording.place(missing, at: self.destination) }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")

        // The final step fails as well: a file can't replace a folder.
        let folder = root.appendingPathComponent("folder.mp4")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try SavedRecording.place(self.destination, at: folder) }
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!left.contains { $0.hasSuffix(".partial") })
    }

    @Test func replacesAnExistingFile() throws {
        let new = root.appendingPathComponent("new.mp4")
        try "old".write(to: destination, atomically: true, encoding: .utf8)
        try "new".write(to: new, atomically: true, encoding: .utf8)
        try SavedRecording.place(new, at: destination)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
    }

    // MARK: - Tracks

    @Test func recognizesARecordingWithoutContent() async throws {
        let encoder = try AudioTrack(output: audio)
        try encoder.finish()
        let picture = try VideoTrack(size: CGSize(width: 320, height: 180), frameRate: 15, output: video)
        try? picture.finish()
        #expect(await !recording.hasContent())

        try await makeVideo(seconds: 1)
        #expect(await recording.hasContent())
    }

    @Test func bothTracksEndTogetherWhenStoppingIsSlow() async throws {
        let video = try VideoTrack(size: CGSize(width: 320, height: 180), frameRate: 15, output: video)
        let audio = try AudioTrack(output: audio)
        video.onFirstFrame = { audio.start(at: $0) }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        let picture = try #require(buffer)
        video.queue.sync { video.add(picture) }

        try await Task.sleep(for: .seconds(1))
        let end = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        video.end(at: end)
        audio.end(at: end)
        try await Task.sleep(for: .milliseconds(500))
        try video.finish()
        try audio.finish()

        let pictureLength = try await TrackContents.read(self.video).duration
        let soundLength = try await TrackContents.read(self.audio).duration
        #expect(abs(pictureLength - soundLength) < 0.12)
        #expect(pictureLength < 1.3)
    }

    @Test func releasingAnEncoderEndsItsProcess() async throws {
        var encoder: TrackEncoder? = try TrackEncoder(
            inputArguments: ["-f", "s16le", "-ar", "48000", "-ac", "2"], outputArguments: ["-c:a", "aac"], output: audio
        )
        let process = try #require(encoder?.processID)
        #expect(kill(process, 0) == 0)
        encoder = nil
        for _ in 0..<50 where kill(process, 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(kill(process, 0) != 0)
    }

    @Test func limitsTheShortSideAndNeverEnlarges() {
        #expect(VideoTrack.outputSize(for: CGSize(width: 2880, height: 1800), quality: .high) == CGSize(width: 1152, height: 720))
        #expect(VideoTrack.outputSize(for: CGSize(width: 1080, height: 1920), quality: .tiny) == CGSize(width: 240, height: 426))
        #expect(VideoTrack.outputSize(for: CGSize(width: 800, height: 600), quality: .veryHigh) == CGSize(width: 800, height: 600))
    }
}
