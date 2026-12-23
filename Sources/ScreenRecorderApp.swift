import SwiftUI

@main
struct ScreenRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = RecorderModel.shared

    var body: some Scene {
        Window("Screen Recorder", id: "main") {
            RecorderView(model: model)
        }
        .windowResizability(.contentSize)

        // Lets the recording be stopped while the window is hidden.
        MenuBarExtra {
            MenuBarItems(model: model)
        } label: {
            Image(systemName: model.isBusy ? "record.circle.fill" : "record.circle")
        }
    }
}

private struct MenuBarItems: View {
    @ObservedObject var model: RecorderModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if case .recording = model.state {
            Button("Stop recording") { Task { await model.stop() } }
        } else {
            Button("Start recording") { Task { await model.start() } }
                .disabled(model.isBusy)
        }
        Label(model.voiceStatus, systemImage: model.voiceLive ? "mic.fill" : "mic.slash")
        Picker("Microphone", selection: Binding(
            get: { model.microphoneMode },
            set: { mode in Task { await model.setMicrophone(mode) } }
        )) {
            ForEach(MicrophoneMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .disabled(model.isBusy && !model.isRecording)
        Divider()
        Button("Show window") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit") { NSApp.terminate(nil) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var isQuitting = false

    /// Quitting during a recording finishes it first, so nothing is lost.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = RecorderModel.shared
        guard model.isBusy else { return .terminateNow }
        if !isQuitting {
            isQuitting = true
            Task {
                await model.finishBeforeQuitting()
                isQuitting = false
                sender.terminate(nil)
            }
        }
        return .terminateCancel
    }
}
