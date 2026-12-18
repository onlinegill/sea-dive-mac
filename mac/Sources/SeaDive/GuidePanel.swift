import AppKit
import SwiftUI

/// A brief location cue. It never takes focus and cannot deliver a click.
@MainActor
final class GuidePanel {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(rect: CGRect, label: String) {
        hide()
        guard let layout = GuidePlacement(target: rect, screens: NSScreen.screens.map({ $0.frame })) else { return }
        let window = NSPanel(contentRect: layout.panel, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let content = GuideCue(layout: layout, label: label)
        window.contentView = NSHostingView(rootView: content)
        window.setFrame(layout.panel, display: false)
        panel = window
        window.orderFrontRegardless()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
            self?.hide()
        }
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

private struct GuideCue: View {
    let layout: GuidePlacement
    let label: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0
    @State private var fading = false
    private let mint = Color(red: 0.35, green: 1, blue: 0.76)

    var body: some View {
        let box = layout.outline
        let bubble = layout.callout
        let x = min(max(box.maxX - 3, 14), layout.panel.width - 18)
        let y = min(max(box.maxY - 2, 14), layout.panel.height - 20)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: min(14, box.height / 3), style: .continuous)
                .trim(from: 0, to: progress)
                .stroke(mint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .shadow(color: mint, radius: 4)
                .shadow(color: mint.opacity(0.6), radius: 12)
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)

            HStack(spacing: 8) {
                Image(systemName: "scope").foregroundStyle(mint)
                Text(verbatim: label).font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 14).frame(maxWidth: bubble.width, minHeight: bubble.height)
            .background(Color(red: 0.045, green: 0.10, blue: 0.105).opacity(0.96), in: Capsule())
            .overlay(Capsule().strokeBorder(mint.opacity(0.65)))
            .shadow(color: .black.opacity(0.38), radius: 7, y: 3)
            .position(x: bubble.midX, y: bubble.midY + (1 - progress) * 8)
            .opacity(Double(progress))

            Image(systemName: "cursorarrow").font(.system(size: 24, weight: .bold))
                .foregroundStyle(mint).shadow(color: .black, radius: 1)
                .shadow(color: mint.opacity(0.9), radius: 7)
                .position(x: x + (1 - progress) * 18, y: y + (1 - progress) * 18)
                .opacity(Double(progress))
        }
        .frame(width: layout.panel.width, height: layout.panel.height)
        .opacity(fading ? 0 : 1)
        .allowsHitTesting(false)
        .onAppear {
            if reduceMotion { progress = 1 }
            else {
                withAnimation(.easeOut(duration: 0.42)) { progress = 1 }
                withAnimation(.easeIn(duration: 0.2).delay(3.25)) { fading = true }
            }
        }
    }
}

/// Only sample event counts while a cue is visible. Never inspect keystrokes.
struct CircleContext: Equatable {
    let owner: pid_t?
    let interactions: [UInt32]
    var screens: [CGRect] = []

    @MainActor
    static func current() -> Self {
        let events: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        return Self(owner: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    interactions: events.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) },
                    screens: NSScreen.screens.map(\.frame))
    }
}

/// Click-through marker for a confirmed target. Keep it separate from temporary hover cues.
@MainActor
final class CircleOverlay {
    let pointer = ActionPointer()
    private var panel: NSPanel?
    private var timeout: Task<Void, Never>?
    private(set) var monitor: Task<Void, Never>?

    func hide() {
        monitor?.cancel()
        monitor = nil
        timeout?.cancel()
        timeout = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    func show(_ rect: CGRect, owner: pid_t, lifetime: Duration = .seconds(6),
              stillValid: @escaping () async -> Bool) throws {
        let original = CircleContext.current()
        guard original.owner == owner else { throw CommandProblem("The target app changed.") }
        guard let main = NSScreen.screens.first, rect.width > 0, rect.height > 0 else {
            throw CommandProblem("No visible bounds for the overlay.")
        }
        let area = CGRect(x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        guard NSScreen.screens.contains(where: { $0.frame.intersects(area) }) else {
            throw CommandProblem("The target is off screen.")
        }
        hide()
        let frame = area.insetBy(dx: -max(18, rect.width * 0.11), dy: -max(14, rect.height * 0.11))
        let marker = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        marker.title = "SeaDive · Circle"
        marker.isReleasedWhenClosed = false
        marker.ignoresMouseEvents = true
        marker.backgroundColor = .clear
        marker.isOpaque = false
        marker.hasShadow = false
        marker.level = .floating
        marker.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        let ring = Ellipse().strokeBorder(Color(red: 0.92, green: 0.19, blue: 0.18), lineWidth: 3.5)
            .shadow(color: .white.opacity(0.7), radius: 1).padding(4)
            .frame(width: frame.width, height: frame.height)
        marker.contentView = NSHostingView(rootView: ring)
        marker.setFrame(frame, display: true)
        panel = marker
        marker.orderFrontRegardless()
        watch(original, lifetime: lifetime, current: CircleContext.current, stillValid: stillValid)
    }

    func watch(_ original: CircleContext, lifetime: Duration, current: @escaping @MainActor () -> CircleContext,
               stillValid: @escaping () async -> Bool) {
        monitor?.cancel()
        timeout?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard self != nil else { return }
                if original != current() {
                    self?.hide()
                    return
                }
                let valid = await stillValid()
                // A replacement circle may have been drawn while Accessibility was busy.
                guard !Task.isCancelled else { return }
                if !valid { self?.hide(); return }
            }
        }
        // Bound the lifetime even when another app stops answering AX requests.
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.hide()
        }
    }
}
