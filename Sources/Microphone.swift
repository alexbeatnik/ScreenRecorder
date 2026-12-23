import AVFoundation

/// Can be switched on and off, and muted, while a recording is running.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "recorder.microphone")
    private let track: AudioTrack
    private var observers: [NSObjectProtocol] = []
    // Used on `sessionQueue` only.
    private var isOn = false
    private var deviceID: String?
    // Used on the track's queue only.
    private var isMuted = false
    private var waiting: [(sample: CMSampleBuffer, time: Double)] = []
    /// Mute changes are noticed a little late, so sound waits this long before it counts.
    private static let muteDelay = 0.6

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        ).devices
    }

    init(track: AudioTrack) {
        self.track = track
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
        output.setSampleBufferDelegate(self, queue: track.queue)
        session.addOutput(output)

        // Headphones come and go during a long call; the voice must not silently disappear.
        let center = NotificationCenter.default
        let changes: [(Notification.Name, Any?)] = [
            (AVCaptureDevice.wasConnectedNotification, nil),
            (AVCaptureDevice.wasDisconnectedNotification, nil),
            (AVCaptureSession.runtimeErrorNotification, session)
        ]
        observers = changes.map { name, object in
            center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                // Gives the system a moment to pick its new default microphone.
                self?.sessionQueue.asyncAfter(deadline: .now() + 1) { self?.connect() }
            }
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// `deviceID` nil means the system's default microphone.
    func start(deviceID: String?) {
        sessionQueue.async { [self] in
            isOn = true
            self.deviceID = deviceID
            connect()
        }
    }

    /// While muted the microphone stays open, so that no words are lost after unmuting.
    func setMuted(_ muted: Bool) {
        track.queue.async { [self] in
            guard muted != isMuted else { return }
            // The change happened up to `muteDelay` ago; what still waits was said after it.
            isMuted = muted
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            isOn = false
            session.stopRunning()
            track.queue.async { self.waiting = [] }
        }
    }

    /// Uses the chosen microphone, or the default one while the chosen one is missing.
    private func connect() {
        guard isOn else { return }
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .audio)
        let current = (session.inputs.first as? AVCaptureDeviceInput)?.device
        if let device, device != current || !device.isConnected {
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.addInput(input)
            }
            session.commitConfiguration()
        }
        if !session.inputs.isEmpty, !session.isRunning { session.startRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        var time = sample.presentationTimeStamp
        if let clock = session.synchronizationClock {
            time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
        }
        waiting.append((sample, time.seconds))
        while let first = waiting.first, time.seconds - first.time > Self.muteDelay {
            waiting.removeFirst()
            if !isMuted { track.add(first.sample, from: .microphone, hostTime: first.time) }
        }
    }
}
