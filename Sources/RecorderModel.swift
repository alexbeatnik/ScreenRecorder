import AppKit
import AVFoundation
import ScreenCaptureKit
import UniformTypeIdentifiers

enum MicrophoneMode: String, CaseIterable, Identifiable {
    case off = "Off"
    case on = "On"
    case followCall = "Follow call"

    var id: String { rawValue }
}

@MainActor
final class RecorderModel: ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case finishing
    }

    static let shared = RecorderModel()

    @Published private(set) var state = State.idle
    @Published private(set) var unsaved = SavedRecording.leftovers()
    @Published private(set) var lastSaved: URL?
    @Published private(set) var errorMessage: String?
    @Published private(set) var needsScreenPermission = false
    /// The system paused the capture; the recording goes on and picks it up again.
    @Published private(set) var isInterrupted = false

    @Published var displayID = CGMainDisplayID()
    @Published var quality: CompressionQuality {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality") }
    }
    @Published var frameRate: FrameRateLimit {
        didSet { UserDefaults.standard.set(frameRate.rawValue, forKey: "frameRate") }
    }
    /// Can be changed during a recording.
    @Published private(set) var microphoneMode: MicrophoneMode {
        didSet { UserDefaults.standard.set(microphoneMode.rawValue, forKey: "microphoneMode") }
    }
    /// Only checked in the "Follow call" mode.
    @Published private(set) var callState = MeetingMonitor.State.noCall
    /// Empty means the system's default microphone.
    @Published var microphoneID: String {
        didSet {
            UserDefaults.standard.set(microphoneID, forKey: "microphoneID")
            microphoneRunning = false
            updateMicrophone()
        }
    }

    private let meetingMonitor = MeetingMonitor()
    private var microphoneRunning = false
    private var recording: Recording?
    private var current: SavedRecording?
    private var activity: NSObjectProtocol?
    /// A failure that arrived before the recording was fully set up.
    private var earlyFailure: Error?

    var isBusy: Bool { state != .idle }
    var currentSize: Int64 { current?.size ?? 0 }
    private var chosenMicrophone: String? { microphoneID.isEmpty ? nil : microphoneID }

    private init() {
        let defaults = UserDefaults.standard
        quality = defaults.string(forKey: "quality").flatMap(CompressionQuality.init) ?? .high
        frameRate = FrameRateLimit(rawValue: defaults.integer(forKey: "frameRate")) ?? .fps15
        microphoneMode = defaults.string(forKey: "microphoneMode").flatMap(MicrophoneMode.init) ?? .followCall
        microphoneID = defaults.string(forKey: "microphoneID") ?? ""
        meetingMonitor.onUpdate = { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.callState != state else { return }
                    self.callState = state
                    self.updateMicrophone()
                }
            }
        }
        if microphoneMode == .followCall { meetingMonitor.start() }
    }

    // MARK: - Recording

    func start() async {
        guard state == .idle else { return }
        state = .starting
        errorMessage = nil
        lastSaved = nil
        earlyFailure = nil
        isInterrupted = false

        needsScreenPermission = !CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()
        if needsScreenPermission {
            state = .idle
            return
        }
        // A permission withdrawn in System Settings must not silently record without a voice.
        if microphoneMode != .off, await !microphoneAllowed() {
            state = .idle
            return
        }

        var folder: URL?
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
            else { throw FFmpeg.Failure(errorDescription: "No display to record") }

            let newFolder = try SavedRecording.createFolder()
            folder = newFolder
            let recording = try Recording(
                display: display, settings: EncodeSettings(quality: quality, frameRate: frameRate), folder: newFolder
            )
            recording.onFailure = { [weak self] error in
                Task { @MainActor in await self?.captureFailed(error, in: newFolder) }
            }
            recording.onInterruption = { [weak self] interrupted in
                Task { @MainActor in self?.isInterrupted = interrupted }
            }
            try await recording.start()

            self.recording = recording
            microphoneRunning = false
            updateMicrophone()
            current = SavedRecording(folder: newFolder, date: Date())
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "Recording the screen"
            )
            state = .recording(since: Date())
            if let earlyFailure { await captureFailed(earlyFailure, in: newFolder) }
        } catch {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            errorMessage = error.localizedDescription
            state = .idle
        }
    }

    func stop() async {
        guard case .recording = state, let recording, let current else { return }
        state = .finishing
        do {
            try await recording.stop()
        } catch {
            errorMessage = error.localizedDescription
        }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        self.recording = nil
        self.current = nil
        state = .idle

        if current.size > 0 {
            unsaved.append(current)
            await save(current)
        } else {
            current.delete()
            errorMessage = errorMessage ?? "Nothing was recorded"
        }
    }

    private func captureFailed(_ error: Error, in folder: URL) async {
        if state == .starting { earlyFailure = error }
        guard current?.folder == folder, case .recording = state else { return }
        errorMessage = "Recording stopped: \(error.localizedDescription)"
        await stop()
    }

    func setMicrophone(_ mode: MicrophoneMode) async {
        if mode != .off, await !microphoneAllowed() { return }
        microphoneMode = mode
        if mode == .followCall {
            meetingMonitor.start()
            if !AXIsProcessTrusted() { MeetingMonitor.requestPermission() }
        } else {
            meetingMonitor.stop()
            callState = .noCall
        }
        updateMicrophone()
    }

    private func updateMicrophone() {
        guard let recording else { return }
        let run: Bool
        let muted: Bool
        switch microphoneMode {
        case .off: (run, muted) = (false, false)
        case .on: (run, muted) = (true, false)
        // Without a readable mute button nothing is recorded: the user may believe they are muted.
        case .followCall: (run, muted) = (callState == .muted || callState == .unmuted, callState != .unmuted)
        }
        recording.microphone.setMuted(muted)
        guard run != microphoneRunning else { return }
        microphoneRunning = run
        if run {
            recording.microphone.start(deviceID: chosenMicrophone)
        } else {
            recording.microphone.stop()
        }
    }

    private func microphoneAllowed() async -> Bool {
        if await AVCaptureDevice.requestAccess(for: .audio) { return true }
        errorMessage = "Allow the microphone in System Settings → Privacy & Security → Microphone, or turn it off here."
        return false
    }

    // MARK: - Saving

    /// Asks for a name and a folder. Cancelling keeps the recording in the unsaved list.
    func save(_ recording: SavedRecording) async {
        let panel = NSSavePanel()
        panel.title = "Save recording"
        panel.nameFieldStringValue = recording.suggestedName
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        state = .finishing
        do {
            try await recording.save(to: url)
            unsaved.removeAll { $0.id == recording.id }
            lastSaved = url
        } catch {
            errorMessage = "Not saved: \(error.localizedDescription)"
        }
        state = .idle
    }

    func delete(_ recording: SavedRecording) {
        let alert = NSAlert()
        alert.messageText = "Delete this unsaved recording?"
        alert.informativeText = "It can't be recovered."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        recording.delete()
        unsaved.removeAll { $0.id == recording.id }
    }
}
