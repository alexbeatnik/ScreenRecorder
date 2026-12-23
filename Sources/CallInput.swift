import AppKit
import CoreAudio

/// Read-only Core Audio queries. Never infer ownership from the system default
/// or attribute a shared WebKit process to an arbitrary Safari window.
enum CallInput {
    static func active() -> Set<CallTracker.Input>? {
        guard let processes = objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else {
            return nil
        }
        var inputs = Set<CallTracker.Input>()
        for process in processes {
            guard let running = number(process, kAudioProcessPropertyIsRunningInput) else { return nil }
            guard running != 0 else { continue }
            guard let rawPID = number(process, kAudioProcessPropertyPID), let pid = pid_t(exactly: rawPID),
                  pid > 0 else { return nil }
            guard pid != getpid() else { continue }
            guard let owner = owner(of: pid) else { continue }
            guard let devices = objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput),
                  devices.count == 1, let device = devices.first, let uid = identifier(device) else { return nil }
            var mute = address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput)
            if AudioObjectHasProperty(device, &mute),
               number(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput) != 0 { return nil }
            inputs.insert(.init(app: owner, deviceID: uid))
        }
        return inputs
    }

    private static func owner(of pid: pid_t) -> pid_t? {
        if MeetingMonitor.supports(pid) { return pid }
        // Chromium and some calling apps capture audio in a helper process.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let parent = pid_t(exactly: info.pbi_ppid), MeetingMonitor.supports(parent) else { return nil }
        return parent
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func objects(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID]? {
        var property = address(selector, scope: scope)
        var size: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr else { return nil }
        if size == 0 { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &values) == noErr else { return nil }
        return Array(values.prefix(Int(size) / stride))
    }

    private static func number(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var property = address(selector, scope: scope)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private static func identifier(_ device: AudioObjectID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID, scope: kAudioObjectPropertyScopeGlobal)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }
}
