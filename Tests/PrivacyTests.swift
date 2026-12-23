import Testing
@testable import ScreenRecorder

struct CallTrackerTests {
    private let call = CallTracker.Input(app: 11, deviceID: "headset")
    private let otherApp = CallTracker.Input(app: 12, deviceID: "headset")
    private let otherDevice = CallTracker.Input(app: 11, deviceID: "built-in")

    @Test func onlyTheVerifiedCallCanUseItsOwnActiveDevice() {
        let check = CallTracker.check(inputs: [call], buttons: [.unmuted], at: 1)
        #expect(check.permits(call, now: 1.1))
        #expect(!check.permits(nil, now: 1.1))
        #expect(!check.permits(otherApp, now: 1.1))
        #expect(!check.permits(otherDevice, now: 1.1))
        #expect(!check.permits(call, now: 2))
        #expect(!check.permits(call, now: 0))
    }

    @Test func activeInputRequiredEvenWithAnUnmutedButton() {
        #expect(CallTracker.check(inputs: [], buttons: [.unmuted], at: 0).input == nil)
        #expect(CallTracker.check(inputs: [call, otherApp], buttons: [.unmuted], at: 0).input == nil)
        #expect(CallTracker.check(inputs: [call, otherDevice], buttons: [.unmuted], at: 0).input == nil)
        #expect(CallTracker.check(inputs: [.init(app: 1, deviceID: "")], buttons: [.unmuted], at: 0).input == nil)
    }

    @Test func noGracePeriodWhenTheCallIsMutedHiddenOrUnclear() {
        let unmuted = CallTracker.check(inputs: [call], buttons: [.unmuted], at: 0)
        #expect(unmuted.input == call)
        let blocked: [[MeetingMonitor.State]] = [
            [], [.muted], [.unknown], [.noPermission], [.noCall], [.unmuted, .muted], [.unmuted, .unmuted]
        ]
        for buttons in blocked {
            let result = CallTracker.check(inputs: [call], buttons: buttons, at: 0.01)
            #expect(result.input == nil)
            #expect(!result.permits(call, now: 0.02))
        }
    }

    @MainActor @Test func neverRestoresAlwaysOn() {
        #expect(RecorderModel.restoredMode(nil) == .off)
        #expect(RecorderModel.restoredMode("On") == .off)
        #expect(RecorderModel.restoredMode("Off") == .off)
        #expect(RecorderModel.restoredMode("Follow call") == .followCall)
        #expect(RecorderModel.restoredMode("unsupported") == .off)
    }
}

struct LabelTests {
    @Test(arguments: [
        "Turn off microphone (⌘ + d)", "Mute mic", "mute my microphone", "Mute (⌘+Shift+M)", "Вимкнути мікрофон"
    ])
    func unmuted(label: String) {
        #expect(MeetingMonitor.state(ofLabel: label) == .unmuted)
    }

    @Test(arguments: [
        "Turn on microphone (⌘ + d)", "Unmute mic", "unmute my microphone", "Unmute (⌘+Shift+M)", "Увімкнути мікрофон"
    ])
    func muted(label: String) {
        #expect(MeetingMonitor.state(ofLabel: label) == .muted)
    }

    @Test(arguments: [
        "Mute Anna's microphone", "Mute microphone for everyone", "Mute audio of all participants",
        "Mute (everyone)", "Mute microphone (other participant)", "Turn off camera", "Mute", ""
    ])
    func unrelated(label: String) {
        #expect(MeetingMonitor.state(ofLabel: label) == nil)
    }
}

struct VoiceGateTests {
    @Test func delayedMuteDropsSamplesFromTheTransition() {
        var gate = VoiceGate<Int>()
        _ = gate.confirm(at: 0)
        gate.add(1, time: 0.01, duration: 0.01)
        _ = gate.confirm(at: 0.2)
        // Mute at 0.21 s. The next poll still sees the previous button label.
        gate.add(2, time: 0.21, duration: 0.01)
        gate.add(3, time: 0.33, duration: 0.01)
        #expect(gate.confirm(at: 0.4).map(\.sample) == [1])
        gate.add(4, time: 0.49, duration: 0.01)
        gate.close() // Mute observed at 0.51 s, 300 ms after the transition.
        #expect(gate.confirm(at: 0.7).isEmpty)
        #expect(gate.confirm(at: 1.1).isEmpty)
    }

    @Test func requiresConfirmationAfterTheEndOfTheBuffer() {
        var gate = VoiceGate<Int>()
        gate.add(0, time: 0, duration: 0.01)
        #expect(gate.confirm(at: 1).isEmpty)
        gate.add(1, time: 0.99, duration: 0.02)
        gate.add(2, time: 1.01, duration: 0.1)
        #expect(gate.confirm(at: 1.4).isEmpty)
        #expect(gate.confirm(at: 1.5).map(\.sample) == [2])
    }

    @Test func muteOffAndUnmuteNeverReleasePendingSpeech() {
        var gate = VoiceGate<Int>()
        _ = gate.confirm(at: 1)
        gate.add(1, time: 1.1, duration: 0.01)
        gate.close()
        gate.add(2, time: 1.2, duration: 0.01)
        gate.close()
        #expect(gate.confirm(at: 1.4).isEmpty)
        gate.add(3, time: 1.5, duration: 0.01)
        #expect(gate.confirm(at: 1.9).map(\.sample) == [3])
    }

    @Test func aStalledMonitorCannotReleaseSpeechOnRecovery() {
        var gate = VoiceGate<Int>()
        _ = gate.confirm(at: 0)
        gate.add(1, time: 0.1, duration: 0.01)
        gate.add(2, time: 0.9, duration: 0.01)
        #expect(gate.confirm(at: 1).isEmpty)
        #expect(gate.confirm(at: 1.5).isEmpty)
    }
}
