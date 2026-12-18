import AppKit
import Combine
import SwiftUI

/// Configurable diameter of the floating desktop launcher icon.
enum LauncherSize: String, CaseIterable, Codable, Sendable {
    case small = "Small"
    case medium = "Medium"
    case large = "Large"

    var diameter: CGFloat {
        switch self {
        case .small: return 42
        case .medium: return 52
        case .large: return 64
        }
    }

    var expandedWidth: CGFloat {
        switch self {
        case .small: return 224
        case .medium: return 252
        case .large: return 278
        }
    }

    var iconFontSize: CGFloat {
        switch self {
        case .small: return 16
        case .medium: return 20
        case .large: return 25
        }
    }
}

/// Visual state rendered on the persistent floating desktop launcher.
enum LauncherVisualState: Equatable, Sendable {
    case ready
    case listening
    case executing
    case paused
    case needsAttention
    case error

    var label: String {
        switch self {
        case .ready: return "Ready"
        case .listening: return "Listening"
        case .executing: return "Working"
        case .paused: return "Paused"
        case .needsAttention: return "Needs input"
        case .error: return "Error"
        }
    }

    var ringColor: Color {
        switch self {
        case .ready: return Color(red: 0.40, green: 0.92, blue: 0.70)
        case .listening: return Color(red: 0.36, green: 0.98, blue: 0.80)
        case .executing: return Color(red: 0.28, green: 0.84, blue: 1.0)
        case .paused: return Color(red: 1.0, green: 0.78, blue: 0.28)
        case .needsAttention: return Color(red: 1.0, green: 0.62, blue: 0.24)
        case .error: return Color(red: 1.0, green: 0.36, blue: 0.38)
        }
    }

    static func from(
        phase: ExecutionPhase,
        voiceStatus: InputController.VoiceStatus,
        hasError: Bool
    ) -> Self {
        if phase == .error || hasError { return .error }
        if phase == .paused { return .paused }
        if phase == .needsUserIntervention { return .needsAttention }
        if phase.isActiveWork { return .executing }
        if voiceStatus == .listening || voiceStatus == .following || voiceStatus == .finishing {
            return .listening
        }
        return .ready
    }
}

/// Pure geometry and persistence helper for multi-monitor launcher placement.
/// Keeps all coordinate math deterministic and unit-testable without live screens.
struct LauncherPositionRecord: Codable, Equatable, Sendable {
    var originX: CGFloat
    var originY: CGFloat
    var normalizedX: CGFloat
    var normalizedY: CGFloat
    var screenWidth: CGFloat
    var screenHeight: CGFloat
}

enum LauncherGeometry {
    static let dragThreshold: CGFloat = 4.0
    static let edgePadding: CGFloat = 12.0

    /// Returns true once pointer movement exceeds the click-vs-drag threshold.
    static func isDrag(start: CGPoint, current: CGPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragThreshold
    }

    /// Default bottom-right placement inside the primary display's visibleFrame.
    static func defaultOrigin(for size: CGSize, in visibleFrames: [CGRect]) -> CGPoint {
        guard let primary = visibleFrames.first else { return CGPoint(x: 40, y: 40) }
        return CGPoint(
            x: (primary.maxX - size.width - 24).rounded(),
            y: (primary.minY + 24).rounded()
        )
    }

