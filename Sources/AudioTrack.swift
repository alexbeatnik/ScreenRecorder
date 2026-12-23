import CoreMedia

/// Mixes the Mac's sound and the microphone into one stereo track, placed by capture time.
/// Silence fills the gaps, so the track always matches the video's length.
final class AudioTrack: @unchecked Sendable {
    enum Source { case system, microphone }

    static let sampleRate = 48_000
    private static let channels = 2
    /// How long to wait for late buffers before a moment is written out.
    private static let latency = 1.0
    /// Smaller timing jitter is ignored, since following it would cause clicks.
    private static let tolerance = sampleRate / 50

    let queue = DispatchQueue(
        label: "recorder.audio", qos: .userInitiated, autoreleaseFrequency: .workItem
    )
    var onFailure: ((Error) -> Void)?

    private let encoder: TrackEncoder
    private var startTime: Double?
    /// Interleaved samples from frame `written` onwards.
    private var pending: [Float] = []
    private var written = 0
    private var nextFrame: [Source: Int] = [:]
    private var timer: DispatchSourceTimer?
    private var failed = false
    private var endTime: Double?

    init(output: URL) throws {
        encoder = try TrackEncoder(
            inputArguments: ["-f", "s16le", "-ar", "\(Self.sampleRate)", "-ac", "\(Self.channels)"],
            outputArguments: ["-c:a", "aac", "-b:a", "\(FFmpeg.audioBitrate)"],
            output: output
        )
    }

    func start(at time: Double) {
        queue.async { [self] in
            guard endTime == nil else { return }
            startTime = time
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.2)
            timer.setEventHandler { [weak self] in
                self?.write(until: CMClockGetTime(CMClockGetHostTimeClock()).seconds - Self.latency)
            }
            self.timer = timer
            timer.resume()
        }
    }

    /// Stops the clock. Sound and picture must get the same end, however long the capture takes to stop.
    func end(at time: Double) {
        queue.sync {
            endTime = time
            timer?.cancel()
            timer = nil
        }
    }

    /// Call on `queue`. Expects 48 kHz float samples, `hostTime` in seconds.
    func add(_ sample: CMSampleBuffer, from source: Source, hostTime: Double) {
        guard let startTime, let samples = Self.stereoSamples(sample) else { return }
        var first = Int(((hostTime - startTime) * Double(Self.sampleRate)).rounded())
        if let expected = nextFrame[source], abs(expected - first) < Self.tolerance { first = expected }

        let count = samples.count / Self.channels
        nextFrame[source] = first + count
        let skipped = max(0, written - first)
        guard skipped < count else { return }

        let offset = (first + skipped - written) * Self.channels
        let needed = offset + (count - skipped) * Self.channels
        if pending.count < needed { pending.append(contentsOf: repeatElement(0, count: needed - pending.count)) }
        for index in 0..<(count - skipped) * Self.channels {
            pending[offset + index] += samples[skipped * Self.channels + index]
        }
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
        let frames = Int((time - startTime) * Double(Self.sampleRate)) - written
        guard frames > 0 else { return }

        let count = frames * Self.channels
        var output = [Int16](repeating: 0, count: count)
        for index in 0..<min(count, pending.count) {
            output[index] = Int16(max(-1, min(1, pending[index])) * 32_767)
        }
        pending.removeFirst(min(count, pending.count))
        written += frames
        do {
            try encoder.write(output.withUnsafeBytes { Data($0) })
        } catch {
            failed = true
            onFailure?(error)
        }
    }

    private static func stereoSamples(_ sample: CMSampleBuffer) -> [Float]? {
        guard let format = sample.formatDescription?.audioStreamBasicDescription,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
              Int(format.mSampleRate) == sampleRate else { return nil }

        let frames = sample.numSamples
        var result = [Float](repeating: 0, count: frames * channels)
        try? sample.withAudioBufferList { list, _ in
            // One buffer per channel, or a single interleaved buffer.
            let interleaved = list.count == 1
            let sourceChannels = interleaved ? Int(list[0].mNumberChannels) : list.count
            for channel in 0..<channels {
                let from = min(channel, sourceChannels - 1)
                guard let data = list[interleaved ? 0 : from].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let stride = interleaved ? sourceChannels : 1
                let offset = interleaved ? from : 0
                for frame in 0..<frames { result[frame * channels + channel] = data[frame * stride + offset] }
            }
        }
        return result
    }
}
