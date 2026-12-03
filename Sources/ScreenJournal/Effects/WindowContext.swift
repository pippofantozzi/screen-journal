import AppKit
import ApplicationServices
import JournalCore

/// What the Accessibility API says about an app's focused window. Needs the Accessibility grant.
enum WindowContext {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Adds the app to the Accessibility list (first call shows the system prompt), then opens the pane.
    static func requestTrust() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// One element of the focused window, flattened: enough to find a page address or a chat header.
    struct Element {
        let depth: Int
        let role: String
        let text: String
        let url: String?
        let frame: CGRect
    }

    /// The focused window's folder, file or page; nil without the grant or when the app says nothing.
    /// Only browsers are walked for a page address: walking any other app costs it hundreds of calls a frame for nothing.
    static func place(of pid: pid_t) -> String? {
        guard isTrusted else { return nil }
        let browser = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(MeetingDetector.browserBundles.contains) ?? false
        guard let window = value(accessibleApp(pid, buildingTree: browser), kAXFocusedWindowAttribute) as! AXUIElement? else { return nil }
        if let document = document(of: window) {
            return Place.from(document: document, pageURL: nil, addressBar: nil, home: NSHomeDirectory())
        }
        guard browser else { return nil }
        let elements = elements(of: window, limit: 400, maxDepth: 12)
        let toolbarBottom = frame(of: window).minY + 160
        let page = elements.first { $0.role == "AXWebArea" && $0.url != nil }?.url
        let addressBar = elements.first { ["AXComboBox", "AXTextField"].contains($0.role) && $0.frame.minY < toolbarBottom && !$0.text.isEmpty }?.text
        return Place.from(document: nil, pageURL: page, addressBar: addressBar, home: NSHomeDirectory())
    }

    /// The element that takes typing in the frontmost app, e.g. a text field; nil without the grant.
    static func focusedElement() -> AXUIElement? {
        guard isTrusted, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        // Rare and asked for: worth Chromium's tree, so a highlight in Chrome or Slack is read without ⌘C.
        return value(accessibleApp(pid, buildingTree: true), kAXFocusedUIElementAttribute) as! AXUIElement?
    }

    /// Its highlighted text: "" when nothing is highlighted, nil when the app doesn't say.
    static func selectedText(of element: AXUIElement) -> String? {
        value(element, kAXSelectedTextAttribute) as? String
    }

    /// Chromium builds its tree only for a client that asks. Never `AXEnhancedUserInterface`: that puts Chromium and Electron
    /// apps in screen-reader mode for as long as they run, which slowed the whole Mac; Firefox pages go without an address.
    private static func accessibleApp(_ pid: pid_t, buildingTree: Bool) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        if buildingTree { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
        return app
    }

    /// Takes running apps out of the screen-reader mode earlier versions put every frontmost app in, unless VoiceOver wants it;
    /// browsers keep the light tree they're still asked for.
    static func releaseEnhancedInterface() {
        guard isTrusted, !NSWorkspace.shared.isVoiceOverEnabled else { return }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
            if !(app.bundleIdentifier.map(MeetingDetector.browserBundles.contains) ?? false) {
                AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            }
        }
    }

    /// The window's document (a file or folder, e.g. a terminal's working directory), as a URL string.
    static func document(of window: AXUIElement) -> String? {
        value(window, kAXDocumentAttribute) as? String
    }

    static func frame(of element: AXUIElement) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        if let v = value(element, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &origin) }
        if let v = value(element, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &size) }
        return CGRect(origin: origin, size: size)
    }

    /// Breadth-first, at most `limit` elements, so a huge page can't stall a tick.
    static func elements(of window: AXUIElement, limit: Int, maxDepth: Int = 30) -> [Element] {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var found: [Element] = []
        while !queue.isEmpty && found.count < limit {
            let (element, depth) = queue.removeFirst()
            let texts = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap { value(element, $0) as? String }
            let rawURL = value(element, kAXURLAttribute)
            let url = (rawURL as? URL)?.absoluteString ?? rawURL as? String
            found.append(Element(
                depth: depth, role: value(element, kAXRoleAttribute) as? String ?? "?",
                text: texts.filter { !$0.isEmpty }.joined(separator: " · "), url: url, frame: frame(of: element)
            ))
            guard depth < maxDepth else { continue }
            for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append((child, depth + 1)) }
        }
        return found
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var result: AnyObject?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
}
