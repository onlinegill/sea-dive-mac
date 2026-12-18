import AppKit
import ApplicationServices
import SwiftUI

/// Optional live hint. Only reads an already accessible, foreground Safari window.
@MainActor
final class SafariLogoCue {
    private var panel: NSPanel?
    private(set) var didPresent = false
    private var task: Task<Void, Never>?

    func showWhenReady(for pid: pid_t) {
        hide()
        didPresent = false
        guard AXIsProcessTrusted() else { return }
        task = Task { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now.advanced(by: .seconds(10))
            var shown: CGRect?
            while clock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard Self.isFrontmost(pid) else { break }
                let frame = await SafariHeader.logoFrame(pid)
                guard !Task.isCancelled, Self.isFrontmost(pid) else { break }
                if let shown {
                    // Dismiss if the user navigates, scrolls or moves the window.
                    guard frame == shown else { break }
                } else if let frame {
                    self?.present(frame)
                    shown = frame
                    deadline = clock.now.advanced(by: .seconds(3))
                }
            }
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() {
        task?.cancel()
        task = nil
        panel?.close()
        panel = nil
    }

    private static func isFrontmost(_ pid: pid_t) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && app.bundleIdentifier == "com.apple.Safari"
    }

    private func present(_ frame: CGRect) {
        guard let layout = GuidePlacement(target: frame, screens: NSScreen.screens.map({ $0.frame })) else { return }
        let window = NSPanel(contentRect: layout.panel, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        let diameter = max(frame.width, frame.height) + 16
        let ring = LogoRing().frame(width: diameter, height: diameter)
            .position(x: layout.outline.midX, y: layout.outline.midY)
            .frame(width: layout.panel.width, height: layout.panel.height)
        window.contentView = NSHostingView(rootView: ring)
        window.setFrame(layout.panel, display: false)
        panel = window
        window.orderFrontRegardless()
        didPresent = window.isVisible
    }
}

private struct LogoRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false
    private let mint = Color(red: 0.35, green: 1, blue: 0.76)

    var body: some View {
        Circle()
            .trim(from: 0, to: reduceMotion || drawn ? 1 : 0)
            .stroke(mint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .shadow(color: .black.opacity(0.85), radius: 1.5)
            .shadow(color: mint.opacity(0.85), radius: 5)
            .shadow(color: mint.opacity(0.55), radius: 11)
            .onAppear {
                if !reduceMotion { withAnimation(.easeOut(duration: 0.45)) { drawn = true } }
            }
    }
}

private enum SafariHeader {
    // Keep the bounded AX traversal off the UI thread while Safari loads.
    static func logoFrame(_ pid: pid_t) async -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let window = element(read(app, kAXFocusedWindowAttribute)),
              let windowRect = bounds(window) else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(400))
        var pending: [(AXUIElement, CGRect?)] = [(window, nil)]
        var budget = 250
        while let (item, page) = pending.popLast() {
            guard !Task.isCancelled, budget > 0, ContinuousClock.now < deadline else { return nil }
            budget -= 1
            AXUIElementSetMessagingTimeout(item, 0.12)
            let role = read(item, kAXRoleAttribute) as? String
            var viewport = page
            if role == "AXWebArea" {
                guard page == nil, isHomepage(read(item, "AXURL") ?? read(window, kAXDocumentAttribute)),
                      let rect = bounds(item) else { continue }
                viewport = rect.intersection(windowRect)
            } else if let page, role == "AXLink" {
                guard isHomepage(read(item, "AXURL")),
                      [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: { read(item, $0) as? String == "Homepage" }),
                      let rect = bounds(item), page.contains(rect), rect.midY - page.minY < 100,
                      (18...80).contains(rect.height), abs(rect.width - rect.height) <= 10,
                      hitTest(app, link: item, rect: rect) else { continue }
                return rect
            }
            guard role != "AXToolbar",
                  let children = (read(item, kAXVisibleChildrenAttribute) ?? read(item, kAXChildrenAttribute))
                    as? [AXUIElement] else { continue }
            for child in children.prefix(budget).reversed() { pending.append((child, viewport)) }
        }
        return nil
    }

    private static func isHomepage(_ value: CFTypeRef?) -> Bool {
        let url = (value as? URL)?.absoluteString ?? (value as? String)
        return url == "https://github.com/" || url == "https://github.com"
    }

    private static func hitTest(_ app: AXUIElement, link: AXUIElement, rect: CGRect) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(rect.midX), Float(rect.midY), &hit) == .success
        else { return false }
        for _ in 0..<4 {
            guard let item = hit else { return false }
            if CFEqual(item, link) { return true }
            hit = element(read(item, kAXParentAttribute))
        }
        return false
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func read(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func bounds(_ item: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = read(item, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = read(item, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
