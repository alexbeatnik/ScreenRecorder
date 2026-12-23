@preconcurrency import ScreenCaptureKit

/// One recording in progress: screen and sound go in, two encoded tracks come out.
final class Recording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let folder: URL
    let microphone: Microphone

    enum Event: Sendable {
        /// The capture or the encoding broke; the recording should be stopped.
        case failed(any Error)
        /// The system interrupted the capture (true), or it's back (false).
        case interrupted(Bool)
        case microphone(MeetingMonitor.State, String?)
    }

    /// Called on any queue.
    private let onEvent: @Sendable (Event) -> Void

    private let video: VideoTrack
    private let audio: AudioTrack
    private let display: String?
    private let configuration = SCStreamConfiguration()
    private let lock = NSLock()
    private var stream: SCStream?
    private var stopping = false

    init(
        display: SCDisplay, settings: EncodeSettings, folder: URL, onEvent: @escaping @Sendable (Event) -> Void
    ) throws {
        self.folder = folder
        self.onEvent = onEvent
        self.display = Self.identity(of: display)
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
        microphone = Microphone(track: audio) { onEvent(.microphone($0, $1)) }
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
        let fail: (Error) -> Void = { onEvent(.failed($0)) }
        video.onFailure = fail
        audio.onFailure = fail
    }

    /// Also used to resume after an interruption: the tracks keep running on their own clock,
    /// repeating the last picture and filling with silence until the capture is back.
    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // Never another display: it may show something that isn't meant to be recorded.
        guard let display = content.displays.first(where: { Self.identity(of: $0) == display }) else {
            throw FFmpeg.Failure(errorDescription: "The selected screen isn't available")
        }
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

    /// Display numbers can be given to another display after reconnecting, this can't.
    private static func identity(of display: SCDisplay) -> String? {
        CGDisplayCreateUUIDFromDisplayID(display.displayID)
            .flatMap { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String? }
    }

    /// Ends everything after a failed start.
    func cancel() async {
        let stream = lock.withLock {
            stopping = true
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
        video.cancel()
        audio.cancel()
    }

    /// Returns once both tracks are completely encoded.
    func stop() async throws {
        let endTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let stream = lock.withLock {
            stopping = true
            defer { self.stream = nil }
            return self.stream
        }
        microphone.follow(false)
        await Self.inBackground { [video, audio] in
            video.end(at: endTime)
            audio.end(at: endTime)
        }
        // Fails when the system already ended the capture, which is fine here.
        try? await stream?.stopCapture()

        let results = await Self.inBackground { [video, audio, microphone] in
            microphone.finish()
            return [Result { try video.finish() }, Result { try audio.finish() }]
        }
        for result in results { try result.get() }
    }

    /// Keeps blocking work away from Swift's own small thread pool.
    private static func inBackground<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    private func resume() async {
        onEvent(.interrupted(true))
        while !lock.withLock({ stopping }) {
            do {
                try await start()
                onEvent(.interrupted(false))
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
            onEvent(.failed(error))
        } else {
            Task { await resume() }
        }
    }
}
