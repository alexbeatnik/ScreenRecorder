import SwiftUI

struct RecorderView: View {
    @ObservedObject var model: RecorderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            settings.disabled(model.isBusy)
            microphone
            recordButton
            messages
            if !model.unsaved.isEmpty { unsavedList }
        }
        .padding(24)
        .frame(width: 460)
        .fixedSize()
    }

    // MARK: - Settings

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
            GridRow {
                Text("Screen")
                Picker("Screen", selection: $model.displayID) {
                    ForEach(NSScreen.screens, id: \.displayID) { Text($0.localizedName).tag($0.displayID) }
                }
            }
            GridRow {
                Text("Quality")
                Picker("Quality", selection: $model.quality) {
                    ForEach(CompressionQuality.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            GridRow {
                Text("Frame rate")
                Picker("Frame rate", selection: $model.frameRate) {
                    ForEach(FrameRateLimit.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("15 fps is enough for calls and presentations")
            }
        }
        .labelsHidden()
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Label("Microphone", systemImage: model.microphoneMode == .off ? "mic.slash" : "mic.fill")
                Spacer()
                Picker("Microphone", selection: Binding(
                    get: { model.microphoneMode },
                    set: { mode in Task { await model.setMicrophone(mode) } }
                )) {
                    ForEach(MicrophoneMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 250)
                .help("Follow call records your voice only while you're unmuted in Zoom, Google Meet or Teams")
            }
            if model.microphoneMode != .off {
                Picker("Device", selection: $model.microphoneID) {
                    Text("System default").tag("")
                    ForEach(Microphone.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
            }
            if model.microphoneMode == .followCall { callStatus }
        }
    }

    @ViewBuilder
    private var callStatus: some View {
        switch model.callState {
        case .noPermission:
            HStack {
                Text("Allow Accessibility so the app can see your mute button.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Allow…") { MeetingMonitor.requestPermission() }
            }
        case .noCall:
            Text("No call right now, so your voice isn't recorded.").foregroundStyle(.secondary)
        case .unknown:
            Text("Can't see a mute button. Bring the call to the front, or choose On.").foregroundStyle(.orange)
        case .muted:
            Label("Muted in the call", systemImage: "mic.slash.fill").foregroundStyle(.secondary)
        case .unmuted:
            Label("Unmuted in the call", systemImage: "mic.fill").foregroundStyle(.green)
        }
    }

    // MARK: - Recording

    @ViewBuilder
    private var recordButton: some View {
        switch model.state {
        case .idle:
            bigButton("Record", icon: "record.circle", color: .red) { await model.start() }
                .keyboardShortcut(.return, modifiers: .command)
        case .starting:
            progress("Starting…")
        case .finishing:
            progress("Finishing…")
        case .recording(let since):
            VStack(spacing: 12) {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    HStack {
                        Circle().fill(.red).frame(width: 10, height: 10)
                        Text(Self.elapsed(context.date.timeIntervalSince(since)))
                            .font(.system(size: 22, weight: .bold, design: .rounded).monospacedDigit())
                        Spacer()
                        Text(Self.fileSize(model.currentSize))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if model.isInterrupted {
                    Label("The screen is unavailable, reconnecting…", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                bigButton("Stop", icon: "stop.fill", color: .gray) { await model.stop() }
            }
        }
    }

    private func bigButton(
        _ title: String, icon: String, color: Color, action: @escaping @MainActor () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    // MARK: - Messages

    @ViewBuilder
    private var messages: some View {
        if model.needsScreenPermission {
            VStack(alignment: .leading, spacing: 8) {
                Text("Allow Screen Recorder in System Settings, then quit and open the app again.")
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                    )!)
                }
            }
        }
        if let error = model.errorMessage {
            Label(error, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let url = model.lastSaved {
            HStack {
                Label("Saved: \(url.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var unsavedList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Not saved yet").font(.headline)
            ForEach(model.unsaved) { recording in
                HStack {
                    Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                    Text(Self.fileSize(recording.size)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save…") { Task { await model.save(recording) } }
                    Button("Delete", role: .destructive) { model.delete(recording) }
                }
            }
        }
        .disabled(model.isBusy)
    }

    private static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
}
