import ScreenCaptureKit

/// One recording in progress: screen and sound go in, two encoded tracks come out.
final class Recording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let folder: URL
    let microphone: Microphone
    /// Called at most once, on any queue, if the capture or the encoding breaks.
    var onFailure: (@Sendable (Error) -> Void)?

    /// Called on any queue when the system interrupts the capture (true) and when it resumes (false).
    var onInterruption: (@Sendable (Bool) -> Void)?

    private let video: VideoTrack
    private let audio: AudioTrack
    private let displayID: CGDirectDisplayID
    private let configuration = SCStreamConfiguration()
    private let lock = NSLock()
    private var stream: SCStream?
    private var stopping = false

    init(display: SCDisplay, settings: EncodeSettings, folder: URL) throws {
        self.folder = folder
        displayID = display.displayID
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let pixels = CGSize(
            width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
            height: filter.contentRect.height * CGFloat(filter.pointPixelScale)
        )
        let size = VideoTrack.outputSize(for: pixels, quality: settings.quality)
        video = try VideoTrack(
            size: size, frameRate: settings.frameRate.rawValue, output: SavedRecording.videoTrack(in: folder)
        )
        audio = try AudioTrack(output: SavedRecording.audioTrack(in: folder))
        microphone = Microphone(track: audio)
        super.init()

        configuration.width = Int(pixels.width)
        configuration.height = Int(pixels.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.frameRate.rawValue))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.itur_709
        configuration.queueDepth = 5
        configuration.showsCursor = true
        configuration.capturesAudio = true
        configuration.sampleRate = AudioTrack.sampleRate
        configuration.channelCount = 2

        video.onFirstFrame = { [audio] in audio.start(at: $0) }
        let fail: (Error) -> Void = { [weak self] in self?.onFailure?($0) }
        video.onFailure = fail
        audio.onFailure = fail
    }

    /// Also used to resume after an interruption: the tracks keep running on their own clock,
    /// repeating the last picture and filling with silence until the capture is back.
    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // If the recorded display was unplugged, another one is better than nothing.
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
        else { throw FFmpeg.Failure(errorDescription: "No display to record") }
        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: video.queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audio.queue)
        try await stream.startCapture()

        let stopped = lock.withLock {
            if !stopping { self.stream = stream }
            return stopping
        }
        if stopped { try? await stream.stopCapture() }
    }

    /// Returns once both tracks are completely encoded.
    func stop() async throws {
        let endTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let stream = lock.withLock {
            stopping = true
            defer { self.stream = nil }
            return self.stream
        }
        // Fails when the system already ended the capture, which is fine here.
        try? await stream?.stopCapture()
        microphone.stop()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { [video, audio] in
                let results = [Result { try video.finish(at: endTime) }, Result { try audio.finish(at: endTime) }]
                do {
                    for result in results { try result.get() }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func resume() async {
        onInterruption?(true)
        while !lock.withLock({ stopping }) {
            do {
                try await start()
                onInterruption?(false)
                return
            } catch {
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]]
            guard let status = attachments?.first?[.status] as? Int,
                  SCFrameStatus(rawValue: status) == .complete, let buffer = sample.imageBuffer else { return }
            video.add(buffer)
        case .audio:
            audio.add(sample, from: .system, hostTime: sample.presentationTimeStamp.seconds)
        default:
            break
        }
    }

    /// Happens when the display sleeps or is unplugged; a long recording has to survive that.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let interrupted = lock.withLock {
            guard !stopping, self.stream === stream else { return false }
            self.stream = nil
            return true
        }
        guard interrupted else { return }

        if (error as? SCStreamError)?.code == .userStopped {
            onFailure?(error)
        } else {
            Task { await resume() }
        }
    }
}

/// Finished tracks on disk that haven't been saved to a file yet.
struct SavedRecording: Identifiable, Equatable {
    let folder: URL
    let date: Date
    var id: URL { folder }

    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenRecorder/Unsaved")

    static func videoTrack(in folder: URL) -> URL { folder.appendingPathComponent("video.mkv") }
    static func audioTrack(in folder: URL) -> URL { folder.appendingPathComponent("audio.mka") }

    var suggestedName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm"
        return "Recording \(formatter.string(from: date)).mp4"
    }

    var size: Int64 {
        [Self.videoTrack(in: folder), Self.audioTrack(in: folder)].reduce(0) { total, url in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return total + ((attributes?[.size] as? Int64) ?? 0)
        }
    }

    static func createFolder() throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Recordings left from earlier, for example after a crash; oldest first.
    static func leftovers() -> [SavedRecording] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        return folders.compactMap { folder in
            let date = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            let recording = SavedRecording(folder: folder, date: date ?? Date())
            return recording.size > 0 ? recording : nil
        }
        .sorted { $0.date < $1.date }
    }

    /// Joins the tracks without re-encoding. An existing file is replaced only once the new one is complete.
    @MainActor
    func save(to destination: URL) async throws {
        let joined = folder.appendingPathComponent("joined.mp4")
        var inputs = ["-i", Self.videoTrack(in: folder).path]
        let hasAudio = FileManager.default.fileExists(atPath: Self.audioTrack(in: folder).path)
        if hasAudio { inputs += ["-i", Self.audioTrack(in: folder).path] }
        try await FFmpeg.run(
            "ffmpeg",
            ["-y"] + inputs + ["-map", "0:v"] + (hasAudio ? ["-map", "1:a"] : [])
                + ["-c", "copy", "-movflags", "+faststart", joined.path]
        ) { _ in }

        // The destination may be a slow network disk.
        try await Task.detached {
            let files = FileManager.default
            let partial = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).partial")
            do {
                try files.copyItem(at: joined, to: partial)
                if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
                try files.moveItem(at: partial, to: destination)
            } catch {
                try? files.removeItem(at: partial)
                try? files.removeItem(at: joined)
                throw error
            }
        }.value
        delete()
    }

    func delete() {
        try? FileManager.default.removeItem(at: folder)
    }
}