    /// Clamps a frame origin to the nearest visible screen so the launcher can
    /// never be stranded outside visible bounds after monitor disconnect or resize.
    static func clampedOrigin(
        _ origin: CGPoint,
        size: CGSize,
        in visibleFrames: [CGRect],
        padding: CGFloat = edgePadding
    ) -> CGPoint {
        guard !visibleFrames.isEmpty else { return origin }
        let proposed = CGRect(origin: origin, size: size)
        let center = CGPoint(x: proposed.midX, y: proposed.midY)

        // Pick the screen that contains the center, or has the largest intersection,
        // or whose center is closest to the proposed center.
        let target: CGRect
        if let containing = visibleFrames.first(where: { $0.contains(center) }) {
            target = containing
        } else if let bestOverlap = visibleFrames
            .map({ ($0, $0.intersection(proposed)) })
            .filter({ !$0.1.isEmpty })
            .max(by: { ($0.1.width * $0.1.height) < ($1.1.width * $1.1.height) })?.0 {
            target = bestOverlap
        } else {
            target = visibleFrames.min(by: { a, b in
                let da = hypot(center.x - a.midX, center.y - a.midY)
                let db = hypot(center.x - b.midX, center.y - b.midY)
                return da < db
            }) ?? visibleFrames[0]
        }

        let minX = target.minX + padding
        let maxX = max(minX, target.maxX - size.width - padding)
        let minY = target.minY + padding
        let maxY = max(minY, target.maxY - size.height - padding)

        return CGPoint(
            x: min(max(origin.x, minX), maxX).rounded(),
            y: min(max(origin.y, minY), maxY).rounded()
        )
    }

    /// Records both absolute coordinates and display-relative normalized fractions.
    static func record(origin: CGPoint, size: CGSize, in visibleFrames: [CGRect]) -> LauncherPositionRecord {
        let clamped = clampedOrigin(origin, size: size, in: visibleFrames)
        let center = CGPoint(x: clamped.x + size.width / 2, y: clamped.y + size.height / 2)
        let screen = visibleFrames.first(where: { $0.contains(center) }) ?? visibleFrames.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let usableW = max(1, screen.width - size.width - edgePadding * 2)
        let usableH = max(1, screen.height - size.height - edgePadding * 2)
        let nx = min(1, max(0, (clamped.x - (screen.minX + edgePadding)) / usableW))
        let ny = min(1, max(0, (clamped.y - (screen.minY + edgePadding)) / usableH))
        return LauncherPositionRecord(
            originX: clamped.x,
            originY: clamped.y,
            normalizedX: nx,
            normalizedY: ny,
            screenWidth: screen.width,
            screenHeight: screen.height
        )
    }

    /// Restores a saved position against current screens. If the original display
    /// resolution changed or was disconnected, adapts cleanly inside visible bounds.
    static func restore(
        _ saved: LauncherPositionRecord?,
        size: CGSize,
        in visibleFrames: [CGRect]
    ) -> CGPoint {
        guard !visibleFrames.isEmpty else { return CGPoint(x: 40, y: 40) }
        guard let saved else { return defaultOrigin(for: size, in: visibleFrames) }

        let savedCenter = CGPoint(x: saved.originX + size.width / 2, y: saved.originY + size.height / 2)
        if let screen = visibleFrames.first(where: { $0.contains(savedCenter) }) {
            // If resolution changed significantly on the same screen, preserve relative anchor.
            let resized = abs(screen.width - saved.screenWidth) > 2 || abs(screen.height - saved.screenHeight) > 2
            if resized {
                let usableW = max(1, screen.width - size.width - edgePadding * 2)
                let usableH = max(1, screen.height - size.height - edgePadding * 2)
                let adapted = CGPoint(
                    x: screen.minX + edgePadding + saved.normalizedX * usableW,
                    y: screen.minY + edgePadding + saved.normalizedY * usableH
                )
                return clampedOrigin(adapted, size: size, in: visibleFrames)
            }
            return clampedOrigin(CGPoint(x: saved.originX, y: saved.originY), size: size, in: visibleFrames)
        }

        // Saved monitor was disconnected — clamp onto the nearest remaining display
        // using the saved relative anchor on the primary display.
        let primary = visibleFrames[0]
        let usableW = max(1, primary.width - size.width - edgePadding * 2)
        let usableH = max(1, primary.height - size.height - edgePadding * 2)
        let fallback = CGPoint(
            x: primary.minX + edgePadding + saved.normalizedX * usableW,
            y: primary.minY + edgePadding + saved.normalizedY * usableH
        )
        return clampedOrigin(fallback, size: size, in: visibleFrames)
    }
}

