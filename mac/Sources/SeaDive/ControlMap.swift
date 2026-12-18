import AppKit
import ApplicationServices

/// The model receives only the descriptions. Live AX references never leave this process.
struct ControlInfo: Codable, Equatable {
    let id: Int
    let role: String
    let label: String
    let rect: [Int]
    let actions: [String]
    let state: String?

    var isSearch: Bool {
        role == "AXTextField" && (state?.contains("search field") == true ||
            label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "search")
    }
}

/// A prompt is a temporary part of the current app, not a new goal. Only its
/// descriptions go to the planner. Keep the owning AX element local.
struct TaskDialog: Encodable, Hashable {
    enum Kind: String, Encodable { case sheet, dialog, alert, system, web }
    let kind: Kind
    let title: String
    var message = ""

    static func identify(role: String, subrole: String?, modal: Bool, aria: String?) -> Kind? {
        if role == "AXSheet" { return .sheet }
        if subrole == "AXSystemDialog" { return .system }
        if ["AXAlert", "AXAlertDialog"].contains(role) || subrole == "AXAlert" { return .alert }
        if ["AXApplicationDialog", "AXApplicationAlertDialog"].contains(subrole ?? "") ||
           ["alertdialog", "dialog"].contains(aria?.lowercased() ?? "") { return .web }
        if role == "AXDialog" || subrole == "AXDialog" || modal { return .dialog }
        return nil
    }

    static func inspect(_ element: AXUIElement, role: String) -> TaskDialog? {
        guard ["AXSheet", "AXWindow", "AXGroup", "AXDialog", "AXAlert", "AXAlertDialog"].contains(role) else { return nil }
        func read(_ key: String) -> CFTypeRef? { DesktopAccessibility.read(element, key) }
        let web = role == "AXGroup"
        guard let kind = identify(role: role, subrole: read(kAXSubroleAttribute) as? String,
                                  modal: read("AXModal") as? Bool == true,
                                  aria: web ? read("AXARIARole") as? String : nil),
              read(kAXHiddenAttribute) as? Bool != true,
              read("AXProtectedContent") as? Bool != true else { return nil }
        let title = read(kAXTitleAttribute) as? String ?? read(kAXDescriptionAttribute) as? String ?? ""
        return TaskDialog(kind: kind, title: String(title.prefix(120)))
    }
}

/// The IPC result alone cannot distinguish a lost reply from a delivered
/// action that opened a modal window. Never send a second action on timeout.
struct UnacknowledgedControl: LocalizedError {
    let status: AXError
    var wasRejected: Bool {
        [.attributeUnsupported, .actionUnsupported, .notImplemented, .invalidUIElement].contains(status)
    }
    var errorDescription: String? {
        if wasRejected { return "The app rejected this Accessibility operation (\(status.rawValue))." }
        return "The app didn’t acknowledge the action (Accessibility \(status.rawValue))."
    }
}

struct ControlMap {
    struct Node {
        let info: ControlInfo
        let element: AXUIElement
        let frame: CGRect
    }
    let pid: pid_t
    let name: String
    let window: AXUIElement?
    let nodes: [Node]
    let limited: Bool
    var windowTitle: String = ""
    var hasProtectedFields = false
    var expandedMenu: String?
    var dialog: TaskDialog?
    var dialogRoot: AXUIElement?
    var revision: (draft: DraftRevision, target: DraftRevision.Target)?

    func sameDialog(as other: ControlMap) -> Bool {
        guard dialog == other.dialog else { return false }
        switch (dialogRoot, other.dialogRoot) {
        case (nil, nil): return true
        case (.some(let a), .some(let b)): return CFEqual(a, b)
        default: return false
        }
    }

    /// Only a definitively rejected button operation may use the other
    /// advertised method. A changed target, timeout or consumed press is final.
    func alternativeButton(to step: MacStep, rejectedWith status: AXError,
                           previous: ControlMap, available: [ControlInfo]) -> MacStep? {
        guard [.attributeUnsupported, .actionUnsupported, .notImplemented].contains(status),
              ["click", "AXPress"].contains(step.action),
              pid == previous.pid, !hasProtectedFields, !previous.hasProtectedFields,
              sameDialog(as: previous), dialog?.kind != .system,
              let id = step.id, nodes.indices.contains(id), previous.nodes.indices.contains(id),
              available.indices.contains(id), available[id].id == id else { return nil }
        switch (window, previous.window) {
        case (nil, nil): break
        case (let a?, let b?) where CFEqual(a, b): break
        default: return nil
        }
        let old = previous.nodes[id], new = nodes[id]
        let method = step.action == "click" ? "AXPress" : "click"
        guard new.info.role == "AXButton", new.info.id == id, new.info == old.info,
              new.frame == old.frame, CFEqual(old.element, new.element),
              new.info.actions.contains(step.action), new.info.actions.contains(method),
              !available[id].actions.contains(step.action), available[id].actions.contains(method)
        else { return nil }
        return MacStep(action: method, id: id, value: "", milestone: step.milestone)
    }

