import AppKit
import Combine
import SwiftUI

@MainActor
final class ScreenNotePanel {
    private let area: () -> CGRect?
    private let present: (NSPanel) -> Void
    private var panel: NSPanel?
    private var updates: AnyCancellable?
    private var measured = CGSize.zero

    init(area: (() -> CGRect?)? = nil, present: ((NSPanel) -> Void)? = nil) {
        self.area = area ?? Self.primaryArea
        self.present = present ?? Self.reveal
    }

    func show(_ text: String, color: DesktopIntent.NoteColor = .white) throws {
        guard let bounds = area(), !bounds.isEmpty else { throw CommandProblem("No main display is available.") }
        hide()
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.title = "SeaDive Note"
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel = window
        place(window, text: text, color: color, in: bounds)

        // Capture and voice panels can also move, collapse or disappear while a note is pinned.
        let center = NotificationCenter.default
        updates = center.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: center.publisher(for: NSApplication.didUpdateNotification, object: NSApp))
            .sink { [weak self] _ in
                guard let self, let window = self.panel, let bounds = self.area(), !bounds.isEmpty else { return }
                self.place(window, text: text, color: color, in: bounds)
            }
        present(window)
    }

    private static func reveal(_ window: NSPanel) {
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate { window.alphaValue = 0 }
        window.orderFrontRegardless()
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                window.animator().alphaValue = 1
            }
        }
    }

    func hide() {
        updates = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    private static func primaryArea() -> CGRect? {
        guard let screen = NSScreen.screens.first else { return nil }
        var area = screen.visibleFrame
        let top = screen.frame.maxY - max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        area.size.height = min(area.maxY, top) - area.minY
        return area
    }

    private func place(_ window: NSPanel, text: String, color: DesktopIntent.NoteColor, in area: CGRect) {
        let width = min(area.width, ScreenNoteView.widthLimit)
        if (window.contentView as? NSHostingView<ScreenNoteView>)?.rootView.maxWidth != width {
            let host = NSHostingView(rootView: ScreenNoteView(text: text, color: color, maxWidth: width))
            measured = host.fittingSize
            host.sizingOptions = []
            window.contentView = host
        }
        let controls = NSApp.windows.filter {
            $0.isVisible && $0.styleMask.contains(.nonactivatingPanel)
                && ($0.title == "SeaDive" || $0.title == "SeaDive Voice")
        }
        let frame = Self.placement(measured, in: area, avoiding: controls.map(\.frame))
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    static func placement(_ size: CGSize, in area: CGRect, avoiding controls: [CGRect]) -> CGRect {
        let width = min(ceil(size.width), area.width)
        let height = min(ceil(size.height), area.height)
        var frame = CGRect(x: area.minX + floor((area.width - width) / 2), y: area.maxY - height,
                           width: width, height: height)
        for control in controls.sorted(by: { $0.maxY > $1.maxY }) where frame.intersects(control) {
            frame.origin.y = max(area.minY, control.minY - height - 4)
        }
        return frame
    }
}

struct ScreenNoteView: View {
    static let widthLimit: CGFloat = 620
    let text: String
    var color: DesktopIntent.NoteColor = .white
    var maxWidth: CGFloat = widthLimit
    @Environment(\.accessibilityReduceTransparency) private var opaque
    private let mint = Color(red: 0.4, green: 0.98, blue: 0.76)

    private var ink: Color {
        switch color {
        case .white: return .white
        case .mint: return mint
        case .amber: return Color(red: 1, green: 0.79, blue: 0.34)
        case .blue: return Color(red: 0.45, green: 0.80, blue: 1)
        case .pink: return Color(red: 1, green: 0.61, blue: 0.82)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
        HStack(spacing: 15) {
            Image(systemName: "pin.fill")
                .font(.system(size: 19, weight: .semibold)).rotationEffect(.degrees(32))
                .foregroundStyle(mint).shadow(color: mint.opacity(0.65), radius: 5)
                .frame(width: 38, height: 38)
                .background(mint.opacity(0.12), in: Circle())
                .overlay(Circle().strokeBorder(mint.opacity(0.32)))
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .foregroundStyle(ink).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 17).padding(.trailing, 24).padding(.vertical, 15)
        .background(Color(red: 0.046, green: 0.068, blue: 0.08).opacity(opaque ? 1 : 0.94), in: shape)
        .overlay(shape.strokeBorder(LinearGradient(colors: [mint.opacity(0.8), .white.opacity(0.14),
                                                           mint.opacity(0.30)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing)))
        .shadow(color: .black.opacity(0.40), radius: 6, y: 4)
        .shadow(color: mint.opacity(0.18), radius: 7)
        .padding(20)
        .frame(width: maxWidth)
        .allowsHitTesting(false)
    }
}
