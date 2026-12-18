import AppKit
import ApplicationServices

/// WindowServer supplies the stacking order, Accessibility supplies the handle.
/// Neither the window list nor its titles are included in a model request.
enum WindowBehind {
    struct Identity {
        let frame: CGRect
        let title: String?

        func matches(_ candidate: WindowCandidate, appName: String) -> Bool {
            guard candidate.near(frame) else { return false }
            let ax = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cg = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if ax.isEmpty || cg.isEmpty { return candidate.frame == frame }
            if ax == cg { return true }
            // Some browsers append the application name to just one title.
            return !appName.isEmpty && [" — ", " - ", " – ", " | "].contains {
                ax == cg + $0 + appName || cg == ax + $0 + appName
            }
        }
    }

    struct Pair {
        let source: WindowCandidate
        let target: WindowCandidate

        func same(as other: Pair) -> Bool {
            WindowBehind.same(source, other.source) && WindowBehind.same(target, other.target)
        }
    }

    private static func same(_ a: WindowCandidate, _ b: WindowCandidate) -> Bool {
        a.id == b.id && a.pid == b.pid && a.frame == b.frame && a.title == b.title
    }

    static func select(_ windows: [WindowCandidate], front: pid_t, own: pid_t, active: pid_t?,
                       focus: Identity, appName: String) -> Pair? {
        let visible = windows.filter { $0.layer == 0 && $0.pid != own && !$0.frame.isEmpty && !$0.frame.isInfinite }
        guard active == front || active == own, let first = visible.first, first.pid == front,
              focus.matches(first, appName: appName),
              let next = visible.dropFirst().first(where: { !first.frame.intersection($0.frame).isEmpty }),
              next.id != first.id else { return nil }
        // Never skip a protected or unidentifiable overlapping window to take a
        // different one underneath it. Eligibility is checked on this pair only.
        return Pair(source: first, target: next)
    }

    /// Both directions must be unique. AX window order is not z-order.
    static func index(of pair: Pair, in windows: [WindowCandidate], handles: [Identity], appName: String) -> Int? {
        let indices = handles.indices.filter { handles[$0].matches(pair.target, appName: appName) }
        guard indices.count == 1, let index = indices.first else { return nil }
        let matches = windows.filter {
            $0.layer == 0 && $0.pid == pair.target.pid && $0.id != pair.source.id &&
                handles[index].matches($0, appName: appName)
        }
        return matches.count == 1 && same(matches[0], pair.target) ? index : nil
    }

    enum Next { case verify, raise, stop }

    /// AX focus can lag behind WindowServer. Only issue a raise if the previous
    /// focus is still in front and both windows were present before activation.
    static func next(_ pair: Pair, before: [WindowCandidate], now: [WindowCandidate],
                     prior: Identity, appName: String) -> Next {
        guard let top = now.first, top.pid == pair.target.pid,
              now.contains(where: { same($0, pair.target) }) else { return .stop }
        if same(top, pair.target) { return .verify }
        guard before.contains(where: { same($0, top) }), prior.matches(top, appName: appName) else { return .stop }
        if pair.target.pid == pair.source.pid {
            guard same(top, pair.source),
                  let behind = now.dropFirst().first(where: { !top.frame.intersection($0.frame).isEmpty }),
                  same(behind, pair.target) else { return .stop }
        }
        return .raise
    }

    static func restricted(name: String, bundle: String) -> Bool {
        let identity = (name + " " + bundle).lowercased().filter { $0.isLetter || $0.isNumber }
        return ["bitwarden", "passwords", "1password", "agilebits", "keychainaccess", "keepass",
                "dashlane", "lastpass", "protonpass", "securityagent", "loginwindow",
                "coreauth", "localauthentication", "usernotificationcenter"].contains { identity.contains($0) }
    }

    private static var changed: CommandProblem {
        CommandProblem("I couldn’t verify the window immediately behind this one. Bring the intended window forward.")
    }

    private static var protected: CommandProblem {
        CommandProblem("I can’t switch past a protected window or prompt. Handle it first.")
    }

