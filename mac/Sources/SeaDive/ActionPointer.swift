import AppKit
import SwiftUI

/// Keep the path in global Accessibility points until the last conversion to AppKit.
struct PointerTravel {
    let start: CGPoint
    let target: CGPoint
    let display: CGRect
    let screenTop: CGFloat
    let duration: TimeInterval

    init?(target: CGPoint, previous: CGPoint?, screens: [CGRect], reduceMotion: Bool) {
        guard target.x.isFinite, target.y.isFinite, let top = screens.first?.maxY else { return nil }
        let displays = screens.map { CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) }
        guard let screen = displays.first(where: { $0.contains(target) }) else { return nil }
        screenTop = top
        display = screen
        self.target = target
        if reduceMotion {
            start = target
        } else if let previous, screen.contains(previous) {
            start = previous
        } else {
            // Approach from inside this screen. Never animate through a gap
            // between displays or begin off screen at the Dock or menu bar.
            let dx = min(48, screen.width / 3)
            let dy = min(36, screen.height / 3)
            start = CGPoint(x: target.x + (target.x < screen.midX ? dx : -dx),
                            y: target.y + (target.y < screen.midY ? dy : -dy))
        }
        let distance = hypot(start.x - target.x, start.y - target.y)
        duration = distance < 2 ? 0 : min(0.27, 0.10 + distance / 5000)
    }

    func position(at fraction: CGFloat) -> CGPoint {
        let t = min(1, max(0, fraction))
        let eased = t * t * (3 - 2 * t)
        return CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased)
    }

    /// Movement is an interruptible preview. The caller revalidates the
    /// controls after arrival, before posting any real input.
    @MainActor
    func move(render: (CGPoint) throws -> Void) async throws {
        try ActionBoundary.check()
        guard duration > 0 else { try render(target); return }
        try render(start)
        let began = ProcessInfo.processInfo.systemUptime
        while true {
            try await Task.sleep(for: .milliseconds(16))
            try ActionBoundary.check()
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            guard elapsed < duration else { break }
            try render(position(at: elapsed / duration))
        }
        try render(target)
    }
}

