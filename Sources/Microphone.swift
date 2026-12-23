import AVFoundation

/// A recording owns a single microphone session. Only a fresh, matching call
/// observation can start it. Nothing reconnects automatically on device changes.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "recorder.microphone")
    private let audioQueue: DispatchQueue
    private let receive: @Sendable (CMSampleBuffer, Double) -> Void
    private let monitor = MeetingMonitor()
    private let onUpdate: @Sendable (MeetingMonitor.State, String?) -> Void
    private let lock = NSLock()
    private var generation = 0

    // sessionQueue only
    private var active: CallTracker.Input?
    private var lastCheck: Double?
    private var status: MeetingMonitor.State?
    private var problem: String?
    // audioQueue only
    private var gate = VoiceGate<CMSampleBuffer>()

    convenience init(track: AudioTrack, onUpdate: @escaping @Sendable (MeetingMonitor.State, String?) -> Void) {
        self.init(audioQueue: track.queue, receive: { sample, time in
            track.add(sample, from: .microphone, hostTime: time)
        }, onUpdate: onUpdate)
    }

    init(audioQueue: DispatchQueue, receive: @escaping @Sendable (CMSampleBuffer, Double) -> Void,
         onUpdate: @escaping @Sendable (MeetingMonitor.State, String?) -> Void) {
        self.audioQueue = audioQueue
        self.receive = receive
        self.onUpdate = onUpdate
        super.init()
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioTrack.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: audioQueue)
        session.addOutput(output)
    }

    func follow(_ enabled: Bool) {
        // Invalidate outstanding AX checks immediately, including a check in a hung app.
        let token = lock.withLock { generation += 1; return generation }
        sessionQueue.async { [self] in
            close()
            status = nil
            monitor.stop()
            guard enabled, isCurrent(token) else { return }
            monitor.start { [weak self] observation in
                self?.sessionQueue.async { [weak self] in
                    self?.apply(observation, token: token)
                }
            }
        }
    }

    func finish() {
        follow(false)
        sessionQueue.sync {}
        audioQueue.sync {}
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.withLock { generation == token }
    }

    private func report(_ state: MeetingMonitor.State, _ message: String? = nil) {
        guard state != status || message != problem else { return }
        status = state
        problem = message
        onUpdate(state, message)
    }

    private func close() {
        lastCheck = nil
        active = nil
        audioQueue.async { [self] in gate.close() }
        if session.isRunning || !session.inputs.isEmpty {
            session.stopRunning()
            session.inputs.forEach(session.removeInput)
        }
    }

    private func apply(_ check: CallTracker.Observation, token: Int) {
        guard isCurrent(token) else { return }
        guard let input = check.input else {
            close()
            report(check.state)
            return
        }
        if active != input || !session.isRunning ||
            lastCheck.map({ check.time - $0 >= CallTracker.timeout }) == true {
            close()
        }

        func verified() -> Bool {
            guard isCurrent(token), AXIsProcessTrusted(),
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                  let inputs = CallInput.active(), inputs.count == 1 else { return false }
            return check.permits(inputs.first, now: MeetingMonitor.now) && isCurrent(token)
        }

        guard verified() else {
            close()
            report(.unknown)
            return
        }

        if active == nil {
            // Never substitute the default microphone if the call's device disappears.
            guard let device = AVCaptureDevice(uniqueID: input.deviceID), device.isConnected,
                  device.uniqueID == input.deviceID, device.hasMediaType(.audio),
                  let source = try? AVCaptureDeviceInput(device: device), session.canAddInput(source) else {
                report(.unknown, "The call microphone is unavailable.")
                return
            }
            session.addInput(source)
            guard verified() else {
                close()
                report(.unknown)
                return
            }
            session.startRunning()
            guard session.isRunning, verified() else {
                close()
                report(.unknown)
                return
            }
            active = input
        }

        lastCheck = check.time
        audioQueue.async { [self] in
            guard isCurrent(token), check.permits(input, now: MeetingMonitor.now) else {
                gate.close()
                return
            }
            for item in gate.confirm(at: check.time) {
                receive(item.sample, item.time)
            }
        }
        report(.unmuted)
        // Independent of the AX queue. No new observations means no more audio.
        let remaining = max(0, check.time + CallTracker.timeout - MeetingMonitor.now)
        sessionQueue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.isCurrent(token), self.lastCheck == check.time else { return }
            self.close()
            self.report(.unknown)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let clock = session.synchronizationClock else { return }
        let time = CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock())
        guard time.isNumeric else { return }
        gate.add(sample, time: time.seconds, duration: Double(sample.numSamples) / Double(AudioTrack.sampleRate))
    }
}
