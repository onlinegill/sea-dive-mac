import ApplicationServices
import Foundation

struct CommandProblem: LocalizedError {
    let errorDescription: String?
    let safeToReplan: Bool
    init(_ message: String, safeToReplan: Bool = false) {
        errorDescription = message
        self.safeToReplan = safeToReplan
    }
}

// AX coordinates use the global, top-left display origin. The overlay converts them to AppKit.
struct DesktopTarget {
    let pid: pid_t
    let window: AXUIElement
    let title: String
    let element: AXUIElement
    let frame: CGRect
    let label: String
    let role: String
    let canPress: Bool
    var canFill = false

    func stillMatches(_ earlier: DesktopTarget, typing: Bool = false) -> Bool {
        pid == earlier.pid && CFEqual(window, earlier.window) && CFEqual(element, earlier.element)
            && title == earlier.title && role == earlier.role && label == earlier.label
            && frame == earlier.frame && (typing ? canFill && earlier.canFill : canPress && earlier.canPress)
    }

    func performPress() throws {
        guard canPress, AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
            throw CommandProblem("The app did not acknowledge the press. Check the window before retrying.")
        }
    }
}

enum DesktopAccessibility {
    static func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    static func focusedWindow(_ app: AXUIElement) throws -> AXUIElement {
        let value = read(app, kAXFocusedWindowAttribute) ?? read(app, kAXMainWindowAttribute)
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw CommandProblem("No focused window. Bring the target window forward and try again.")
        }
        let window = value as! AXUIElement
        guard read(window, kAXMinimizedAttribute) as? Bool != true else {
            throw CommandProblem("Restore the minimized window and try again.")
        }
        return window
    }

    static func bounds(_ item: AXUIElement) -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let origin = read(item, kAXPositionAttribute), CFGetTypeID(origin) == AXValueGetTypeID(),
              let extent = read(item, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(origin as! AXValue, .cgPoint, &point),
              AXValueGetValue(extent as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func name(_ element: AXUIElement, role: String, matching text: String) -> String? {
        var keys = [kAXTitleAttribute, kAXDescriptionAttribute]
        if role == "AXTextField" || role == "AXComboBox" { keys.append(kAXPlaceholderValueAttribute) }
        if role == "AXStaticText" { keys.append(kAXValueAttribute) }
        for key in keys {
            if let label = read(element, key) as? String, DesktopIntent.matches(label, text) { return label }
        }
        return nil
    }

    private static func pressable(_ item: AXUIElement, role: String) -> Bool {
        let buttons = ["AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton",
                       "AXDisclosureTriangle", "AXMenuButton"]
        var actions: CFArray?
        return buttons.contains(role) && read(item, kAXEnabledAttribute) as? Bool == true
            && AXUIElementCopyActionNames(item, &actions) == .success
            && (actions as? [String])?.contains(kAXPressAction) == true
    }

    // Do not read password values. Unknown attribute errors disqualify the field.
    static func canFill(_ item: AXUIElement, role: String, replacing expected: String? = nil) -> Bool {
        guard role == "AXTextField" || role == "AXTextArea",
              read(item, kAXEnabledAttribute) as? Bool != false,
              read(item, "AXProtectedContent") as? Bool != true else { return false }
        var subrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(item, kAXSubroleAttribute as CFString, &subrole)
        guard status == .attributeUnsupported || status == .noValue ||
              (status == .success && ["AXSearchField", "AXStandardTextArea", "AXUnknown"].contains(subrole as? String ?? ""))
        else { return false }
        var writable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(item, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue else { return false }
        let count = read(item, kAXNumberOfCharactersAttribute) as? Int
        if let expected {
            guard role == "AXTextArea", !expected.isEmpty,
                  count == nil || count == expected.utf16.count,
                  read(item, kAXHiddenAttribute) as? Bool != true,
                  let current = read(item, kAXValueAttribute) as? String else { return false }
            return matchesDraft(current, expected: expected)
        }
        if let count, count != 0 { return false }
        if let value = read(item, kAXValueAttribute) as? String { return value.isEmpty }
        return count == 0
    }

    static func matchesDraft(_ current: String, expected: String) -> Bool {
        !expected.isEmpty && current.utf8.elementsEqual(expected.utf8)
    }

    /// NSSearchField can expand, move, and reveal a clear button as focus
    /// arrives. Its identity, window, role and empty value still have to match.
    static func stableField(_ old: CGRect, _ now: CGRect, search: Bool) -> Bool {
        if old == now { return true }
        guard search, !old.isEmpty, !now.isEmpty, old.intersects(now) else { return false }
        return abs(old.midY - now.midY) <= max(old.height, now.height)
    }

    static func fill(_ target: DesktopTarget, with text: String, replacing expected: String? = nil) async throws {
        try await ActionBoundary.check()
        let field = target.element
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let changed = expected != nil ? DraftRevision.changed :
            CommandProblem("The field changed before typing. Refresh the controls and use the current empty field.",
                                     safeToReplan: true)
        let search = read(field, kAXSubroleAttribute) as? String == "AXSearchField"
        guard target.canFill, read(app, kAXFrontmostAttribute) as? Bool == true,
              canFill(field, role: target.role, replacing: expected) else { throw changed }
        if read(field, kAXFocusedAttribute) as? Bool != true {
            guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw CommandProblem("Couldn’t focus the field. Recheck the window and use another focus method.",
                                     safeToReplan: true)
            }
        }
        // No data has been sent yet. Allow focus animations to settle, but
        // never move a write to a newly created field or another window.
        let deadline = ContinuousClock.now + .milliseconds(750)
        while true {
            try await ActionBoundary.check()
            guard read(app, kAXFrontmostAttribute) as? Bool == true,
                  let current = try? focusedWindow(app), CFEqual(current, target.window) else { throw changed }
            if read(field, kAXFocusedAttribute) as? Bool == true,
               read(field, kAXRoleAttribute) as? String == target.role,
               !search || read(field, kAXSubroleAttribute) as? String == "AXSearchField",
               target.label.isEmpty || name(field, role: target.role, matching: target.label) == target.label,
               let rect = bounds(field), stableField(target.frame, rect, search: search),
               canFill(field, role: target.role, replacing: expected) { break }
            guard ContinuousClock.now < deadline else { throw changed }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await ActionBoundary.check()
        guard read(app, kAXFrontmostAttribute) as? Bool == true,
              read(field, kAXFocusedAttribute) as? Bool == true,
              let current = try? focusedWindow(app), CFEqual(current, target.window),
              canFill(field, role: target.role, replacing: expected) else { throw changed }
        try await ActionBoundary.check()
        let status = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
        // A field can update asynchronously. Read it again without ever
        // entering the same text twice, even if the IPC reply was lost.
        for delay in [0, 60, 150, 300] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            try Task.checkCancellation()
            if let value = read(field, kAXValueAttribute) as? String, value.utf8.elementsEqual(text.utf8) { return }
        }
        if expected == nil, [.attributeUnsupported, .actionUnsupported, .notImplemented, .invalidUIElement].contains(status),
           canFill(field, role: target.role) {
            throw CommandProblem("The field rejected the write and is still empty. Inspect the current controls.",
                                 safeToReplan: true)
        }
        throw CommandProblem("Couldn’t verify the text. Check the field before retrying.")
    }

    // Nonisolated so an unresponsive target application can't block the UI during the search.
    static func find(pid: pid_t, label: String?, typing: Bool = false) async throws -> DesktopTarget {
        try Task.checkCancellation()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let window = try focusedWindow(app)
        AXUIElementSetMessagingTimeout(window, 0.25)
        let title = (read(window, kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"
        guard let label else {
            return DesktopTarget(pid: pid, window: window, title: title, element: window,
                                 frame: bounds(window) ?? .zero, label: title, role: "AXWindow", canPress: false)
        }
        guard let visibleArea = bounds(window) else {
            throw CommandProblem("The app didn’t expose the window’s location to Accessibility.")
        }
        let tooLarge = CommandProblem("Couldn’t check the whole window. Narrow the view and try again.")
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var pending = [window]
        var visited = 0
        var found: DesktopTarget?
        while let item = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            guard visited <= 600, ProcessInfo.processInfo.systemUptime < deadline else { throw tooLarge }
            AXUIElementSetMessagingTimeout(item, 0.2)
            let role = read(item, kAXRoleAttribute) as? String ?? ""
            if !typing || role == "AXTextField" || role == "AXTextArea",
               let exact = name(item, role: role, matching: label),
               let frame = bounds(item), visibleArea.intersects(frame) {
                guard found == nil else {
                    throw CommandProblem("Several controls match “\(label)”. Narrow the view to a single match.")
                }
                found = DesktopTarget(pid: pid, window: window, title: title, element: item,
                                      frame: frame, label: exact, role: role, canPress: pressable(item, role: role),
                                      canFill: typing && canFill(item, role: role))
            }
            if let children = (read(item, kAXVisibleChildrenAttribute) ?? read(item, kAXChildrenAttribute)) as? [AXUIElement] {
                guard children.count + visited + pending.count <= 600 else { throw tooLarge }
                pending.append(contentsOf: children)
            }
        }
        guard let found else {
            throw CommandProblem("No visible control named “\(label)” in “\(title)”. Try the exact Accessibility label.")
        }
        // A long traversal can outlive its first match. Check that exact element once
        // more before handing it back for highlighting or a previously approved press.
        try Task.checkCancellation()
        guard CFEqual(try focusedWindow(app), window),
              read(found.element, kAXRoleAttribute) as? String == found.role,
              name(found.element, role: found.role, matching: label) == found.label,
              bounds(found.element) == found.frame,
              pressable(found.element, role: found.role) == found.canPress,
              !typing || canFill(found.element, role: found.role) == found.canFill else {
            throw CommandProblem("The window or control changed during lookup. Ask again.")
        }
        return found
    }
}
