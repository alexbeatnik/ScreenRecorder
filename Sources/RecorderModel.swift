import AppKit
import AVFoundation
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

enum MicrophoneMode: String, CaseIterable, Identifiable {
    case off = "Off"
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
    @Published private(set) var unsaved: [SavedRecording] = []
    @Published private(set) var lastSaved: URL?
    @Published private(set) var errorMessage: String?
    @Published private(set) var needsScreenPermission = false
    /// The system paused the capture; the recording goes on and picks it up again.
    @Published private(set) var isInterrupted = false
    @Published private(set) var microphoneProblem: String?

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
    @Published private(set) var checkingVoice = false
    @Published private(set) var voiceLevel = 0.0
    private var checkMicrophone: Microphone?
    private var checkTimeout: Task<Void, Never>?
    private var modeRequest = 0
    private var recording: Recording?
    private var current: SavedRecording?
    private var activity: NSObjectProtocol?
    /// A failure that arrived before the recording was fully set up.
    private var earlyFailure: Error?

    var isBusy: Bool { state != .idle }
    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }
    var voiceLive: Bool { (isRecording || checkingVoice) && microphoneMode == .followCall && callState == .unmuted }
    var voiceStatus: String {
        guard microphoneMode == .followCall else { return "Microphone off. Only system audio is recorded." }
        if let microphoneProblem { return microphoneProblem }
        if callState == .noPermission { return "Voice off. Allow Accessibility to check mute." }
        guard isRecording || checkingVoice else { return "Voice only when a call is using its mic and you're unmuted." }
        switch callState {
        case .noCall: return "Voice off. Waiting for a call to use its microphone."
        case .muted: return "Voice off. You're muted in the call."
        case .unmuted: return checkingVoice ? "Call mic active. Nothing is saved." : "Recording voice from the call microphone."
        case .unknown, .noPermission: return "Voice off. Can't verify the call. Keep its controls visible."
        }
    }
    var currentSize: Int64 { current?.size ?? 0 }

    private init() {
        let defaults = UserDefaults.standard
        quality = defaults.string(forKey: "quality").flatMap(CompressionQuality.init) ?? .high
        frameRate = FrameRateLimit(rawValue: defaults.integer(forKey: "frameRate")) ?? .fps15
        microphoneMode = Self.restoredMode(defaults.string(forKey: "microphoneMode"))
        refreshPermission()

        // Listed before anything can be recorded, so a new recording is never taken for an old one.
        let leftovers = SavedRecording.leftovers()
        Task {
            for recording in leftovers {
                if await recording.hasContent() {
                    unsaved.append(recording)
                } else {
                    recording.delete()
                }
            }
        }
    }

    func refreshPermission() {
        guard state == .idle, !checkingVoice, microphoneMode == .followCall else { return }
        callState = AXIsProcessTrusted() ? .noCall : .noPermission
    }

    /// Uses the same privacy checks as a recording, with a level meter instead of an encoder.
    func checkVoice() async {
        if checkingVoice {
            endVoiceCheck()
            return
        }
        guard state == .idle, microphoneMode == .followCall else { return }
        modeRequest += 1
        let request = modeRequest
        guard await microphoneAllowed(), request == modeRequest else { return }
        errorMessage = nil
        checkingVoice = true
        callState = .unknown
        let mic = Microphone(audioQueue: DispatchQueue(label: "recorder.meter")) { [weak self] sample, _ in
            let level = Self.peak(sample)
            Task { @MainActor in
                guard let self, self.checkingVoice, self.modeRequest == request, self.voiceLive else { return }
                self.voiceLevel = level
            }
        } onUpdate: { [weak self] status, problem in
            Task { @MainActor in
                guard let self, self.checkingVoice, self.modeRequest == request else { return }
                self.callState = status
                self.microphoneProblem = problem
                if status != .unmuted { self.voiceLevel = 0 }
            }
        }
        checkMicrophone = mic
        mic.follow(true)
        checkTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.endVoiceCheck()
        }
    }

    nonisolated private static func peak(_ sample: CMSampleBuffer) -> Double {
        var peak: Float = 0
        try? sample.withAudioBufferList { list, _ in
            for buffer in list {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for value in UnsafeBufferPointer(start: data, count: Int(buffer.mDataByteSize) / 4) {
                    peak = max(peak, abs(value))
                }
            }
        }
        return min(1, Double(peak).squareRoot())
    }

    func endVoiceCheck() {
        guard checkingVoice else { return }
        checkTimeout?.cancel()
        checkTimeout = nil
        checkMicrophone?.follow(false)
        checkMicrophone = nil
        voiceLevel = 0
        checkingVoice = false
        microphoneProblem = nil
        callState = .noCall
        refreshPermission()
    }

    // MARK: - Recording

    func start() async {
        guard state == .idle else { return }
        endVoiceCheck()
        state = .starting
        modeRequest += 1
        errorMessage = nil
        lastSaved = nil
        earlyFailure = nil
        isInterrupted = false
        microphoneProblem = nil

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
        var started: Recording?
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw FFmpeg.Failure(errorDescription: "The selected screen isn't connected. Choose another one.")
            }

            let newFolder = try SavedRecording.createFolder()
            folder = newFolder
            let recording = try Recording(
                display: display, settings: EncodeSettings(quality: quality, frameRate: frameRate), folder: newFolder
            ) { [weak self] event in
                Task { @MainActor in await self?.handle(event, from: newFolder) }
            }
            started = recording
            try await recording.start()

            self.recording = recording
            current = SavedRecording(folder: newFolder, date: Date())
            if microphoneMode == .followCall {
                callState = .unknown
                recording.microphone.follow(true)
            }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "Recording the screen"
            )
            state = .recording(since: Date())
            if let earlyFailure { await captureFailed(earlyFailure, in: newFolder) }
        } catch {
            await started?.cancel()
            if let folder { try? FileManager.default.removeItem(at: folder) }
            errorMessage = error.localizedDescription
            state = .idle
        }
    }

    func stop() async {
        guard case .recording = state, let recording, let current else { return }
        state = .finishing
        modeRequest += 1
        callState = AXIsProcessTrusted() ? .noCall : .noPermission
        do {
            try await recording.stop()
        } catch {
            errorMessage = error.localizedDescription
        }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        self.recording = nil
        self.current = nil

        isInterrupted = false
        microphoneProblem = nil

        if await current.hasContent() {
            unsaved.append(current)
            state = .idle
            await save(current)
        } else {
            state = .idle
            current.delete()
            errorMessage = errorMessage ?? "Nothing was recorded"
        }
    }

    private func handle(_ event: Recording.Event, from folder: URL) async {
        switch event {
        case .failed(let error):
            await captureFailed(error, in: folder)
        case .interrupted(let interrupted):
            if current?.folder == folder { isInterrupted = interrupted }
        case .microphone(let status, let problem):
            guard case .recording = state, current?.folder == folder, microphoneMode == .followCall else { return }
            callState = status
            microphoneProblem = problem
        }
    }

    /// Finishes whatever is going on, so that the app can quit without losing anything.
    func finishBeforeQuitting() async {
        while state == .starting { try? await Task.sleep(for: .milliseconds(50)) }
        await stop()
        while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func captureFailed(_ error: Error, in folder: URL) async {
        if state == .starting { earlyFailure = error }
        guard current?.folder == folder, case .recording = state else { return }
        errorMessage = "Recording stopped: \(error.localizedDescription)"
        await stop()
    }

    static func restoredMode(_ value: String?) -> MicrophoneMode {
        // Retire the old always-on mode without silently enabling another capture mode.
        guard let value else { return .off }
        return MicrophoneMode(rawValue: value) ?? .off
    }

    func setMicrophone(_ mode: MicrophoneMode) async {
        guard state != .finishing, state != .starting else { return }
        endVoiceCheck()
        modeRequest += 1
        let request = modeRequest
        if mode == .followCall {
            guard await microphoneAllowed(), request == modeRequest else { return }
            if !AXIsProcessTrusted() { MeetingMonitor.requestPermission() }
        }
        microphoneMode = mode
        microphoneProblem = nil
        callState = mode == .followCall && !AXIsProcessTrusted() ? .noPermission : .noCall
        recording?.microphone.follow(mode == .followCall)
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
            switch try await recording.save(to: url) {
            case .complete:
                unsaved.removeAll { $0.id == recording.id }
            case .partial(let problem):
                errorMessage = "Saved, but \(problem). The original recording is kept below."
            }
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
