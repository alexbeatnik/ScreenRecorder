import Foundation

/// An active audio input and its owning application must agree with the visible call.
/// Never carry permission over from a previous observation.
enum CallTracker {
    struct Input: Hashable, Sendable {
        let app: pid_t
        let deviceID: String
    }

    struct Observation: Sendable {
        let state: MeetingMonitor.State
        let input: Input?
        let time: Double

        init(_ state: MeetingMonitor.State, at time: Double, input: Input? = nil) {
            self.state = state
            self.time = time
            self.input = state == .unmuted ? input : nil
        }

        func permits(_ current: Input?, now: Double) -> Bool {
            input != nil && input == current && now >= time && now - time < CallTracker.timeout
        }
    }

    static let timeout = 0.65

    static func check(inputs: Set<Input>, buttons: [MeetingMonitor.State], at time: Double) -> Observation {
        guard inputs.count == 1, let input = inputs.first, !input.deviceID.isEmpty, buttons.count == 1 else {
            return Observation(.unknown, at: time)
        }
        return Observation(buttons[0], at: time, input: input)
    }
}