    func changedAfterInput(from prior: ControlMap) -> Bool {
        guard pid == prior.pid else { return false }
        if !sameDialog(as: prior) { return true }
        // Compare the contents and enabled state, ignoring window movement
        // and reordered element IDs. An empty map can mean the app is busy.
        guard !nodes.isEmpty, !limited, !prior.limited else { return false }
        func evidence(_ map: ControlMap) -> [String] {
            map.nodes.compactMap { node in
                let item = node.info
                guard ["AXStaticText", "AXHeading", "AXButton", "AXCheckBox", "AXRadioButton", "AXTab"].contains(item.role) else { return nil }
                return [item.role, item.label, item.state ?? ""].joined(separator: "\u{1f}")
            }.sorted()
        }
        return evidence(self) != evidence(prior)
    }

    // A sheet can be a child of the window while the parent still has focus.
    // A web dialog can be much deeper than the normal control traversal budget.
    private static func focusedDialog(app: AXUIElement, window: AXUIElement?) -> (AXUIElement, TaskDialog)? {
        guard let window else { return nil }
        func asElement(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        func dialog(_ item: AXUIElement) -> TaskDialog? {
            guard let role = DesktopAccessibility.read(item, kAXRoleAttribute) as? String else { return nil }
            return TaskDialog.inspect(item, role: role)
        }
        if let sheets = DesktopAccessibility.read(window, "AXSheets") as? [AXUIElement] {
            for sheet in sheets.prefix(4) {
                if let kind = dialog(sheet) { return (sheet, kind) }
            }
        }
        var next = asElement(DesktopAccessibility.read(app, kAXFocusedUIElementAttribute))
        var inside: (AXUIElement, TaskDialog)?
        let deadline = ContinuousClock.now + .milliseconds(300)
        for _ in 0..<32 {
            guard let item = next, ContinuousClock.now < deadline else { break }
            if CFEqual(item, window) { break }
            if inside == nil, let kind = dialog(item) { inside = (item, kind) }
            next = asElement(DesktopAccessibility.read(item, kAXParentAttribute))
        }
        if let next, CFEqual(next, window), let inside { return inside }
        if let kind = dialog(window) { return (window, kind) }
        return nil
    }

    private static func label(of item: AXUIElement, editable: Bool) -> String {
        let keys = editable ? [kAXTitleAttribute, kAXPlaceholderValueAttribute] :
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
        if !editable, DesktopAccessibility.read(item, kAXRoleAttribute) as? String == "AXStaticText",
           let value = DesktopAccessibility.read(item, kAXValueAttribute) as? String, !value.isEmpty {
            return String(value.prefix(100))
        }
        let label = keys.lazy.compactMap { DesktopAccessibility.read(item, $0) as? String }.first { !$0.isEmpty } ?? ""
        if !label.isEmpty || editable { return String(label.prefix(100)) }
        guard let role = DesktopAccessibility.read(item, kAXRoleAttribute) as? String,
              ["AXRow", "AXCell", "AXButton"].contains(role) else { return "" }
        // Some lists expose a clickable row and a separate static label inside
        // its cell. Preserve the row's own actions and read only visible labels.
        var remaining = 10
        func visibleLabel(_ parent: AXUIElement, depth: Int) -> String? {
            guard depth > 0, remaining > 0,
                  let children = (DesktopAccessibility.read(parent, kAXVisibleChildrenAttribute) ??
                    DesktopAccessibility.read(parent, kAXChildrenAttribute)) as? [AXUIElement] else { return nil }
            for child in children {
                guard remaining > 0 else { return nil }
                remaining -= 1
                guard let type = DesktopAccessibility.read(child, kAXRoleAttribute) as? String,
                      ["AXCell", "AXGroup", "AXStaticText", "AXHeading"].contains(type),
                      DesktopAccessibility.read(child, kAXHiddenAttribute) as? Bool != true,
                      DesktopAccessibility.read(child, "AXProtectedContent") as? Bool != true,
                      DesktopAccessibility.read(child, kAXSubroleAttribute) as? String != "AXSecureTextField" else { continue }
                if type == "AXStaticText" || type == "AXHeading" {
                    let text = Self.label(of: child, editable: false)
                    if !text.isEmpty { return text }
                } else if let text = visibleLabel(child, depth: depth - 1) { return text }
            }
            return nil
        }
        return visibleLabel(item, depth: 3) ?? ""
    }

    // Some browsers and web-based desktop apps expose only their toolbar until
    // an accessibility client requests the page tree. Limit the request to this
    // process, and only use attributes the app advertises as writable.
    private static func preparePageTree(_ app: AXUIElement, pid: pid_t) async throws {
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        var keys = ["AXManualAccessibility"]
        if ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
            "com.vivaldi.Vivaldi", "org.chromium.Chromium"].contains(bundle) {
            keys.append("AXEnhancedUserInterface")
        }
        for key in keys {
            var writable: DarwinBoolean = false
            guard AXUIElementIsAttributeSettable(app, key as CFString, &writable) == .success,
                  writable.boolValue else { continue }
            if DesktopAccessibility.read(app, key) as? Bool == true { return }
            try Task.checkCancellation()
            if AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanTrue) == .success {
                try await Task.sleep(for: .milliseconds(100))
                return
            }
        }
    }

    static func inspect(pid: pid_t, name: String, expandedMenu: String? = nil) async throws -> ControlMap {
        guard AXIsProcessTrusted() else { throw CommandProblem("Allow SeaDive in Privacy & Security → Accessibility.") }
        guard !["bitwarden","passwords","1password","keychain access"].contains(name.lowercased()) else {
            throw CommandProblem("Password managers are excluded from control maps.")
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        try await preparePageTree(app, pid: pid)
        let window = try? DesktopAccessibility.focusedWindow(app)
        let focused = focusedDialog(app: app, window: window)
        var dialogRoot = focused?.0
        var dialog = focused?.1
        var area = (dialogRoot ?? window).flatMap(DesktopAccessibility.bounds)
        var queue: [AXUIElement] = []
        func push(_ value: CFTypeRef?) {
            if let value, CFGetTypeID(value) == AXUIElementGetTypeID() { queue.append(value as! AXUIElement) }
        }
        push(dialogRoot ?? window)
        // Focused editors must survive the traversal budget of large lists.
        // Keep background windows and the parent of a sheet out of this path.
        if dialog == nil, let window, let value = DesktopAccessibility.read(app, kAXFocusedUIElementAttribute),
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            let focused = value as! AXUIElement
            if let owner = DesktopAccessibility.read(focused, kAXWindowAttribute), CFEqual(owner, window),
               let role = DesktopAccessibility.read(focused, kAXRoleAttribute) as? String,
               ["AXTextField", "AXTextArea"].contains(role) { push(focused) }
        }
        if dialog == nil { push(DesktopAccessibility.read(app, kAXMenuBarAttribute)) }
        if dialog == nil, let windows = DesktopAccessibility.read(app, kAXWindowsAttribute) as? [AXUIElement] {
            if window == nil { queue += windows.prefix(4) } // Other windows crowd out page controls; focused window only.
        }
        var protectedFields = false
        var emptySearchButtons = Set<AXUIElement>()
        var nodes = [Node]()
        var visited = Set<AXUIElement>()
        var cursor = 0
        let deadline = ContinuousClock.now + .seconds(3)
        while cursor < queue.count && cursor < 2000 && nodes.count < 280 && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let item = queue[cursor]
            cursor += 1
            guard visited.insert(item).inserted, !emptySearchButtons.contains(item) else { continue }
            AXUIElementSetMessagingTimeout(item, 0.12)
            func read(_ attr: String) -> CFTypeRef? { DesktopAccessibility.read(item, attr) }
            guard let role = read(kAXRoleAttribute) as? String, read("AXHidden") as? Bool != true else { continue }
            if read(kAXSubroleAttribute) as? String == "AXSecureTextField" ||
               role == "AXSecureTextField" || read("AXProtectedContent") as? Bool == true {
                protectedFields = true
                continue
            }
            let otherWindow = role == "AXWindow" && (window.map { !CFEqual($0, item) } ?? true)
            // When the focused element stays in the parent, a visible sheet may
            // be discovered during traversal. Drop all background candidates.
            if !otherWindow, dialogRoot.map({ !CFEqual($0, item) }) ?? true,
               let scope = TaskDialog.inspect(item, role: role),
               let frame = DesktopAccessibility.bounds(item), area?.intersects(frame) != false {
                dialog = scope
                dialogRoot = item
                area = frame
                nodes.removeAll()
                queue.removeAll()
                cursor = 0
                protectedFields = false
            }
            // Closed menu children can have zero bounds and crowd out window controls.
            if !otherWindow, role != "AXMenuBarItem", queue.count < 2000,
               let children = (read(kAXVisibleChildrenAttribute) ?? read(kAXChildrenAttribute)) as? [AXUIElement] {
                // Give webpage content a chance before a large list of
                // toolbar controls consumes the inspection budget.
                let next = children.prefix(2000 - queue.count)
                if role == "AXWebArea" {
                    queue.insert(contentsOf: next, at: cursor)
                } else {
                    queue += next
                }
            }
            guard let frame = DesktopAccessibility.bounds(item) ?? (role == "AXMenuBarItem" ? .zero : nil),
                  role.hasPrefix("AXMenu") || role == "AXWindow" || area?.intersects(frame) != false else { continue }
            let editable = ["AXTextField","AXTextArea","AXComboBox"].contains(role)
            let label = Self.label(of: item, editable: editable)
            var acts = [String]()
            var raw: CFArray?
            if read(kAXEnabledAttribute) as? Bool != false,
               AXUIElementCopyActionNames(item, &raw) == .success, let available = raw as? [String] {
                acts = available.filter { ["AXPress","AXShowMenu","AXRaise","AXIncrement","AXDecrement","AXConfirm","AXPick","AXScrollToVisible"].contains($0) }
            }
            if role == "AXMenuBarItem" {
                guard Self.canInspectMenu(label), read(kAXEnabledAttribute) as? Bool != false else { continue }
                acts = ["inspectMenu"]
            } else if editable || !label.isEmpty || !acts.isEmpty { acts.append("circle") }
            if editable && DesktopAccessibility.canFill(item, role: role) { acts.append("fill") }
            if role == "AXScrollArea" { acts += ["scrollDown","scrollUp"] }
            if ["AXButton","AXLink","AXRadioButton","AXCheckBox","AXRow","AXCell","AXTab","AXTextField","AXTextArea","AXMenuItem","AXPopUpButton","AXImage","AXDisclosureTriangle"].contains(role),
               read(kAXEnabledAttribute) as? Bool != false {
                acts += ["click","doubleClick","rightClick"]
            }
            guard !acts.isEmpty || !label.isEmpty else { continue }
            let interactive = acts.contains { $0 != "circle" }
            if nodes.count >= 160, !interactive,
               ["AXStaticText","AXHeading","AXImage","AXGroup"].contains(role) { continue }
            let state: String?
            if read(kAXEnabledAttribute) as? Bool == false {
                state = "disabled"
            } else if editable {
                let search = read(kAXSubroleAttribute) as? String == "AXSearchField"
                let focused = read(kAXFocusedAttribute) as? Bool == true
                let writable = acts.contains("fill")
                // Empty NSSearchFields can expose an inactive clear button.
                // Exclude only the field's own clear control, never a dialog's Cancel.
                if search, writable, let clear = read(kAXCancelButtonAttribute),
                   CFGetTypeID(clear) == AXUIElementGetTypeID() {
                    emptySearchButtons.insert(clear as! AXUIElement)
                }
                let summary = search ? (writable ? "empty search field" : "search field, fill unavailable")
                    : (writable ? "empty and writable" : "fill unavailable")
                state = summary + (focused ? ", focused" : "")
            } else if ["AXCheckBox", "AXRadioButton", "AXSlider"].contains(role) {
                state = (read(kAXValueAttribute) as? NSNumber)?.stringValue
            } else if ["AXRow", "AXCell", "AXTab", "AXButton"].contains(role),
                      read(kAXSelectedAttribute) as? Bool == true {
                state = "selected"
            } else {
                state = nil
            }
            let info = ControlInfo(id: nodes.count, role: role, label: label,
                                   rect: [frame.minX,frame.minY,frame.width,frame.height].map { Int(max(-1e6, min(1e6, $0.rounded()))) },
                                   actions: acts, state: state)
            nodes.append(Node(info: info, element: item, frame: frame))
        }
        var limited = cursor < queue.count || queue.count == 2000
        if let expandedMenu {
            let matches = nodes.filter { $0.info.actions.contains("inspectMenu") && $0.info.label == expandedMenu }
            if matches.count == 1, let root = matches.first {
                limited = try appendCommands(from: root, nodes: &nodes) || limited
            }
        }
        if dialog != nil {
            dialog?.message = nodes.compactMap { node in
                ["AXStaticText", "AXHeading"].contains(node.info.role) ? node.info.label : nil
            }.prefix(4).joined(separator: " · ")
        }
        let windowTitle = window.flatMap { DesktopAccessibility.read($0, kAXTitleAttribute) as? String } ?? ""
        return ControlMap(pid: pid, name: name, window: window, nodes: nodes,
                          limited: limited, windowTitle: windowTitle, hasProtectedFields: protectedFields,
                          expandedMenu: expandedMenu, dialog: dialog, dialogRoot: dialogRoot)
    }

    static func canInspectMenu(_ title: String) -> Bool {
        let label = title.lowercased()
        let privateMenus = ["recent", "history", "bookmark", "favorite", "favourite", "services",
                            "window", "password", "profile", "share", "contact", "clipboard", "apple"]
        return !label.isEmpty && !privateMenus.contains(where: label.contains)
    }

    // Read the requested menu without opening it. Recheck its exact AX elements before invoking a command.
    private static func appendCommands(from root: Node, nodes: inout [Node]) throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        var remaining = 64
        func children(_ item: AXUIElement) -> [AXUIElement] {
            DesktopAccessibility.read(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        func visit(_ parent: AXUIElement, path: [String]) throws -> Bool {
            guard let menu = children(parent).first,
                  DesktopAccessibility.read(menu, kAXRoleAttribute) as? String == "AXMenu" else { return false }
            for item in children(menu) {
                try Task.checkCancellation()
                guard remaining > 0, ContinuousClock.now < deadline else { return true }
                remaining -= 1
                guard DesktopAccessibility.read(item, kAXRoleAttribute) as? String == "AXMenuItem",
                      DesktopAccessibility.read(item, kAXHiddenAttribute) as? Bool != true,
                      let title = DesktopAccessibility.read(item, kAXTitleAttribute) as? String,
                      canInspectMenu(title), title.count <= 90,
                      title.rangeOfCharacter(from: .controlCharacters) == nil,
                      !title.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { continue }
                let enabled = DesktopAccessibility.read(item, kAXEnabledAttribute) as? Bool == true
                let next = path + [title]
                if !children(item).isEmpty {
                    if enabled, path.count < 3, try visit(item, path: next) { return true }
                    continue
                }
                var raw: CFArray?
                let press = enabled && AXUIElementCopyActionNames(item, &raw) == .success &&
                    (raw as? [String])?.contains("AXPress") == true
                let checked = !(DesktopAccessibility.read(item, kAXMenuItemMarkCharAttribute) as? String ?? "").isEmpty
                let info = ControlInfo(id: nodes.count, role: "AXMenuItem", label: next.joined(separator: " → "),
                                       rect: [0,0,0,0], actions: press ? ["AXPress"] : [],
                                       state: enabled ? (checked ? "selected" : "enabled") : "disabled")
                nodes.append(Node(info: info, element: item, frame: .zero))
            }
            return false
        }
        return try visit(root.element, path: [root.info.label])
    }

    func match(_ original: Node) throws -> Node {
        guard let node = nodes.first(where: { CFEqual($0.element, original.element) }),
              node.info.role == original.info.role, node.info.label == original.info.label,
              node.frame == original.frame, node.info.state == original.info.state else {
            throw CommandProblem("The target changed. Ask again to refresh the control map.", safeToReplan: true)
        }
        return node
    }

    // Resolve a phrase locally. Never include document text or secure fields in the map.
    private func circleTarget(_ phrase: String, in node: Node) throws -> (CGRect, CFRange?) {
        guard !phrase.isEmpty else { return (node.frame, nil) }
        let element = node.element
        guard ["AXTextArea","AXTextField"].contains(node.info.role),
              DesktopAccessibility.read(element, kAXSubroleAttribute) as? String != "AXSecureTextField",
              DesktopAccessibility.read(element, "AXProtectedContent") as? Bool != true,
              let text = DesktopAccessibility.read(element, kAXValueAttribute) as? String,
              let range = text.range(of: phrase, options: .caseInsensitive) else {
            throw CommandProblem("Couldn’t locate that phrase in this field.")
        }
        let utf16 = NSRange(range, in: text)
        let span = CFRange(location: utf16.location, length: utf16.length)
        guard let rect = Self.rangeBounds(span, in: element), rect.intersects(node.frame) else {
            throw CommandProblem("This app didn’t expose visible text bounds.")
        }
        return (rect, span)
    }

    private static func rangeBounds(_ range: CFRange, in element: AXUIElement) -> CGRect? {
        var span = range
        var value: CFTypeRef?
        var rect = CGRect.zero
        guard let argument = AXValueCreate(.cfRange, &span),
              AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, argument, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty else { return nil }
        return rect
    }

    // Check just the original window, element and text range off the main actor.
    // Do not rescan the app, read the entire document or send another model request.
    private static func circleIsCurrent(pid: pid_t, window: AXUIElement, frame: CGRect, node: Node?,
                                        rect: CGRect, range: CFRange?, phrase: String) async -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let focused = try? DesktopAccessibility.focusedWindow(app), CFEqual(window, focused),
              DesktopAccessibility.bounds(focused) == frame, frame.intersects(rect) else { return false }
        guard let node else { return true }
        let item = node.element
        guard DesktopAccessibility.bounds(item) == node.frame,
              DesktopAccessibility.read(item, kAXHiddenAttribute) as? Bool != true,
              DesktopAccessibility.read(item, kAXSubroleAttribute) as? String != "AXSecureTextField",
              DesktopAccessibility.read(item, "AXProtectedContent") as? Bool != true else { return false }
        guard var span = range else {
            let editable = ["AXTextField", "AXTextArea", "AXComboBox"].contains(node.info.role)
            return label(of: item, editable: editable) == node.info.label
        }
        var value: CFTypeRef?
        guard rangeBounds(span, in: item) == rect, let argument = AXValueCreate(.cfRange, &span),
              AXUIElementCopyParameterizedAttributeValue(item, kAXStringForRangeParameterizedAttribute as CFString,
                                                        argument, &value) == .success,
              let current = value as? String else { return false }
        return current.caseInsensitiveCompare(phrase) == .orderedSame
    }

    @MainActor
    private func mark(_ rect: CGRect, on circle: CircleOverlay, node: Node? = nil,
                      range: CFRange? = nil, phrase: String = "", sample: VisualMarkerSample? = nil) throws {
        guard let window, let frame = DesktopAccessibility.bounds(window), frame.intersects(rect) else {
            throw CommandProblem("The target is outside the active window.")
        }
        let owner = pid
        try ActionBoundary.check()
        // A system unable to stream tiny window crops can still show a brief
        // cue after the full preflight has verified the reviewed location.
        let lifetime: Duration = node != nil ? .seconds(6) : (sample != nil ? .milliseconds(3500) : .milliseconds(1200))
        try circle.show(rect, owner: owner, lifetime: lifetime) {
            guard await Self.circleIsCurrent(pid: owner, window: window, frame: frame, node: node,
                                             rect: rect, range: range, phrase: phrase) else { return false }
            guard let sample else { return true }
            return await sample.unchanged()
        }
    }

    /// App activation and sheet animations can briefly unset the focused
    /// window. Wait for the reviewed window without activating another app
    /// or moving a pending input to a replacement document.
    @MainActor
    func revalidateWindow(timeout: Duration = .milliseconds(1500), isFront: () -> Bool,
                          inspect: () async throws -> ControlMap) async throws -> ControlMap {
        let deadline = ContinuousClock.now + timeout
        repeat {
            try ActionBoundary.check()
            if isFront() {
                let fresh: ControlMap
                do { fresh = try await inspect() }
                catch {
                    // The user's correction may itself have changed focus.
                    // No input was sent, so let it supersede a stale read.
                    try ActionBoundary.check()
                    throw error
                }
                try ActionBoundary.check()
                guard fresh.pid == pid else { throw CommandProblem("The original app closed. Nothing was sent.") }
                if isFront() {
                    guard sameDialog(as: fresh) else {
                        throw CommandProblem("An app prompt changed. Nothing sent. Read the current controls.", safeToReplan: true)
                    }
                    switch (window, fresh.window) {
                    case (nil, nil): return fresh
                    case let (before?, after?) where CFEqual(before, after): return fresh
                    case (nil, .some):
                        throw CommandProblem("The app window is ready. Read its controls before continuing.", safeToReplan: true)
                    default: break
                    }
                }
            }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(90))
        } while ContinuousClock.now < deadline
        throw CommandProblem("The original window lost focus. Nothing was sent. Bring it back and say “try now”.")
    }

    /// Only point at an actual control. Commands in a closed menu have no
    /// screen rectangle, but the visible menu heading identifies their owner.
    @MainActor
    func pointerTarget(for step: MacStep, vision: WindowVision? = nil) -> CGPoint? {
        if step.movesPointer, let rect = try? vision?.marker(step) {
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        guard step.action != "circle", let id = step.id, nodes.indices.contains(id),
              nodes[id].info.actions.contains(step.action) ||
              (step.action == "fill" && revision?.target.id == id) else { return nil }
        let node = nodes[id]
        var frame = node.frame
        if frame.isEmpty, node.info.role == "AXMenuItem", let expandedMenu {
            let headings = nodes.filter { $0.info.role == "AXMenuBarItem" && $0.info.label == expandedMenu }
            if headings.count == 1 { frame = headings[0].frame }
        }
        guard !frame.isEmpty else { return nil }
        if step.action == "fill" { return ActionPointer.textAnchor(in: frame) }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func pointerIsCurrent(_ step: MacStep, vision: WindowVision?) async -> Bool {
        if step.movesPointer { return vision?.matches(self) == true }
        if let window {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.12)
            guard let focused = try? DesktopAccessibility.focusedWindow(app), CFEqual(window, focused) else { return false }
        }
        guard let id = step.id, nodes.indices.contains(id) else { return false }
        let node = nodes[id]
        if node.frame.isEmpty { return node.info.role == "AXMenuItem" }
        return DesktopAccessibility.bounds(node.element) == node.frame &&
               DesktopAccessibility.read(node.element, kAXHiddenAttribute) as? Bool != true
    }

    @MainActor
    func execute(_ step: MacStep, circle: CircleOverlay, vision: WindowVision? = nil,
                 reviewedRegion: [UInt8]? = nil) async throws {
        guard AXIsProcessTrusted() else { throw CommandProblem("Enable Accessibility for SeaDive.") }
        try await circle.pointer.indicate(at: pointerTarget(for: step, vision: vision), owner: pid, stillValid: {
            await pointerIsCurrent(step, vision: vision)
        }) {
            try await dispatch(step, circle: circle, vision: vision, reviewedRegion: reviewedRegion)
        }
    }

    /// Movement is only a preview. Re-read after it finishes so a change
    /// during the glide cannot turn into a click on the replacement window.
    @MainActor
    private func dispatch(_ step: MacStep, circle: CircleOverlay, vision: WindowVision?,
                          reviewedRegion: [UInt8]?) async throws {
        let refreshed = try await revalidateWindow(isFront: {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }, inspect: {
            try await Self.inspect(pid: pid, name: name, expandedMenu: expandedMenu)
        })
        try ActionBoundary.check()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw CommandProblem("The target app changed. No input was sent.")
        }
        if step.movesPointer || step.action == "circlePoint" {
            guard dialog == nil else { throw CommandProblem("Use the controls inside the current prompt.", safeToReplan: true) }
            guard let vision, vision.matches(refreshed), let window else {
                throw CommandProblem("The viewed window changed. No action taken.")
            }
            let rect = try vision.marker(step)
            guard let reviewedRegion else { throw CommandProblem("No reviewed location.") }
            let start = CGPoint(x: rect.midX, y: rect.midY)
            let sample = step.action == "circlePoint" ?
                await VisualMarkerSample.prepare(vision: vision, map: refreshed, center: start) : nil
            try ActionBoundary.check()
            let fresh: Data
            do { fresh = try await vision.snapshot(refreshed) }
            catch {
                try ActionBoundary.check()
                throw error
            }
            try ActionBoundary.check()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  step.reviewedRegions(in: fresh) == reviewedRegion else {
                throw CommandProblem("The target changed. Nothing sent.", safeToReplan: true)
            }
            if step.action == "circlePoint" {
                try refreshed.mark(rect, on: circle, sample: sample)
            } else if step.action == "dragPoint", let end = step.points?.last {
                let destination = CGPoint(x: vision.bounds.minX + end.x * vision.bounds.width,
                                          y: vision.bounds.minY + end.y * vision.bounds.height)
                try await drag(from: start, to: destination, vision: vision, window: window, pointer: circle.pointer)
            } else {
                try await Self.mouse("click", at: start, pid: pid, element: window)
            }
            return
        }
        if step.action == "shortcut" {
            guard dialog == nil else { throw CommandProblem("Select an explicit prompt control.", safeToReplan: true) }
            try Shortcut.send(step.value, pid: pid)
            return
        }
        guard let id = step.id, nodes.indices.contains(id) else { throw CommandProblem("Unknown control.") }
        let node = try refreshed.match(nodes[id])
        if let revision {
            guard step.action == "fill", revision.target.id == id,
                  step.milestone == revision.target.step,
                  try revision.draft.target(in: refreshed).id == node.info.id else { throw DraftRevision.changed }
        } else if !node.info.actions.contains(step.action) {
            throw CommandProblem("Action no longer available.", safeToReplan: true)
        }
        switch step.action {
        case "circle":
            let (rect, range) = try refreshed.circleTarget(step.value, in: node)
            try refreshed.mark(rect, on: circle, node: node, range: range, phrase: step.value)
        case "fill":
            guard let window else { throw CommandProblem("No window to type into.") }
            let target = DesktopTarget(pid: pid, window: window, title: name, element: node.element,
                frame: node.frame, label: node.info.label, role: node.info.role, canPress: false, canFill: true)
            try ActionBoundary.check()
            try await DesktopAccessibility.fill(target, with: step.value, replacing: revision?.draft.originalText)
        case "click","doubleClick","rightClick","scrollDown","scrollUp":
            let point = CGPoint(x: node.frame.midX, y: node.frame.midY)
            try await Self.mouse(step.action, at: point, pid: pid, element: node.element)
        default:
            try await Self.performAccessibilityAction(node.element, action: step.action)
        }
    }

    // AX reads use a short timeout to bound traversal. Modal transitions can
    // easily take longer. Wait off the main actor for the actual button press.
    private static func performAccessibilityAction(_ element: AXUIElement, action: String) async throws {
        try Task.checkCancellation()
        AXUIElementSetMessagingTimeout(element, 1.5)
        defer { AXUIElementSetMessagingTimeout(element, 0.12) }
        try await ActionBoundary.check()
        let status = AXUIElementPerformAction(element, action as CFString)
        try Task.checkCancellation()
        guard status == .success else { throw UnacknowledgedControl(status: status) }
    }

    @MainActor
    private func drag(from start: CGPoint, to end: CGPoint, vision: WindowVision, window: AXUIElement,
                      pointer: ActionPointer) async throws {
        try Self.verifyHit(at: start, pid: pid, element: window)
        try Self.verifyHit(at: end, pid: pid, element: window)
        func event(_ type: CGEventType, _ point: CGPoint) throws -> CGEvent {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                                      mouseButton: .left) else { throw CommandProblem("Mouse unavailable.") }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            return event
        }
        // WindowServer must route the gesture. Events sent directly to a PID
        // can bypass AppKit's mouse tracking even when Accessibility can see the window.
        let release = try event(.leftMouseUp, start)
        try ActionBoundary.check()
        try event(.mouseMoved, start).post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(40))
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              vision.matches(self), !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
            throw CommandProblem("The pointer or target window changed. Drag cancelled.")
        }
        try Self.verifyHit(at: end, pid: pid, element: window)
        try Self.verifyHit(at: start, pid: pid, element: window)
        try ActionBoundary.check()
        try event(.leftMouseDown, start).post(tap: .cghidEventTap)
        defer {
            release.timestamp = DispatchTime.now().uptimeNanoseconds
            release.post(tap: .cghidEventTap)
        }
        pointer.show(at: start, tracking: true)
        for index in 1...16 {
            try await Task.sleep(for: .milliseconds(16))
            let fraction = CGFloat(index) / 16
            let point = CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, vision.matches(self),
                  (try? Self.verifyHit(at: point, pid: pid, element: window)) != nil else {
                throw CommandProblem("Window changed mid-drag. Check the result.")
            }
            try event(.leftMouseDragged, point).post(tap: .cghidEventTap)
            release.location = point
            pointer.show(at: point, tracking: true)
        }
    }

    private static func verifyHit(at point: CGPoint, pid: pid_t, element: AXUIElement) throws {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit else { throw CommandProblem("Couldn’t verify the pointer target.") }
        var item = hit
        var owner: pid_t = 0
        guard AXUIElementGetPid(item, &owner) == .success, owner == pid else { throw CommandProblem("Another app covers this control.") }
        guard DesktopAccessibility.read(hit, kAXSubroleAttribute) as? String != "AXSecureTextField",
              DesktopAccessibility.read(hit, "AXProtectedContent") as? Bool != true else {
            throw CommandProblem("This field is protected.")
        }
        for _ in 0..<48 {
            if CFEqual(item, element) { break }
            guard let parent = DesktopAccessibility.read(item, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            item = parent as! AXUIElement
        }
        if !CFEqual(item, element) {
            // Web hit tests often land on a child text node whose parent chain
            // never reaches the control. Same app + overlapping frame = clickable.
            let hitFrame = DesktopAccessibility.bounds(hit)
            let targetFrame = DesktopAccessibility.bounds(element)
            guard let hitFrame, let targetFrame, hitFrame.intersects(targetFrame) else {
                throw CommandProblem("This control is obscured. Nothing clicked.", safeToReplan: true)
            }
        }
    }

    @MainActor
    private static func mouse(_ action: String, at point: CGPoint, pid: pid_t, element: AXUIElement) async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw CommandProblem("The target app changed.")
        }
        try Task.checkCancellation()
        try verifyHit(at: point, pid: pid, element: element)
        try ActionBoundary.check()
        if action.hasPrefix("scroll") {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: action == "scrollDown" ? -420 : 420, wheel2: 0, wheel3: 0)
            else { throw CommandProblem("Couldn’t create scroll event.") }
            event.location = point
            event.post(tap: .cghidEventTap)
            return
        }
        let right = action == "rightClick"
        // Hover first: many web controls only arm after mouseMoved.
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(35))
        }
        for count in 1...(action == "doubleClick" ? 2 : 1) {
            if count > 1 { try verifyHit(at: point, pid: pid, element: element) }
            for down in [true,false] {
                let kind: CGEventType = right ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp)
                guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point,
                                          mouseButton: right ? .right : .left) else { throw CommandProblem("Mouse unavailable.") }
                event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                event.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(down ? 45 : 30))
            }
        }
    }
}

