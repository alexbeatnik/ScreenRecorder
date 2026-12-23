/// Samples stay private until a later check confirms the same unmuted call.
/// Never flush an unconfirmed tail, even when the user presses Stop.
struct VoiceGate<Sample> {
    private var start: Double?
    private var lastCheck: Double?
    private var waiting: [(sample: Sample, time: Double, end: Double)] = []

    mutating func close() {
        start = nil
        lastCheck = nil
        waiting.removeAll()
    }

    mutating func add(_ sample: Sample, time: Double, duration: Double) {
        guard let start, let lastCheck, time >= start, duration > 0, duration.isFinite,
              time - lastCheck < CallTracker.timeout else { return }
        waiting.append((sample, time, time + duration))
    }

    mutating func confirm(at time: Double) -> [(sample: Sample, time: Double, end: Double)] {
        if let lastCheck, time <= lastCheck || time - lastCheck >= CallTracker.timeout { close() }
        if start == nil { start = time }
        lastCheck = time
        // Allow time for a delayed Accessibility update, including the end of each buffer.
        let ready = waiting.prefix { $0.end <= time - 0.3 }
        waiting.removeFirst(ready.count)
        return Array(ready)
    }
}