/// Persisted preferences for the persistent floating desktop launcher.
@MainActor
final class FloatingLauncherSettings: ObservableObject {
    static let enabledKey = "floatingLauncher.enabled"
    static let sizeKey = "floatingLauncher.size"
    static let expandedKey = "floatingLauncher.expanded"
    static let positionKey = "floatingLauncher.position"

    private let defaults: UserDefaults

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    @Published var size: LauncherSize {
        didSet { defaults.set(size.rawValue, forKey: Self.sizeKey) }
    }
    @Published var expanded: Bool {
        didSet { defaults.set(expanded, forKey: Self.expandedKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        size = defaults.string(forKey: Self.sizeKey).flatMap(LauncherSize.init(rawValue:)) ?? .medium
        expanded = defaults.object(forKey: Self.expandedKey) as? Bool ?? false
    }

    func loadPosition() -> LauncherPositionRecord? {
        guard let data = defaults.data(forKey: Self.positionKey) else { return nil }
        return try? JSONDecoder().decode(LauncherPositionRecord.self, from: data)
    }

    func savePosition(_ record: LauncherPositionRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Self.positionKey)
    }

    func resetPosition() {
        defaults.removeObject(forKey: Self.positionKey)
    }
}

/// Persistent, independently movable floating SeaDive desktop launcher.
/// Separate from OverlayController (expanded task HUD), VoicePanel, ActionPointer,
/// GuidePanel, and NSStatusItem.
@MainActor
final class FloatingLauncherController {
    let settings: FloatingLauncherSettings
    private var panel: NSPanel?
    private var screenObserver: Any?
    private var subscriptions = Set<AnyCancellable>()
    private var onToggleInterface: (() -> Void)?
    private var onOpenTuning: (() -> Void)?
    private var onOpenLog: (() -> Void)?
    private var onOpenMemory: (() -> Void)?
    private weak var commands: CommandCenter?
    private weak var inputs: InputController?
    private weak var session: LiveSession?

    var isVisible: Bool { panel?.isVisible == true }
    var currentFrame: NSRect? { panel?.frame }

    init(settings: FloatingLauncherSettings? = nil) {
        self.settings = settings ?? FloatingLauncherSettings()
    }

    func start(
        session: LiveSession,
        commands: CommandCenter,
        inputs: InputController,
        onToggleInterface: @escaping () -> Void,
        onOpenTuning: @escaping () -> Void,
        onOpenLog: @escaping () -> Void,
        onOpenMemory: @escaping () -> Void
    ) {
        self.session = session
        self.commands = commands
        self.inputs = inputs
        self.onToggleInterface = onToggleInterface
        self.onOpenTuning = onOpenTuning
        self.onOpenLog = onOpenLog
        self.onOpenMemory = onOpenMemory

        settings.$enabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                if enabled { self?.showIfNeeded() } else { self?.hide() }
            }
            .store(in: &subscriptions)