enum Shortcut {
    static let keys: [String: CGKeyCode] = [
        "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,
        "r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"9":25,"7":26,"8":28,"0":29,
        "o":31,"u":32,"i":34,"p":35,"return":36,"l":37,"j":38,"k":40,"n":45,"m":46,"tab":48,"space":49,
        "delete":51,"escape":53,"left":123,"right":124,"down":125,"up":126,"pageup":116,"pagedown":121
    ]
    static func parse(_ name: String) throws -> (CGKeyCode, CGEventFlags) {
        let parts = name.lowercased().components(separatedBy: "+")
        let modifiers: [String: CGEventFlags] = ["cmd":.maskCommand,"shift":.maskShift,"option":.maskAlternate,"ctrl":.maskControl]
        guard let key = parts.last, let code = keys[key], parts.count <= 5,
              parts.dropLast().allSatisfy({ modifiers[$0] != nil }),
              key.count > 1 || parts.contains("cmd") || parts.contains("ctrl") else {
            throw CommandProblem("Unsupported key combination.")
        }
        return (code, parts.dropLast().reduce(CGEventFlags()) { $0.union(modifiers[$1]!) })
    }

    @MainActor static func send(_ name: String, pid: pid_t) throws {
        let (code, flags) = try parse(name)
        let app = AXUIElementCreateApplication(pid)
        if let focus = DesktopAccessibility.read(app, kAXFocusedUIElementAttribute),
           CFGetTypeID(focus) == AXUIElementGetTypeID() {
            let item = focus as! AXUIElement
            guard DesktopAccessibility.read(item, kAXSubroleAttribute) as? String != "AXSecureTextField",
                  DesktopAccessibility.read(item, "AXProtectedContent") as? Bool != true else {
                throw CommandProblem("Protected field focused. Use the keyboard yourself.")
            }
        }
        try ActionBoundary.check()
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            else { throw CommandProblem("Couldn’t create the keyboard shortcut.") }
            event.flags = flags
            event.postToPid(pid)
        }
    }
}