/// A transient, click-through cue. It never moves the user's mouse or takes focus.
@MainActor
final class ActionPointer {
    private let defaults: UserDefaults
    private(set) var panel: NSPanel?
    private var timeout: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var lastTarget: CGPoint?
    private var lastMove: ContinuousClock.Instant?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func textAnchor(in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + min(18, frame.width / 2),
                y: frame.minY + min(18, frame.height / 2))
    }

    static func origin(at point: CGPoint, screenTop: CGFloat) -> CGPoint {
        CGPoint(x: point.x - 44, y: screenTop - point.y - 44)
    }

    private var enabled: Bool { defaults.object(forKey: "showActionPointer") as? Bool ?? true }

    func indicate(at point: CGPoint?, owner: pid_t, stillValid: @escaping () async -> Bool,
                  action: () async throws -> Void) async throws {
        try ActionBoundary.check()
        hide(reset: !enabled)
        guard enabled, let point, NSWorkspace.shared.frontmostApplication?.processIdentifier == owner,
              let path = PointerTravel(target: point, previous: recentTarget,
                                       screens: NSScreen.screens.map(\.frame),
                                       reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) else {
            try await action()
            return
        }
        let window = makePanel()
        draw(in: window, path: path, pulse: false)
        do {
            try await path.move { location in
                guard self.panel === window else { throw CancellationError() }
                // AppKit can briefly lose focus during a sheet transition.
                // Hide the cue and let the existing window check handle it.
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                    window.orderOut(nil)
                    return
                }
                window.setFrameOrigin(Self.origin(at: location, screenTop: path.screenTop))
                if !window.isVisible { window.orderFrontRegardless() }
            }
            lastTarget = point
            lastMove = .now
            watch(window, owner: owner, stillValid: stillValid)
            try ActionBoundary.check()
            try await action()
            // A replacement task may already own a different cursor. Drag
            // tracking supersedes the original start point with the last one.
            guard self.panel === window else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else {
                hide(reset: false)
                return
            }
            show(at: lastTarget ?? point)
        } catch {
            if panel === window { hide() }
            throw error
        }
    }

    private var recentTarget: CGPoint? {
        guard let lastMove, lastMove.duration(to: .now) < .seconds(8) else { return nil }
        return lastTarget
    }

    /// Follow the actual mouse-drag points without a second animation. Pulse
    /// only when input has been dispatched to the revalidated control.
    func show(at point: CGPoint, tracking: Bool = false) {
        // An invalidated or cancelled drag must not recreate an orphan panel.
        if tracking && panel == nil { return }
        guard enabled, let path = PointerTravel(target: point, previous: nil, screens: NSScreen.screens.map(\.frame),
                                                reduceMotion: true) else { hide(); return }
        let window = panel ?? makePanel()
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !tracking || !window.isVisible { draw(in: window, path: path, pulse: !tracking && !reduced) }
        window.setFrameOrigin(Self.origin(at: point, screenTop: path.screenTop))
        if !window.isVisible { window.orderFrontRegardless() }
        lastTarget = point
        lastMove = .now
        if tracking { return }
        dismissAfter(.milliseconds(620), window: window, fade: !reduced)
    }

    private func dismissAfter(_ delay: Duration, window: NSPanel, fade: Bool) {
        timeout?.cancel()
        timeout = Task { [weak self, weak window] in
            do {
                try await Task.sleep(for: delay)
                if fade {
                    for frame in 1...10 {
                        try await Task.sleep(for: .milliseconds(16))
                        guard let window, self?.panel === window else { return }
                        window.alphaValue = 1 - CGFloat(frame) / 10
                    }
                }
            } catch { return }
            if self?.panel === window { self?.hide(reset: false) }
        }
    }

    private func watch(_ window: NSPanel, owner: pid_t, stillValid: @escaping () async -> Bool) {
        monitor?.cancel()
        // Bound the cue even if the destination app stops answering AX calls.
        dismissAfter(.seconds(2), window: window, fade: false)
        let screens = NSScreen.screens.map(\.frame)
        monitor = Task { [weak self, weak window] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard let window, self?.panel === window else { return }
                let sameView = NSWorkspace.shared.frontmostApplication?.processIdentifier == owner &&
                    NSScreen.screens.map(\.frame) == screens
                let valid = sameView ? await stillValid() : false
                guard !Task.isCancelled, self?.panel === window else { return }
                if !valid || self?.enabled != true {
                    self?.hide(reset: false)
                    return
                }
            }
        }
    }

    func hide(reset: Bool = true) {
        timeout?.cancel()
        timeout = nil
        monitor?.cancel()
        monitor = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        if reset { lastTarget = nil; lastMove = nil }
    }

    private func draw(in window: NSPanel, path: PointerTravel, pulse: Bool) {
        let glyph = PointerGlyph(pulse: pulse)
            .scaleEffect(x: path.display.maxX - path.target.x < 30 ? -1 : 1,
                         y: path.display.maxY - path.target.y < 30 ? -1 : 1)
        window.contentView = NSHostingView(rootView: glyph)
        window.alphaValue = 1
    }

    private func makePanel() -> NSPanel {
        let window = PointerPanel(contentRect: CGRect(x: 0, y: 0, width: 88, height: 88),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "SeaDive · Action pointer"
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        window.setAccessibilityElement(false)
        panel = window
        return window
    }
}

private final class PointerPanel: NSPanel {
    // The arrow tip, not the transparent margin, must align with edge controls.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private struct PointerGlyph: View {
    let pulse: Bool
    @State private var expanded = false
    private let mint = Color(red: 0.41, green: 1, blue: 0.79)

    var body: some View {
        ZStack {
            Circle().stroke(mint, lineWidth: 2)
                .frame(width: 20, height: 20)
                .scaleEffect(expanded ? 2.3 : 0.8)
                .opacity(expanded ? 0 : (pulse ? 0.95 : 0.60))
            let arrow = Path { path in
                path.move(to: CGPoint(x: 44, y: 44))
                path.addLine(to: CGPoint(x: 53, y: 72))
                path.addLine(to: CGPoint(x: 58, y: 62))
                path.addLine(to: CGPoint(x: 69, y: 59))
                path.closeSubpath()
            }
            arrow.fill(mint)
                .overlay(arrow.stroke(Color(red: 0.03, green: 0.11, blue: 0.12),
                                      style: StrokeStyle(lineWidth: 2, lineJoin: .round)))
        }
        .frame(width: 88, height: 88)
        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
        .onAppear {
            if pulse { withAnimation(.easeOut(duration: 0.43)) { expanded = true } }
        }
        .accessibilityHidden(true)
    }
}
