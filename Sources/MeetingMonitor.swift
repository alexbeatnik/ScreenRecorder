import AppKit
import ApplicationServices
import CoreAudio

/// Tells whether the user is muted in a Zoom, Google Meet or Teams call.
///
/// Calling apps usually keep the microphone open while muted, so its use alone says nothing.
/// The state is read from the app's own mute button instead, through macOS Accessibility.
final class MeetingMonitor: @unchecked Sendable {
    enum State: Equatable {
        case noPermission
        case noCall
        /// Something uses the microphone, but no known mute button has been seen yet.
        case unknown
        case muted
        case unmuted
    }

    /// Called on a private queue after every check.
    var onUpdate: ((State) -> Void)?

    private let queue = DispatchQueue(label: "recorder.meeting", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
    private var lastKnown: State?
    private var webButtons: [AXUIElement] = []
    private var nextSearch = Date.distantPast
    /// Apps asked to expose their pages, by process.
    private var exposed: [pid_t: AXUIElement] = [:]

    private static let zoom = "us.zoom.xos"
    private static let teams = ["com.microsoft.teams2", "com.microsoft.teams"]
    private static let browsers = [
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac",
        "com.brave.Browser", "company.thebrowser.Browser", "com.operasoftware.Opera"
    ]
    private static let meetingHosts = [
        "meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"
    ]

    static func requestPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.25, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.onUpdate?(self.check())
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            forget()
        }
    }

    private func forget() {
        lastKnown = nil
        webButtons = []
        nextSearch = .distantPast
        exposed.values.forEach { Self.exposePages(of: $0, false) }
        exposed = [:]
    }

    private func check() -> State {
        guard AXIsProcessTrusted() else { return .noPermission }
        guard Self.anotherAppUsesMicrophone() else {
            forget()
            return .noCall
        }

        var states = [zoomState()].compactMap { $0 }
        var web = webButtons.compactMap(Self.state(ofButton:))
        if web.isEmpty, Date() >= nextSearch {
            // Walking a big page is slow, so searching takes at most a fifth of the time.
            let started = Date()
            webButtons = findWebButtons()
            nextSearch = Date().addingTimeInterval(4 * -started.timeIntervalSinceNow)
            web = webButtons.compactMap(Self.state(ofButton:))
        }
        states += web

        // A call in a background browser tab can't be read; it keeps the state it was left in.
        if !states.isEmpty { lastKnown = states.contains(.unmuted) ? .unmuted : .muted }
        return lastKnown ?? .unknown
    }

    // MARK: - Labels

    /// Labels name the action, so "turn off microphone" means that it's on now.
    /// Meet and Teams follow the browser's or account's language, hence the translations.
    private static let mutedLabels = [
        "turn on microphone", "unmute mic", "unmute my mic", "unmute my audio", "unmute audio", "unmute (",
        "увімкнути мікрофон", "ввімкнути мікрофон", "включить микрофон"
    ]
    private static let unmutedLabels = [
        "turn off microphone", "mute mic", "mute my mic", "mute my audio", "mute audio", "mute (",
        "вимкнути мікрофон", "выключить микрофон", "отключить микрофон"
    ]

    static func state(ofLabel label: String) -> State? {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mutedLabels.contains(where: label.hasPrefix) { return .muted }
        if unmutedLabels.contains(where: label.hasPrefix) { return .unmuted }
        return nil
    }

    private static func state(ofButton button: AXUIElement) -> State? {
        for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
            if let label: String = value(button, attribute), let state = state(ofLabel: label) { return state }
        }
        // Teams' own button may be labelled just "Mute", which elsewhere could mean another participant.
        if let id: String = value(button, "AXDOMIdentifier"), id == "microphone-button",
           let label: String = value(button, kAXDescriptionAttribute) ?? value(button, kAXTitleAttribute) {
            if label.lowercased().hasPrefix("unmute") { return .muted }
            if label.lowercased().hasPrefix("mute") { return .unmuted }
        }
        return nil
    }

    // MARK: - Zoom

    /// Zoom's menu bar has the mute command during a call, whichever window is in front.
    private func zoomState() -> State? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.zoom).first,
              let menuBar: AXUIElement = Self.value(Self.element(of: app), kAXMenuBarAttribute) else { return nil }

        // Zoom's own translations, so that every language it supports works.
        let bundle = app.bundleURL.flatMap(Bundle.init(url:))
        let language = bundle?.preferredLocalizations.first
            .flatMap { bundle?.path(forResource: $0, ofType: "lproj") }.flatMap(Bundle.init(path:))
        let mute = ["Mute audio", language?.localizedString(forKey: "Mute Audio", value: nil, table: nil)]
        let unmute = ["Unmute audio", language?.localizedString(forKey: "Unmute Audio", value: nil, table: nil)]

        for menu in Self.children(menuBar) {
            for item in Self.children(menu).flatMap(Self.children) {
                guard let title: String = Self.value(item, kAXTitleAttribute) else { continue }
                if unmute.contains(where: { $0?.caseInsensitiveCompare(title) == .orderedSame }) { return .muted }
                if mute.contains(where: { $0?.caseInsensitiveCompare(title) == .orderedSame }) { return .unmuted }
            }
        }
        return nil
    }

    // MARK: - Web pages

    private func findWebButtons() -> [AXUIElement] {
        var found: [AXUIElement] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier else { continue }
            let isTeams = Self.teams.contains(id)
            guard isTeams || Self.browsers.contains(id) else { continue }

            let element = Self.element(of: app)
            if exposed[app.processIdentifier] == nil {
                exposed[app.processIdentifier] = element
                Self.exposePages(of: element, true)
            }
            for window in Self.value(element, kAXWindowsAttribute) as [AXUIElement]? ?? [] {
                for page in Self.webAreas(in: window) where isTeams || Self.isMeeting(page) {
                    if let button = Self.muteButton(in: page) { found.append(button) }
                }
            }
        }
        return found
    }

    /// Chromium hides page contents from Accessibility until asked, and shows them about two seconds later.
    /// It may report an error and still comply, so the result isn't checked.
    private static func exposePages(of app: AXUIElement, _ on: Bool) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, on as CFBoolean)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, on as CFBoolean)
    }

    private static func isMeeting(_ page: AXUIElement) -> Bool {
        guard let url: URL = value(page, "AXURL"), let host = url.host()?.lowercased() else { return false }
        return meetingHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Pages inside a window, without looking into the pages themselves.
    private static func webAreas(in window: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = []
        visit(window, limit: 2_000) { element, role in
            if role == "AXWebArea" { result.append(element) }
            return role == "AXWebArea" ? .skipChildren : .goOn
        }
        return result
    }

    private static func muteButton(in page: AXUIElement) -> AXUIElement? {
        var result: AXUIElement?
        visit(page, limit: 8_000) { element, role in
            if role == kAXButtonRole || role == kAXCheckBoxRole, state(ofButton: element) != nil {
                result = element
                return .stop
            }
            return .goOn
        }
        return result
    }

    private enum Step { case goOn, skipChildren, stop }

    /// Breadth-first; the limit keeps huge pages from blocking the checks.
    private static func visit(_ root: AXUIElement, limit: Int, _ body: (AXUIElement, String) -> Step) {
        var elements = [root]
        var index = 0
        while index < elements.count, index < limit {
            let element = elements[index]
            index += 1
            switch body(element, value(element, kAXRoleAttribute) ?? "") {
            case .goOn: elements += children(element)
            case .skipChildren: break
            case .stop: return
            }
        }
    }

    // MARK: - Accessibility

    private static func element(of app: NSRunningApplication) -> AXUIElement {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        // A hung app must not hold up the checks for the default six seconds.
        AXUIElementSetMessagingTimeout(element, 0.5)
        return element
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) ?? []
    }

    private static func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    // MARK: - Microphone use

    private static func anotherAppUsesMicrophone() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }

        return processes.contains { process in
            audioProperty(process, kAudioProcessPropertyIsRunningInput, default: UInt32(0)) != 0
                && audioProperty(process, kAudioProcessPropertyPID, default: pid_t(0)) != getpid()
        }
    }

    private static func audioProperty<T: FixedWidthInteger>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, default defaultValue: T
    ) -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value = defaultValue
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : defaultValue
    }
}
