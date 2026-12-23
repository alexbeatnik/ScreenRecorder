import Foundation

/// An ffmpeg process that encodes one raw track from its standard input to a file.
/// Matroska output stays readable even if the app or the Mac goes down mid-recording.
final class TrackEncoder: @unchecked Sendable {
    private let process = Process()
    private let input: FileHandle
    private let log: URL
    private var isFinished = false

    init(inputArguments: [String], outputArguments: [String], output: URL) throws {
        let pipe = Pipe()
        input = pipe.fileHandleForWriting
        log = output.appendingPathExtension("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)

        process.executableURL = URL(fileURLWithPath: try FFmpeg.path(of: "ffmpeg"))
        process.arguments = ["-v", "error"] + inputArguments + ["-i", "pipe:0"] + outputArguments
            + ["-flush_packets", "1", "-cluster_time_limit", "1000", "-f", "matroska", output.path]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: log)
        // Another encoder started later must not inherit this pipe, or closing it wouldn't end the track.
        _ = fcntl(input.fileDescriptor, F_SETFD, FD_CLOEXEC)
        // If ffmpeg dies, writing must fail with an error rather than kill the app.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    deinit {
        cancel()
    }

    var processID: pid_t { process.processIdentifier }

    /// Ends ffmpeg without waiting; the track is of no use. Otherwise it would wait for input forever.
    func cancel() {
        guard !isFinished else { return }
        isFinished = true
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    func write(_ data: Data) throws {
        do {
            try input.write(contentsOf: data)
        } catch {
            throw failure()
        }
    }

    /// Ends the track and waits until everything is encoded.
    func finish() throws {
        guard !isFinished else { throw failure() }
        isFinished = true
        try? input.close()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw failure() }
        try? FileManager.default.removeItem(at: log)
    }

    private func failure() -> FFmpeg.Failure {
        let message = (try? String(contentsOf: log, encoding: .utf8))?.split(whereSeparator: \.isNewline).last
        return FFmpeg.Failure(errorDescription: message.map(String.init) ?? "Encoding failed")
    }
}
