import Foundation

/// Finished tracks on disk that haven't been saved to a file yet.
struct SavedRecording: Identifiable, Equatable, Sendable {
    let folder: URL
    let date: Date
    var id: URL { folder }

    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenRecorder/Unsaved")

    static func videoTrack(in folder: URL) -> URL { folder.appendingPathComponent("video.mkv") }
    static func audioTrack(in folder: URL) -> URL { folder.appendingPathComponent("audio.mka") }

    private var tracks: [URL] { [Self.videoTrack(in: folder), Self.audioTrack(in: folder)] }

    var suggestedName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm"
        return "Recording \(formatter.string(from: date)).mp4"
    }

    var size: Int64 {
        tracks.reduce(0) { total, url in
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
    static func leftovers(in root: URL = root) -> [SavedRecording] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        return folders.map { folder in
            let date = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return SavedRecording(folder: folder, date: date ?? Date())
        }
        .sorted { $0.date < $1.date }
    }

    /// Whether there may be any picture or sound. A track without any still has a small file with headers.
    @MainActor
    func hasContent() async -> Bool {
        // Damaged tracks may be unreadable here, but aren't for this app to throw away.
        if size > 4_096 { return true }
        for track in tracks {
            if let contents = try? await TrackContents.read(track, firstPacketOnly: true), !contents.isEmpty {
                return true
            }
        }
        return false
    }

    // MARK: - Saving

    enum SaveResult: Equatable {
        case complete
        /// A file was saved, but something is missing in it, so the original tracks are kept.
        case partial(problem: String)
    }

    /// Joins the tracks without encoding again. The originals are deleted only if the result has all of them.
    @MainActor
    func save(to destination: URL) async throws -> SaveResult {
        let video = try? await TrackContents.read(Self.videoTrack(in: folder))
        let audio = try? await TrackContents.read(Self.audioTrack(in: folder))
        let hasVideo = video.map { !$0.isEmpty } ?? false
        let hasAudio = audio.map { !$0.isEmpty } ?? false
        guard hasVideo || hasAudio else {
            throw FFmpeg.Failure(errorDescription: "The recording has no readable picture or sound")
        }

        let joined = folder.appendingPathComponent("joined.mp4")
        defer { try? FileManager.default.removeItem(at: joined) }
        let sources = [hasVideo ? Self.videoTrack(in: folder) : nil, hasAudio ? Self.audioTrack(in: folder) : nil]
            .compactMap { $0 }
        let errors = try await FFmpeg.run(
            "ffmpeg",
            ["-y"] + sources.flatMap { ["-i", $0.path] } + sources.indices.flatMap { ["-map", "\($0)"] }
                + ["-c", "copy", "-movflags", "+faststart", joined.path]
        )

        var problems: [String] = []
        if !hasVideo { problems.append("the picture can't be read") }
        if !hasAudio { problems.append("the sound can't be read") }
        if let video, let audio, hasVideo, hasAudio, abs(video.duration - audio.duration) > 1 {
            problems.append(String(
                format: "the picture is %.0f s long and the sound %.0f s", video.duration, audio.duration
            ))
        }
        if let video, hasVideo {
            let saved = try await TrackContents.read(joined, stream: "v:0")
            if saved.packets != video.packets { problems.append("part of the picture is missing") }
        }
        if let audio, hasAudio {
            let saved = try await TrackContents.read(joined, stream: "a:0")
            if saved.packets != audio.packets { problems.append("part of the sound is missing") }
        }
        let damaged = [video, audio].contains { $0?.isDamaged == true } || !errors.isEmpty
        if problems.isEmpty, damaged { problems.append("the recording is damaged in places") }

        try await Task.detached { try Self.place(joined, at: destination) }.value
        if problems.isEmpty {
            delete()
            return .complete
        }
        return .partial(problem: problems.joined(separator: ", "))
    }

    /// Copies first, since the destination may be on a slow network disk, then swaps in one step:
    /// an existing file stays untouched unless the new one has fully arrived.
    static func place(_ file: URL, at destination: URL) throws {
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        do {
            try FileManager.default.copyItem(at: file, to: partial)
            guard rename(partial.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// What ffprobe can really read from a track, as opposed to what its header promises.
struct TrackContents {
    var packets = 0
    var duration = 0.0
    var isDamaged = false
    var isEmpty: Bool { packets == 0 }

    @MainActor
    static func read(_ file: URL, stream: String = "0", firstPacketOnly: Bool = false) async throws -> TrackContents {
        var values: [String: String] = [:]
        let errors = try await FFmpeg.run(
            "ffprobe",
            ["-select_streams", stream, "-count_packets"] + (firstPacketOnly ? ["-read_intervals", "%+#1"] : [])
                + ["-show_entries", "stream=codec_type,r_frame_rate,sample_rate,nb_read_packets",
                   "-of", "default=noprint_wrappers=1", file.path],
            onLine: { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { values[parts[0]] = parts[1] }
            }
        )

        var contents = TrackContents()
        contents.packets = values["nb_read_packets"].flatMap { Int($0) } ?? 0
        contents.isDamaged = !errors.isEmpty
        // Both tracks have packets of constant length, so lost ones show up as missing time.
        if values["codec_type"] == "audio" {
            let rate = values["sample_rate"].flatMap { Double($0) } ?? Double(AudioTrack.sampleRate)
            contents.duration = Double(contents.packets) * 1024 / rate
        } else {
            let ratio = (values["r_frame_rate"] ?? "").split(separator: "/").compactMap { Double($0) }
            if ratio.count == 2, ratio[0] > 0 { contents.duration = Double(contents.packets) * ratio[1] / ratio[0] }
        }
        return contents
    }
}
