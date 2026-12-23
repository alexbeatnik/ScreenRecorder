import AppKit
import ApplicationServices
import CoreMedia

/// Tells whether the user is muted in a Zoom, Google Meet or Teams call.
///
/// Calling apps usually keep the microphone open while muted, so its use alone says nothing.
/// The state is read from the app's own mute button instead, through macOS Accessibility.
final class MeetingMonitor: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case noPermission
        case noCall
        /// Something uses the microphone, but no known mute button has been seen yet.
        case unknown
        case muted
        case unmuted
    }

    private let queue = DispatchQueue(label: "recorder.meeting", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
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
        // The value of kAXTrustedCheckOptionPrompt, which Swift 6 doesn't allow to be read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func supports(_ pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return id == zoom || teams.contains(id) || browsers.contains(id)
    }

    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    func start(_ update: @escaping @Sendable (CallTracker.Observation) -> Void) {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.2, leeway: .milliseconds(15))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                update(self.check())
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
        exposed.values.forEach { Self.exposePages(of: $0, false) }
        exposed = [:]
    }

    private func check() -> CallTracker.Observation {
        // Date the check before AX calls. A slow or hung app must never renew an old decision.
        let time = Self.now
        guard AXIsProcessTrusted() else { return .init(.noPermission, at: time) }
        guard let inputs = CallInput.active() else { return .init(.unknown, at: time) }
        if inputs.isEmpty {
            forget()
            return .init(.noCall, at: time)
        }
        guard inputs.count == 1, let input = inputs.first,
              let app = NSRunningApplication(processIdentifier: input.app),
              let id = app.bundleIdentifier else { return .init(.unknown, at: time) }
        let states: [State]
        if id == Self.zoom {
            states = zoomStates(app)
        } else {
            states = webStates(app, isTeams: Self.teams.contains(id), deadline: time + CallTracker.timeout)
        }
        return CallTracker.check(inputs: inputs, buttons: states, at: time)
    }

    // MARK: - Labels

    /// Labels name the action, so "turn off microphone" means that it's on now.
    /// Meet and Teams follow the browser's or account's language, hence the translations.
    private static let mutedLabels = [
        "turn on microphone", "unmute mic", "unmute microphone", "unmute my mic", "unmute my microphone", "unmute my audio", "unmute audio",
        "увімкнути мікрофон", "ввімкнути мікрофон", "включить микрофон"
    ]
    private static let unmutedLabels = [
        "turn off microphone", "mute mic", "mute microphone", "mute my mic", "mute my microphone", "mute my audio", "mute audio",
        "вимкнути мікрофон", "выключить микрофон", "отключить микрофон"
    ]

    static func state(ofLabel label: String) -> State? {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Match the complete action, optionally followed by a keyboard shortcut.
        let parts = label.components(separatedBy: " (")
        if parts.count > 1 {
            guard parts.count == 2, parts[1].hasSuffix(")"),
                  ["⌘", "ctrl+", "ctrl +", "command+", "command +", "cmd+", "cmd +", "⌃"].contains(
                    where: parts[1].hasPrefix
                  ) else { return nil }
        }
        let action = parts[0]
        if mutedLabels.contains(action) || action == "unmute" && parts.count == 2 { return .muted }
        if unmutedLabels.contains(action) || action == "mute" && parts.count == 2 { return .unmuted }
        return nil
    }

    private static func state(ofButton button: AXUIElement) -> State? {
        var states: [State] = []
        for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
            guard let label: String = value(button, attribute) else { continue }
            if let state = state(ofLabel: label) {
                states.append(state)
            } else if let id: String = value(button, "AXDOMIdentifier"), id == "microphone-button" {
                if label.lowercased() == "unmute" { states.append(.muted) }
                if label.lowercased() == "mute" { states.append(.unmuted) }
            }
        }
        guard let state = states.first else { return nil }
        guard states.allSatisfy({ $0 == state }), value(button, kAXEnabledAttribute) == true else { return .unknown }
        return state
    }

    // MARK: - Zoom

    /// Zoom's menu bar has the mute command during a call, whichever window is in front.
    private func zoomStates(_ app: NSRunningApplication) -> [State] {
        guard let menuBar: AXUIElement = Self.value(Self.element(of: app), kAXMenuBarAttribute) else { return [] }
        var states: [State] = []

        // Zoom's own translations, so that every language it supports works.
        let bundle = app.bundleURL.flatMap(Bundle.init(url:))
        let language = bundle?.preferredLocalizations.first
            .flatMap { bundle?.path(forResource: $0, ofType: "lproj") }.flatMap(Bundle.init(path:))
        let mute = ["Mute audio", language?.localizedString(forKey: "Mute Audio", value: nil, table: nil)]
        let unmute = ["Unmute audio", language?.localizedString(forKey: "Unmute Audio", value: nil, table: nil)]

        for menu in Self.children(menuBar) {
            for item in Self.children(menu).flatMap(Self.children) {
                guard let title: String = Self.value(item, kAXTitleAttribute) else { continue }
                let state: State
                if unmute.contains(where: { $0?.caseInsensitiveCompare(title) == .orderedSame }) { state = .muted }
                else if mute.contains(where: { $0?.caseInsensitiveCompare(title) == .orderedSame }) { state = .unmuted }
                else { continue }
                states.append(Self.value(item, kAXEnabledAttribute) == true ? state : .unknown)
            }
        }
        return states
    }

    // MARK: - Web pages

    private func webStates(_ app: NSRunningApplication, isTeams: Bool, deadline: Double) -> [State] {
        let element = Self.element(of: app)
        if exposed[app.processIdentifier] == nil {
            exposed[app.processIdentifier] = element
            Self.exposePages(of: element, true)
        }
        // Re-read the current pages. A hidden tab may still have a readable old AX button.
        guard let windows: [AXUIElement] = Self.value(element, kAXWindowsAttribute) else { return [] }
        var pages: [AXUIElement] = []
        for window in windows {
            let complete = Self.visit(window, limit: 2_000, deadline: deadline) { element, role in
                guard role == "AXWebArea" else { return .goOn }
                if isTeams || Self.isMeeting(element) { pages.append(element) }
                return .skipChildren
            }
            guard complete else { return [] }
        }
        guard pages.count == 1, let page = pages.first else { return [] }
        var states: [State] = []
        let complete = Self.visit(page, limit: 8_000, deadline: deadline) { element, role in
            if role == kAXButtonRole || role == kAXCheckBoxRole, let state = Self.state(ofButton: element) {
                states.append(state)
                if states.count > 1 { return .stop }
            }
            return .goOn
        }
        return complete ? states : []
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

    private enum Step { case goOn, skipChildren, stop }

    /// Breadth-first; the limit keeps huge pages from blocking the checks.
    private static func visit(
        _ root: AXUIElement, limit: Int, deadline: Double, _ body: (AXUIElement, String) -> Step
    ) -> Bool {
        var elements = [root]
        var index = 0
        while index < elements.count, index < limit {
            guard now < deadline else { return false }
            let element = elements[index]
            index += 1
            switch body(element, value(element, kAXRoleAttribute) ?? "") {
            case .goOn: elements += children(element)
            case .skipChildren: break
            case .stop: return false
            }
        }
        return index == elements.count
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
}
