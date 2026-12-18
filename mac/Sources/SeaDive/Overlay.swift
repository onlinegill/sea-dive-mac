import AppKit
import SwiftUI

@MainActor
final class OverlayController {
    private var panel: NSPanel?

    func show(session: LiveSession) {
        guard panel == nil, let screen = NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        let width = min(500, area.width - 24)
        let height = OverlayView.expandedHeight
        let frame = NSRect(x: (area.midX - width / 2).rounded(), y: area.maxY - height - 12,
                           width: width, height: height)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.title = "SeaDive"
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 18
        glass.layer?.masksToBounds = true
        window.contentView = glass

        let view = OverlayView(session: session) { [weak window] size in
            guard let window else { return }
            var frame = window.frame
            let top = frame.maxY
            frame.size.height = size
            frame.origin.y = max(window.screen?.visibleFrame.minY ?? (top - size), top - size)
            window.setFrame(frame, display: true)
        }
        let host = OverlayHost(rootView: view)
        host.sizingOptions = []
        host.frame = glass.bounds
        host.autoresizingMask = [.width, .height]
        glass.addSubview(host)
        panel = window
        window.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }
}

// Let the controls respond on the first click without activating the main window.
private final class OverlayHost: NSHostingView<OverlayView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
}

@MainActor
struct OverlayView: View {
    static let expandedHeight: CGFloat = 154
    @ObservedObject var session: LiveSession
    let resize: (CGFloat) -> Void
    private var collapsed: Bool { session.hudCollapsed }
    @State private var hoveringType = false
    @State private var showChecklist = false
    @State private var correcting = false
    @State private var correctionDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var hasError: Bool { !session.taskRunning && session.hudResult.isEmpty && (session.observationError != nil || session.captureError != nil) }
    private var phase: ExecutionPhase { session.execution.phase }
    private var accent: Color {
        if hasError || phase == .error { return .orange }
        if phase == .paused || phase == .needsUserIntervention || phase == .retrying {
            return Color(red: 1.0, green: 0.74, blue: 0.28)
        }
        return Color(red: 0.36, green: 0.95, blue: 0.73)
    }

    private var detail: String {
        if hasError, let error = session.observationError ?? session.captureError { return error }
        if let intervention = session.execution.interventionReason, phase == .needsUserIntervention {
            return intervention
        }
        if let retry = session.execution.retryReason, phase == .retrying {
            return "Retrying: " + retry
        }
        return session.hudDetail
    }