    private static func stack(own: pid_t) throws -> [WindowCandidate] {
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { throw changed }
        return try entries.compactMap { entry in
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int else { throw changed }
            guard pid != own, layer == 0, (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { throw changed }
            guard !frame.isEmpty, !frame.isInfinite else { return nil }
            return WindowCandidate(id: id, pid: pid, frame: frame,
                                   title: entry[kCGWindowName as String] as? String, layer: 0)
        }
    }

    private static func check(_ item: AXUIElement, window: Bool) throws {
        func read(_ key: String) -> CFTypeRef? { DesktopAccessibility.read(item, key) }
        guard let role = read(kAXRoleAttribute) as? String else { throw changed }
        let subrole = read(kAXSubroleAttribute) as? String
        guard role != "AXSecureTextField", subrole != "AXSecureTextField",
              read("AXProtectedContent") as? Bool != true,
              TaskDialog.identify(role: role, subrole: subrole,
                                  modal: read("AXModal") as? Bool == true, aria: nil) == nil else { throw protected }
        if window {
            guard role == "AXWindow", read(kAXMinimizedAttribute) as? Bool != true else { throw changed }
            guard (read("AXSheets") as? [AXUIElement])?.isEmpty != false else { throw protected }
        }
    }

    @MainActor
    private static func focus(_ app: NSRunningApplication, _ ax: AXUIElement) throws -> AXUIElement {
        guard !app.isTerminated, !app.isHidden, app.activationPolicy == .regular,
              !restricted(name: app.localizedName ?? "", bundle: app.bundleIdentifier ?? "") else { throw protected }
        let current = try DesktopAccessibility.focusedWindow(ax)
        try check(current, window: true)
        if let field = DesktopAccessibility.read(ax, kAXFocusedUIElementAttribute),
           CFGetTypeID(field) == AXUIElementGetTypeID() {
            try check(field as! AXUIElement, window: false)
        }
        return current
    }

    private static func identity(_ window: AXUIElement) throws -> Identity {
        guard let frame = DesktopAccessibility.bounds(window) else { throw changed }
        return Identity(frame: frame, title: DesktopAccessibility.read(window, kAXTitleAttribute) as? String)
    }

    /// Once activation has been requested a steering interruption must not be
    /// treated as a clean pre-dispatch cancellation and replayed as another switch.
    @MainActor
    static func beforeRaise(activated: Bool) throws {
        do { try ActionBoundary.check() }
        catch is ActionBoundary.Interrupted where activated { throw changed }
    }

    @MainActor
    static func activate(behind front: NSRunningApplication) async throws -> NSRunningApplication {
        guard AXIsProcessTrusted() else { throw CommandProblem("Allow SeaDive in Privacy & Security → Accessibility.") }
        let own = ProcessInfo.processInfo.processIdentifier
        let pid = front.processIdentifier
        let source = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(source, 0.2)
        let original = try focus(front, source)
        func active() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        func currentPair(_ windows: [WindowCandidate]) throws -> Pair {
            guard CFEqual(try focus(front, source), original),
                  let pair = select(windows, front: pid, own: own, active: active(),
                                    focus: try identity(original), appName: front.localizedName ?? "") else { throw changed }
            return pair
        }
        let windows = try stack(own: own)
        let pair = try currentPair(windows)
        let destination = pair.target.pid
        guard let app = NSRunningApplication(processIdentifier: destination) else { throw changed }
        let ax = AXUIElementCreateApplication(destination)
        AXUIElementSetMessagingTimeout(ax, 0.2)
        let prior = try focus(app, ax)
        let name = app.localizedName ?? ""
        guard let all = DesktopAccessibility.read(ax, kAXWindowsAttribute) as? [AXUIElement] else { throw changed }
        let handles = all.filter { !CFEqual($0, original) && DesktopAccessibility.read($0, kAXMinimizedAttribute) as? Bool != true }
        guard let i = index(of: pair, in: windows, handles: try handles.map(identity), appName: name) else { throw changed }
        let target = handles[i]
        func validateTarget() throws {
            var owner: pid_t = 0
            guard AXUIElementGetPid(target, &owner) == .success, owner == destination else { throw changed }
            try check(target, window: true)
            guard try identity(target).matches(pair.target, appName: name) else { throw changed }
        }
        await Task.yield()
        try validateTarget()
        guard pair.same(as: try currentPair(stack(own: own))) else { throw changed }
        let activating = active() != destination
        if activating {
            try ActionBoundary.check()
            NSApp.yieldActivation(to: app)
            guard app.activate(options: []) else { throw changed }
            for _ in 0..<35 {
                if active() == destination { break }
                guard active() == pid || active() == own else { throw changed }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        // Activation often brings the right window forward by itself. Keep the
        // pinned handle even when another window from that app came forward.
        guard active() == destination else { throw changed }
        let current = try focus(app, ax)
        try validateTarget()
        if !CFEqual(current, target) {
            guard CFEqual(current, prior) else { throw changed }
            switch next(pair, before: windows, now: try stack(own: own), prior: try identity(prior), appName: name) {
            case .stop: throw changed
            case .verify: break
            case .raise:
                guard active() == destination else { throw changed }
                try beforeRaise(activated: activating)
                let result = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
                guard result == .success || result == .cannotComplete else { throw changed }
            }
        }
        // Readback only. Never recompute "behind", retry a raise, or switch back.
        for _ in 0..<30 {
            try Task.checkCancellation()
            guard active() == destination else { throw changed }
            let now = try focus(app, ax)
            if CFEqual(now, target), let top = try stack(own: own).first, same(top, pair.target) {
                try validateTarget()
                guard active() == destination else { throw changed }
                return app
            }
            guard CFEqual(now, prior) || CFEqual(now, target) else { throw changed }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw changed
    }
}
