import Foundation

/// Runs the command line ffmpeg. Its x264 encoder gives far better quality per megabyte than
/// AVFoundation's presets, which use high fixed bitrates (measured on screen recordings).
@MainActor
enum FFmpeg {
    struct Failure: LocalizedError {
        let errorDescription: String?

        init(errorDescription: String?) {
            self.errorDescription = errorDescription
        }
    }

    nonisolated static let audioBitrate = 96_000
    nonisolated static let keyframeInterval = 250

    /// Constant quality, so quiet screens take almost no space.
    nonisolated static let x264Arguments = [
        "-c:v", "libx264", "-preset", "medium", "-crf", "27", "-g", "\(keyframeInterval)", "-pix_fmt", "yuv420p"
    ]

    /// The bundled ffmpeg from build-app.sh, or Homebrew's when running from the sources.
    nonisolated static func path(of tool: String) throws -> String {
        // Apps opened from Finder don't inherit the shell's PATH.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/").path + "/"
        guard let path = [bundled, "/opt/homebrew/bin/", "/usr/local/bin/"].map({ $0 + tool })
            .first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Failure(errorDescription: "ffmpeg not found. Install it with: brew install ffmpeg")
        }
        return path
    }

    /// Passes each line of standard output to `onLine`; throws with ffmpeg's own message on failure.
    /// Returns the errors ffmpeg reported but didn't treat as failure, such as damaged input.
    @discardableResult
    static func run(
        _ tool: String,
        _ arguments: [String],
        started: (Process) -> Void = { _ in },
        onLine: (String) -> Void = { _ in }
    ) async throws -> String {
        let path = try path(of: tool)
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-v", "error"] + (tool == "ffmpeg" ? ["-nostdin"] : []) + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        started(process)

        // Drained in parallel so that a full pipe can't block ffmpeg.
        let errorHandle = errors.fileHandleForReading
        let errorText = Task.detached { () -> String in
            let data = (try? errorHandle.readToEnd()) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
        for try await line in output.fileHandleForReading.bytes.lines {
            onLine(line)
        }
        let message = await errorText.value
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let lastLine = message.split(whereSeparator: \.isNewline).last.map(String.init)
            throw Failure(errorDescription: lastLine ?? "ffmpeg failed")
        }
        return message.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