    private func sendCorrection() {
        let text = correctionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        correctionDraft = ""
        correcting = false
        session.onCorrectStep?(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                pulse
                Text("SeaDive").font(.system(size: 14, weight: .semibold))
                if session.taskRunning || phase == .paused || phase == .needsUserIntervention {
                    Text(phase.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(accent, in: Capsule())
                }
                if let step = session.activeStep {
                    Button { showChecklist.toggle() } label: {
                        Label(
                            session.execution.verifiedSummary.isEmpty ? session.hudTitle : "\(session.hudTitle) · \(session.execution.verifiedSummary)",
                            systemImage: "checklist"
                        )
                        .font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                    .help("Task checklist · " + step.checklist.summary)
                    .accessibilityLabel("Task checklist, " + step.checklist.summary)
                    .popover(isPresented: $showChecklist, arrowEdge: .bottom) { ChecklistView(progress: step) }
                } else {
                    Text(hasError ? "Needs attention" : session.hudTitle)
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1).layoutPriority(-1)
                }
                Spacer(minLength: 0)
                if session.observing {
                    Button { session.endObservation() } label: {
                        Image(systemName: "eye.slash").frame(width: 26, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop screen descriptions")
                    .help("Stop sending clips. Keep voice and tasks active.")
                }
                if session.taskRunning {
                    Button {
                        session.onTogglePause?()
                    } label: {
                        Image(systemName: session.execution.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(session.execution.isPaused ? "Resume task" : "Pause task")
                    .help(session.execution.isPaused ? "Resume execution" : "Pause before next action")

                    Button {
                        correcting.toggle()
                        resize(collapsed ? 50 : (correcting ? 186 : Self.expandedHeight))
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background(correcting ? accent.opacity(0.30) : Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Correct current step")
                    .help("Send a correction for the current step")

                    Button("Cancel") { session.onCancelTask?() }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel task")
                        .fixedSize()
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(Color.white.opacity(0.12), in: Capsule())
                        .help("Cancel this task. Keep the microphone and screen settings.")
                } else { typeButton }
                Button {
                    session.hudCollapsed.toggle()
                    if collapsed { correcting = false }
                    resize(collapsed ? 50 : Self.expandedHeight)
                } label: {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed ? "Expand overlay" : "Collapse overlay")
                .help(collapsed ? "Expand overlay" : "Collapse overlay")

                Button { if let stop = session.onStop { stop() } else { session.stop() } } label: {
                    Label("Stop all", systemImage: "stop.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize()
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop session")
                .help("Cancel the task and stop the microphone and screen capture")
            }
            .frame(height: 46)
            if !collapsed {
                if session.taskRunning && (!session.execution.originalRequest.isEmpty || !session.execution.targetSummary.isEmpty) {
                    HStack(spacing: 8) {
                        if !session.execution.targetSummary.isEmpty {
                            Label(session.execution.targetSummary, systemImage: "macwindow")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(1)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.white.opacity(0.10), in: Capsule())
                        }
                        if !session.execution.originalRequest.isEmpty {
                            Text("Goal: " + session.execution.originalRequest)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                    }
                }
                TranscriptText(text: detail, limit: 68)
                    .font(.system(size: 13)).lineSpacing(2)
                    .foregroundStyle(hasError || phase == .retrying || phase == .needsUserIntervention ? accent : .white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(detail)
                if correcting && session.taskRunning {
                    HStack(spacing: 6) {
                        TextField("Correct the current step…", text: $correctionDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 8))
                            .onSubmit { sendCorrection() }
                        Button("Send", action: sendCorrection)
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(accent, in: Capsule())
                            .foregroundStyle(.black)
                            .disabled(correctionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 16).padding(.bottom, collapsed ? 0 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .background(Color(red: 0.055, green: 0.08, blue: 0.085).opacity(reduceTransparency ? 1 : 0.74))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(accent.opacity(0.30)))
        .environment(\.colorScheme, .dark)
        .onChange(of: session.taskRunning) { _, active in
            if !active {
                showChecklist = false
                correcting = false
                correctionDraft = ""
            }
        }
    }

    func requestTyping() {
        session.onType?()
    }

    private var typeButton: some View {
        let mint = Color(red: 0.44, green: 0.95, blue: 0.78)
        return Button(action: requestTyping) {
            Label("Type task", systemImage: "keyboard")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hoveringType ? Color.black : mint)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(mint.opacity(hoveringType ? 1 : 0.13), in: Capsule())
                .overlay(Capsule().strokeBorder(mint.opacity(0.42)))
                .shadow(color: mint.opacity(hoveringType ? 0.3 : 0), radius: 5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hoveringType = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hoveringType)
        .accessibilityLabel("Type a command")
        .help("Open the command field in the menu bar")
    }

    private var pulse: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || hasError)) { clock in
            let phase = reduceMotion || hasError ? 0.5 : (sin(clock.date.timeIntervalSinceReferenceDate * 3) + 1) / 2
            Circle().fill(accent)
                .frame(width: 9, height: 9)
                .shadow(color: accent.opacity(0.4 + 0.5 * phase), radius: 3 + 4 * phase)
                .background(Circle().fill(accent.opacity(0.12)).padding(-4 - 2 * phase))
                .frame(width: 20, height: 20)
        }
        .accessibilityHidden(true)
    }
}
