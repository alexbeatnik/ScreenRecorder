import Accelerate
import CoreMedia

/// Turns irregular screen updates into a constant frame rate track.
/// The screen is only delivered when it changes, so the last picture is repeated in between.
final class VideoTrack: @unchecked Sendable {
    let queue = DispatchQueue(
        label: "recorder.video", qos: .userInitiated, autoreleaseFrequency: .workItem
    )
    /// Called on `queue`; `onFirstFrame` gets the host time at which the recording starts.
    var onFirstFrame: ((Double) -> Void)?
    var onFailure: ((Error) -> Void)?

    private let encoder: TrackEncoder
    private let width: Int
    private let height: Int
    private let frameRate: Int
    private var picture = Data()
    private var startTime: Double?
    private var framesWritten = 0
    private var timer: DispatchSourceTimer?
    private var failed = false
    private var endTime: Double?

    init(size: CGSize, frameRate: Int, output: URL) throws {
        width = Int(size.width)
        height = Int(size.height)
        self.frameRate = frameRate
        encoder = try TrackEncoder(
            inputArguments: [
                "-f", "rawvideo", "-pix_fmt", "nv12", "-s", "\(width)x\(height)", "-framerate", "\(frameRate)",
                "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709"
            ],
            outputArguments: FFmpeg.x264Arguments,
            output: output
        )
    }

    /// Limits the short side, never enlarges, keeps dimensions even.
    static func outputSize(for source: CGSize, quality: CompressionQuality) -> CGSize {
        let scale = min(1, CGFloat(quality.shortSide) / min(source.width, source.height))
        return CGSize(
            width: max(2, (source.width * scale / 2).rounded() * 2),
            height: max(2, (source.height * scale / 2).rounded() * 2)
        )
    }

    /// Stops the clock. Sound and picture must get the same end, however long the capture takes to stop.
    func end(at time: Double) {
        queue.sync {
            endTime = time
            timer?.cancel()
            timer = nil
        }
    }

    /// Call on `queue` with a 420v pixel buffer.
    func add(_ buffer: CVPixelBuffer) {
        guard let scaled = scale(buffer) else { return }
        picture = scaled
        guard startTime == nil, endTime == nil else { return }

        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        startTime = now
        onFirstFrame?(now)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1 / Double(frameRate), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.write(until: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
        }
        self.timer = timer
        timer.resume()
    }

    /// Blocks until the track is encoded.
    func finish() throws {
        queue.sync {
            if let endTime { write(until: endTime) }
        }
        try encoder.finish()
    }

    func cancel() {
        queue.sync {
            timer?.cancel()
            timer = nil
            failed = true
        }
        encoder.cancel()
    }

    private func write(until time: Double) {
        guard let startTime, !failed else { return }
        let target = Int((time - startTime) * Double(frameRate)) + 1
        while framesWritten < target {
            do {
                try encoder.write(picture)
                framesWritten += 1
            } catch {
                failed = true
                onFailure?(error)
                return
            }
        }
    }

    private func scale(_ buffer: CVPixelBuffer) -> Data? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }

        func plane(_ index: Int) -> vImage_Buffer {
            vImage_Buffer(
                data: CVPixelBufferGetBaseAddressOfPlane(buffer, index),
                height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(buffer, index)),
                width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(buffer, index)),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, index)
            )
        }
        var luma = plane(0)
        var chroma = plane(1)
        var result = Data(count: width * height * 3 / 2)
        let succeeded = result.withUnsafeMutableBytes { bytes -> Bool in
            let base = bytes.baseAddress!
            var scaledLuma = vImage_Buffer(
                data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width
            )
            var scaledChroma = vImage_Buffer(
                data: base + width * height,
                height: vImagePixelCount(height / 2), width: vImagePixelCount(width / 2), rowBytes: width
            )
            // Lanczos keeps small text readable.
            let flags = vImage_Flags(kvImageHighQualityResampling)
            return vImageScale_Planar8(&luma, &scaledLuma, nil, flags) == kvImageNoError
                && vImageScale_CbCr8(&chroma, &scaledChroma, nil, flags) == kvImageNoError
        }
        return succeeded ? result : nil
    }
}