        Publishers.CombineLatest(settings.$size, settings.$expanded)
            .dropFirst()
            .sink { [weak self] _, _ in
                self?.updatePanelSize(preserveAnchor: true)
            }
            .store(in: &subscriptions)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileScreenBounds() }
        }

        if settings.enabled { showIfNeeded() }
    }

    func stop() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        subscriptions.removeAll()
        hide()
    }

    private func targetSize() -> CGSize {
        let d = settings.size.diameter
        return settings.expanded ? CGSize(width: settings.size.expandedWidth, height: d) : CGSize(width: d, height: d)
    }

    private func visibleFrames() -> [CGRect] {
        NSScreen.screens.map(\.visibleFrame)
    }

    func showIfNeeded() {
        guard settings.enabled, panel == nil,
              let session, let commands, let inputs else { return }
        let frames = visibleFrames()
        guard !frames.isEmpty else { return }

        let size = targetSize()
        let origin = LauncherGeometry.restore(settings.loadPosition(), size: size, in: frames)
        let frame = NSRect(origin: origin, size: size)

        let window = LauncherPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.title = "SeaDive Launcher"
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let rootView = FloatingLauncherView(
            session: session,
            commands: commands,
            inputs: inputs,
            settings: settings,
            onToggleExpand: { [weak self] in self?.settings.expanded.toggle() },
            onTogglePause: { [weak commands] in commands?.togglePause() },
            onCancelTask: { [weak commands] in commands?.cancel() }
        )
        let container = LauncherDragContainer(
            frame: NSRect(origin: .zero, size: size),
            onClick: { [weak self] in self?.onToggleInterface?() },
            onDragMoved: { [weak self] proposedOrigin in
                self?.movePanel(to: proposedOrigin, persist: false)
            },
            onDragEnded: { [weak self] finalOrigin in
                self?.movePanel(to: finalOrigin, persist: true)
            },
            contextMenuProvider: { [weak self] in self?.makeContextMenu() }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView = container
        panel = window
        window.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    private func movePanel(to proposedOrigin: CGPoint, persist: Bool) {
        guard let panel else { return }
        let frames = visibleFrames()
        let clamped = LauncherGeometry.clampedOrigin(proposedOrigin, size: panel.frame.size, in: frames)
        if panel.frame.origin != clamped {
            panel.setFrameOrigin(clamped)
        }
        if persist {
            settings.savePosition(LauncherGeometry.record(origin: clamped, size: panel.frame.size, in: frames))
        }
    }

    private func updatePanelSize(preserveAnchor: Bool) {
        guard let panel else { return }
        let frames = visibleFrames()
        let newSize = targetSize()
        let currentOrigin = preserveAnchor ? panel.frame.origin : LauncherGeometry.restore(settings.loadPosition(), size: newSize, in: frames)
        let clamped = LauncherGeometry.clampedOrigin(currentOrigin, size: newSize, in: frames)
        panel.setFrame(NSRect(origin: clamped, size: newSize), display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        settings.savePosition(LauncherGeometry.record(origin: clamped, size: newSize, in: frames))
    }

    func reconcileScreenBounds() {
        guard let panel else { return }
        let frames = visibleFrames()
        guard !frames.isEmpty else { return }
        let size = panel.frame.size
        let restored = LauncherGeometry.restore(settings.loadPosition(), size: size, in: frames)
        if panel.frame.origin != restored {
            panel.setFrameOrigin(restored)
        }
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: "SeaDive Launcher")
        let openItem = menu.addItem(withTitle: "Open / Hide Controls", action: #selector(LauncherMenuProxy.toggleInterface), keyEquivalent: "")
        openItem.target = menuProxy

        let expandTitle = settings.expanded ? "Collapse to Icon" : "Expand Status Pill"
        let expandItem = menu.addItem(withTitle: expandTitle, action: #selector(LauncherMenuProxy.toggleExpand), keyEquivalent: "")
        expandItem.target = menuProxy

        if commands?.busy == true {
            menu.addItem(.separator())
            let pauseTitle = commands?.isPaused == true ? "Resume Task" : "Pause Task"
            let pauseItem = menu.addItem(withTitle: pauseTitle, action: #selector(LauncherMenuProxy.togglePause), keyEquivalent: "")
            pauseItem.target = menuProxy
            let cancelItem = menu.addItem(withTitle: "Cancel Task", action: #selector(LauncherMenuProxy.cancelTask), keyEquivalent: "")
            cancelItem.target = menuProxy
        }

        menu.addItem(.separator())
        let sizeMenu = NSMenu(title: "Launcher Size")
        for option in LauncherSize.allCases {
            let item = sizeMenu.addItem(withTitle: option.rawValue, action: #selector(LauncherMenuProxy.selectSize(_:)), keyEquivalent: "")
            item.target = menuProxy
            item.representedObject = option.rawValue
            item.state = settings.size == option ? .on : .off
        }
        let sizeParent = menu.addItem(withTitle: "Size", action: nil, keyEquivalent: "")
        sizeParent.submenu = sizeMenu

        menu.addItem(.separator())
        let tuning = menu.addItem(withTitle: "Live Tuning…", action: #selector(LauncherMenuProxy.openTuning), keyEquivalent: "")
        tuning.target = menuProxy
        let logItem = menu.addItem(withTitle: "Live Log…", action: #selector(LauncherMenuProxy.openLog), keyEquivalent: "")
        logItem.target = menuProxy
        let memItem = menu.addItem(withTitle: "Task Memory…", action: #selector(LauncherMenuProxy.openMemory), keyEquivalent: "")
        memItem.target = menuProxy

        menu.addItem(.separator())
        let hideItem = menu.addItem(withTitle: "Hide Floating Launcher", action: #selector(LauncherMenuProxy.hideLauncher), keyEquivalent: "")
        hideItem.target = menuProxy
        return menu
    }

    private lazy var menuProxy = LauncherMenuProxy(controller: self)

    @MainActor
    fileprivate final class LauncherMenuProxy: NSObject {
        weak var controller: FloatingLauncherController?
        init(controller: FloatingLauncherController) { self.controller = controller }
        @objc func toggleInterface() { controller?.onToggleInterface?() }
        @objc func toggleExpand() { controller?.settings.expanded.toggle() }
        @objc func togglePause() { controller?.commands?.togglePause() }
        @objc func cancelTask() { controller?.commands?.cancel() }
        @objc func openTuning() { controller?.onOpenTuning?() }
        @objc func openLog() { controller?.onOpenLog?() }
        @objc func openMemory() { controller?.onOpenMemory?() }
        @objc func hideLauncher() { controller?.settings.enabled = false }
        @objc func selectSize(_ sender: NSMenuItem) {
            if let raw = sender.representedObject as? String, let size = LauncherSize(rawValue: raw) {
                controller?.settings.size = size
            }
        }
    }
}

private final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Handles click-vs-drag disambiguation cleanly using a 4pt threshold so
/// dragging the floating icon never triggers a stray click.
private final class LauncherDragContainer: NSView {
    private let onClick: () -> Void
    private let onDragMoved: (CGPoint) -> Void
    private let onDragEnded: (CGPoint) -> Void
    private let contextMenuProvider: () -> NSMenu?

    private var dragStartScreen: CGPoint?
    private var initialWindowOrigin: CGPoint?
    private var didDrag = false

    init(
        frame: NSRect,
        onClick: @escaping () -> Void,
        onDragMoved: @escaping (CGPoint) -> Void,
        onDragEnded: @escaping (CGPoint) -> Void,
        contextMenuProvider: @escaping () -> NSMenu?
    ) {
        self.onClick = onClick
        self.onDragMoved = onDragMoved
        self.onDragEnded = onDragEnded
        self.contextMenuProvider = contextMenuProvider
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStartScreen = NSEvent.mouseLocation
        initialWindowOrigin = window.frame.origin
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartScreen, let initialOrigin = initialWindowOrigin else { return }
        let current = NSEvent.mouseLocation
        if !didDrag && LauncherGeometry.isDrag(start: start, current: current) {
            didDrag = true
        }
        guard didDrag else { return }
        let proposed = CGPoint(
            x: initialOrigin.x + (current.x - start.x),
            y: initialOrigin.y + (current.y - start.y)
        )
        onDragMoved(proposed)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStartScreen = nil
            initialWindowOrigin = nil
            didDrag = false
        }
        if didDrag, let window {
            onDragEnded(window.frame.origin)
        } else {
            // Only treat as a click if the pointer stayed inside our bounds.
            let local = convert(event.locationInWindow, from: nil)
            if bounds.contains(local) {
                onClick()
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider()
    }
}

@MainActor
struct FloatingLauncherView: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var commands: CommandCenter
    @ObservedObject var inputs: InputController
    @ObservedObject var settings: FloatingLauncherSettings
    let onToggleExpand: () -> Void
    let onTogglePause: () -> Void
    let onCancelTask: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasError: Bool {
        !commands.busy && (session.captureError != nil || session.observationError != nil || inputs.voiceStatus == .unavailable)
    }

    private var visualState: LauncherVisualState {
        LauncherVisualState.from(
            phase: commands.execution.phase,
            voiceStatus: inputs.voiceStatus,
            hasError: hasError
        )
    }

    private var subtitle: String {
        let exec = commands.execution
        if exec.isPaused { return "Paused · \(exec.stepSummary)" }
        if exec.phase == .needsUserIntervention { return exec.interventionReason ?? "Needs your input" }
        if exec.phase.isActiveWork {
            if !exec.currentStepTitle.isEmpty { return exec.currentStepTitle }
            return exec.activity.isEmpty ? exec.phase.rawValue : exec.activity
        }
        if visualState == .listening { return "Listening…" }
        if visualState == .error { return "Needs attention" }
        return "Click to open"
    }

    var body: some View {
        let diameter = settings.size.diameter
        let accent = visualState.ringColor
        let graphite = Color(red: 0.055, green: 0.08, blue: 0.095)

        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(graphite.opacity(0.92))
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accent.opacity(hovering ? 0.28 : 0.16), .clear],
                            center: .center,
                            startRadius: 2,
                            endRadius: diameter * 0.55
                        )
                    )
                if visualState == .executing || visualState == .listening {
                    TimelineView(.animation(minimumInterval: 1.0 / 20, paused: reduceMotion)) { clock in
                        let phase = reduceMotion ? 0.5 : (sin(clock.date.timeIntervalSinceReferenceDate * 3.4) + 1) / 2
                        Circle()
                            .strokeBorder(accent.opacity(0.45 + 0.50 * phase), lineWidth: 2.2)
                            .shadow(color: accent.opacity(0.45 * phase), radius: 5)
                    }
                } else {
                    Circle()
                        .strokeBorder(accent.opacity(hovering ? 0.95 : 0.72), lineWidth: 2)
                }
                Image(systemName: "chevron.down.2")
                    .font(.system(size: settings.size.iconFontSize, weight: .black))
                    .foregroundStyle(accent)
                    .offset(y: 1)

                // Small corner status dot for paused / attention / error states.
                if visualState == .paused || visualState == .needsAttention || visualState == .error {
                    Circle()
                        .fill(accent)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(graphite, lineWidth: 1.5))
                        .offset(x: diameter * 0.30, y: -diameter * 0.30)
                }
            }
            .frame(width: diameter, height: diameter)

            if settings.expanded {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(visualState.label)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(accent)
                        if !commands.execution.verifiedSummary.isEmpty {
                            Text("· " + commands.execution.verifiedSummary)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 2)
                if commands.busy {
                    Button(action: onTogglePause) {
                        Image(systemName: commands.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(commands.isPaused ? "Resume task" : "Pause task")
                }
                Button(action: onToggleExpand) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 20, height: 24)
                }
                .buttonStyle(.plain)
                .help("Collapse launcher")
            }
        }
        .padding(.trailing, settings.expanded ? 10 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            settings.expanded
                ? AnyShapeStyle(graphite.opacity(0.90))
                : AnyShapeStyle(Color.clear),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(settings.expanded ? accent.opacity(0.45) : .clear, lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .onHover { hovering = $0 }
        .help("SeaDive · \(visualState.label) — Click to open controls, drag to move, right-click for options")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("SeaDive floating launcher, \(visualState.label)")
    }
}

@MainActor
struct LauncherToggle: View {
    @ObservedObject var settings: FloatingLauncherSettings

    var body: some View {
        Toggle("Launcher", isOn: $settings.enabled)
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("Show the persistent floating SeaDive icon on the desktop")
    }
}
