import SwiftUI

struct RecorderView: View {
    @ObservedObject var model: RecorderModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let accent = Color(red: 0.40, green: 0.32, blue: 0.87)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            transport
            panel {
                settings.disabled(model.isBusy)
                Divider()
                microphone
            }
            messages
            if !model.unsaved.isEmpty { unsavedList }
        }
        .onDisappear { model.endVoiceCheck() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermission()
        }
        .padding(18)
        .frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(scheme == .dark ? Color(red: 0.66, green: 0.61, blue: 1) : accent)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.microphoneMode)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 15, content: content)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(.primary.opacity(0.09), lineWidth: 1))
    }

    private var transport: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(model.isRecording ? Color(red: 1, green: 0.34, blue: 0.42) : Color.white.opacity(0.7))
                        .frame(width: 8, height: 8)
                    Text(model.isRecording ? "Recording" : model.isBusy ? "Please wait" : "Ready to record")
                        .font(.system(size: 13, weight: .medium))
                }
                if case .recording(let since) = model.state {
                    TimelineView(.periodic(from: since, by: 1)) { context in
                        VStack(alignment: .leading, spacing: 7) {
                            clock(context.date.timeIntervalSince(since))
                            Label(Self.fileSize(model.currentSize) + "  ·  MP4", systemImage: "speaker.wave.2.fill")
                                .font(.callout).opacity(0.78)
                        }
                    }
                } else {
                    clock(0)
                    Label("System audio  ·  MP4", systemImage: "speaker.wave.2.fill")
                        .font(.callout).opacity(0.78)
                }
            }
            Spacer()
            switch model.state {
            case .idle:
                actionButton("Record", symbol: "record.circle.fill") { await model.start() }
                    .keyboardShortcut(.return, modifiers: .command)
            case .recording:
                actionButton("Stop", symbol: "stop.fill") { await model.stop() }
                    .keyboardShortcut(.return, modifiers: .command)
            case .starting, .finishing:
                HStack {
                    ProgressView().controlSize(.small).colorScheme(.dark)
                    Text(model.state == .starting ? "Starting…" : "Finishing…")
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .padding(.vertical, 19)
        .background {
            ZStack(alignment: .trailing) {
                LinearGradient(colors: [Color(red: 0.10, green: 0.075, blue: 0.25),
                                        Color(red: 0.27, green: 0.18, blue: 0.60)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                ForEach([156, 214, 272], id: \.self) { diameter in
                    Circle().stroke(.white.opacity(0.085), lineWidth: 1)
                        .frame(width: CGFloat(diameter), height: CGFloat(diameter))
                        .offset(x: CGFloat(diameter) / 2 - 84)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 17))
    }

    private func clock(_ interval: TimeInterval) -> some View {
        Text(Self.elapsed(interval))
            .font(.system(size: 34, weight: .semibold, design: .rounded))
            .monospacedDigit()
    }

    private func actionButton(
        _ title: String, symbol: String, action: @escaping @MainActor () async -> Void
    ) -> some View {
        Button { Task { await action() } } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(Color(red: 0.89, green: 0.10, blue: 0.24))
                Text(title).foregroundStyle(Color(red: 0.13, green: 0.09, blue: 0.27))
            }
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 124, height: 46)
            .background(.white, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title + " (⌘↩)")
    }

    private func rowLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 18)
            Text(title).fontWeight(.medium)
        }
        .frame(width: 100, alignment: .leading)
    }

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 14) {
            GridRow {
                rowLabel("Screen", "display")
                Picker("Screen", selection: $model.displayID) {
                    ForEach(NSScreen.screens, id: \.displayID) { Text($0.localizedName).tag($0.displayID) }
                }
            }
            GridRow {
                rowLabel("Quality", "slider.horizontal.3")
                Picker("Quality", selection: $model.quality) {
                    ForEach(CompressionQuality.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            GridRow {
                rowLabel("Frame rate", "film")
                Picker("Frame rate", selection: $model.frameRate) {
                    ForEach(FrameRateLimit.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .labelsHidden()
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                rowLabel("Microphone", model.voiceLive ? "mic.fill" : "mic.slash")
                Picker("Microphone", selection: Binding(
                    get: { model.microphoneMode },
                    set: { mode in Task { await model.setMicrophone(mode) } }
                )) {
                    ForEach(MicrophoneMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("Follow call uses the active call microphone only while the call can be verified as unmuted.")
                .disabled(model.isBusy && !model.isRecording)
            }
            HStack(spacing: 8) {
                Image(systemName: model.voiceLive ? "waveform" : "lock.fill")
                    .foregroundStyle(model.voiceLive ? Color.green : .secondary)
                    .frame(width: 18)
                Text(model.voiceStatus)
                    .font(.callout)
                    .foregroundStyle(model.voiceLive ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if model.microphoneMode == .followCall && model.callState == .noPermission {
                    Button("Allow…") { MeetingMonitor.requestPermission() }
                        .controlSize(.small)
                } else if model.microphoneMode == .followCall && !model.isBusy {
                    Button(model.checkingVoice ? "End test" : "Test mic") { Task { await model.checkVoice() } }
                        .controlSize(.small)
                        .help("Check Follow call for up to one minute. No audio is saved.")
                }
            }
            if model.checkingVoice {
                ProgressView(value: model.voiceLevel, total: 1)
                    .accessibilityLabel("Call microphone level")
            }
        }
    }

    @ViewBuilder
    private var messages: some View {
        if model.isInterrupted {
            Label("Screen disconnected. Waiting for it to return.", systemImage: "display.trianglebadge.exclamationmark")
                .foregroundStyle(.orange)
        }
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
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let url = model.lastSaved {
            HStack {
                Label(url.lastPathComponent, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var unsavedList: some View {
        panel {
            Text("Not saved yet (\(model.unsaved.count))").font(.headline)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(model.unsaved) { recording in
                        HStack {
                            Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                            Spacer()
                            Text(Self.fileSize(recording.size)).foregroundStyle(.secondary)
                            Button("Save…") { Task { await model.save(recording) } }
                            Button(role: .destructive) { model.delete(recording) } label: {
                                Image(systemName: "trash")
                            }.help("Delete recording").accessibilityLabel("Delete recording")
                        }
                    }
                }.padding(2)
            }
            .frame(height: CGFloat(min(3, model.unsaved.count)) * 34)
        }
        .disabled(model.isBusy)
    }

    private static func fileSize(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
}
