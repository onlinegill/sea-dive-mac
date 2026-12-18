import AppKit
import SwiftUI

private let mint = Color(red: 0.44, green: 0.95, blue: 0.78)

enum MenuIcon {
    // A fixed footprint keeps the item from disappearing behind a camera
    // cutout as capture, microphone and unread states change.
    static let side: CGFloat = 16
    static func image(capturing: Bool, observing: Bool, listening: Bool, unread: Bool) -> NSImage {
        let accent = NSColor(srgbRed: 0.44, green: 0.95, blue: 0.78, alpha: 1)
        let ink = NSColor(srgbRed: 0.05, green: 0.07, blue: 0.08, alpha: 1)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            accent.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4.5, yRadius: 4.5).fill()
            let mark = NSBezierPath()
            mark.lineWidth = 1.9
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            for y in [CGFloat(11.5), 7.5] {
                mark.move(to: NSPoint(x: 4, y: y))
                mark.line(to: NSPoint(x: 8, y: y - 3.25))
                mark.line(to: NSPoint(x: 12, y: y))
            }
            ink.setStroke()
            mark.stroke()
            func badge(_ x: CGFloat, _ color: NSColor) {
                let dot = NSBezierPath(ovalIn: NSRect(x: x, y: 11.5, width: 4, height: 4))
                dot.lineWidth = 1
                color.setFill()
                dot.fill()
                dot.stroke()
            }
            if unread { badge(0.5, .systemBlue) }
            if observing || listening { badge(11.5, observing ? .systemRed : .systemOrange) }
            return true
        }
        image.isTemplate = false
        return image
    }
}

@MainActor
struct MenuBar: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var voice: VoiceSession
    @ObservedObject var commands: CommandCenter
    @ObservedObject var inputs: InputController
    @ObservedObject var launcherSettings: FloatingLauncherSettings
    @AppStorage("showActionPointer") private var showActionPointer = true
    let openLog: () -> Void
    let openTuning: () -> Void
    let stop: () -> Void
    let clearGuide: () -> Void
    let resize: (CGSize) -> Void
    @FocusState private var typing: Bool
    @State private var wantsFocus = false
    @State private var lastFocusRequest = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var listening: Bool { inputs.voiceStatus == .listening || inputs.voiceStatus == .following }
    private var canType: Bool { !commands.busy || commands.planning }
    private var screenOn: Bool { session.state == .live || session.state == .starting }
    private var status: String {
        if commands.busy { return "Task running" }
        if inputs.voiceStatus != .off { return inputs.voiceStatus.rawValue }
        if session.state == .starting { return "Starting…" }
        if session.observing { return session.status }
        if session.state == .live { return "Local preview" }
        return "Ready"
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.down.2")
                    .font(.system(size: 16, weight: .black)).foregroundStyle(mint)
                Text("SeaDive").font(.title3.bold())
                Spacer()
                Circle().fill(screenOn || listening ? mint : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(status).font(.callout).lineLimit(1)
                Menu {
                    Toggle("Screen at launch", isOn: $inputs.screenAtLaunch)
                    Toggle("Microphone at launch", isOn: $inputs.microphoneAtLaunch)
                    Divider()
                    Toggle("Floating desktop launcher", isOn: $launcherSettings.enabled)
                    if launcherSettings.enabled {
                        Toggle("Expand launcher status pill", isOn: $launcherSettings.expanded)
                        Picker("Launcher size", selection: $launcherSettings.size) {
                            ForEach(LauncherSize.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Button("Reset launcher position") { launcherSettings.resetPosition() }
                    }
                    Divider()
                    Toggle("Show action pointer", isOn: $showActionPointer)
                    if commands.mode == .act {
                        Toggle("Use model", isOn: $commands.useModel).disabled(commands.busy)
                    }
                    if commands.modelTasksEnabled && session.provider.supportsSpeech {
                        Toggle("Speak replies", isOn: $inputs.speakReplies)
                    }
                    if let open = commands.showMemory { Button("Task memory…", action: open) }
                    Button("Forget conversation") { commands.forgetConversation(eraseRecent: true) }
                        .disabled(commands.busy || !commands.hasContext)
                } label: {
                    Image(systemName: "gearshape")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Settings")
                .help("Startup, model and voice settings")
            }
            modes
            sources
            Divider()
            composer
            if let text = commands.noteText {
                HStack(spacing: 8) {
                    Image(systemName: "pin.fill").foregroundStyle(mint)
                    Text(verbatim: text).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Clear overlay") { commands.clearScreenNote() }
                        .buttonStyle(.borderless).fixedSize()
                }
                .font(.callout)
            }
            feedback
            Divider()
            HStack {
                Button(action: openTuning) { Label("Live tuning…", systemImage: "slider.horizontal.3") }
                Spacer()
                Button(action: openLog) { Label("Live log…", systemImage: "list.bullet.rectangle") }
                    .help("See commands, responses and errors (⌘L)")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            Button {
                wantsFocus = false
                typing = false
                stop()
            } label: {
                HStack {
                    Image(systemName: "stop.fill").foregroundStyle(.red)
                    Text("Stop session").fontWeight(.medium)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Stop screen capture, model requests and microphone input. Cancel pending commands.")
        }
        .frame(width: 320)
        .padding(16)
        .fixedSize()
        .background {
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size, initial: true) { _, size in resize(size) }
            }
        }
        .tint(mint)
        .background(Color(red: 0.065, green: 0.098, blue: 0.12).opacity(0.84))
        .preferredColorScheme(.dark)
        .task(id: session.focusCommand) {
            let request = session.focusCommand
            guard request != lastFocusRequest else { return }
            // Let the status item popover become key before asking for its field editor.
            await Task.yield()
            guard !Task.isCancelled else { return }
            lastFocusRequest = request
            wantsFocus = !canType
            if canType { typing = true }
        }
        .onChange(of: canType) {
            if !canType { typing = false }
            else if wantsFocus {
                wantsFocus = false
                typing = true
            }
        }
        .defaultFocus($typing, false)
        .onChange(of: typing) { _, focused in if !focused { inputs.endTyping() } }
        .onDisappear {
            wantsFocus = false
            typing = false
            inputs.endTyping()
        }
    }

    private var modes: some View {
        HStack(spacing: 2) {
            ForEach(CommandCenter.Mode.allCases, id: \.rawValue) { mode in
                let active = mode == commands.mode
                Button {
                    guard !active else { return }
                    typing = false
                    commands.mode = mode
                } label: {
                    Text(mode.rawValue).fontWeight(active ? .semibold : .regular)
                        .frame(maxWidth: .infinity).frame(height: 28)
                        .foregroundStyle(active ? Color.black : Color.white)
                        .background(active ? mint : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(commands.busy)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.14)))
    }

    private var sources: some View {
        VStack(spacing: 9) {
            switchRow("Screen", icon: "display", detail: session.measuredFPS.map {
                session.observing ? "Sending clips" : String(format: "Local · %.1f FPS", $0)
            } ?? "Main display", on: Binding(get: { screenOn }, set: { enabled in
                if enabled { session.start() } else { session.pauseScreen() }
            }))
            .help("Show the main display locally. Turn on screen descriptions separately to send video.")
            .disabled(session.state == .stopping)
            HStack {
                if inputs.canFinish {
                    Button("Finish") { inputs.finishUtterance() }.buttonStyle(.borderless)
                } else if !commands.busy {
                    Button("Listen now") { inputs.listenNow() }.buttonStyle(.borderless)
                        .disabled(!inputs.canListenNow)
                }
                switchRow("Microphone", icon: "mic", detail: inputs.voiceStatus.rawValue,
                          on: Binding(get: { inputs.microphone }, set: { enabled in
                    if enabled { typing = false }
                    inputs.setMicrophone(enabled)
                }))
                .help(commands.localTaskHint ?? "Speech in any app can go to the model and start tasks. Switch off to stop listening.")
            }
            Divider()
            switchRow("Screen descriptions", icon: "video", detail: session.observing ? "On" : "Off", on: Binding(
                get: { session.observing }, set: { enabled in
                    if enabled { session.beginObservation() } else { session.endObservation() }
                }
            ))
            .disabled(!session.allowsClips || session.state != .live || (!session.observing &&
                [session.baseURL, session.model, session.prompt].contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }))
            .help("Send repeated screen clips to the model for descriptions. Leave off for commands.")
            HStack {
                Text(session.provider == .chatGPT ? "ChatGPT plan" : session.model).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(session.observing ? "Sending video" : "Video sharing off")
                    .foregroundStyle(session.observing ? mint : Color.secondary)
            }
            .font(.caption)
        }
    }

    private func switchRow(_ title: String, icon: String, detail: String, on: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 18)
            Text(title).fixedSize()
            Spacer(minLength: 2)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .truncationMode(.middle).help(detail)
            Toggle(title, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private var example: String {
        switch commands.mode {
        case .watch: return "What window is active?"
        case .guide: return "Show me Search"
        case .act: return "Open Downloads"
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { typing = true } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(mint)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)
                .accessibilityLabel("Focus command field")
                .help("Type a command (⌘K)")
                TextField(commands.planning ? "Correct this task or add a follow-up" :
                          (commands.modelTasksEnabled ? "Describe a task" : "Type a local command"),
                          text: Binding(get: { commands.draft }, set: { inputs.updateTypedDraft($0) }))
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .simultaneousGesture(TapGesture().onEnded { commands.setEditingUpdate(true) })
                    .onSubmit { submit() }
                    .onExitCommand { typing = false }
                Button(action: submit) {
                    if commands.modelTasksEnabled {
                        Text(commands.planning ? "Update" : "Run task").font(.callout.bold())
                    } else {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(commands.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(commands.planning ? "Update task" :
                    (commands.modelTasksEnabled ? "Run task" : "Submit command"))
                .help("Send command (Return)")
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(typing ? mint.opacity(0.85) : Color.white.opacity(0.12))
                    .shadow(color: mint.opacity(typing ? 0.35 : 0), radius: 5)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: typing)
            .disabled(!canType)
            PendingInputView(commands: commands)
            if commands.incompleteDraft != nil {
                HStack {
                    Text("Incomplete speech. Check the draft.").foregroundStyle(.orange)
                    Spacer()
                    Button("Discard") { commands.draft = "" }
                }
            } else if let heard = commands.heardRequest {
                TranscriptText(text: "Heard “\(heard)”", limit: 66)
                    .font(.caption).textSelection(.enabled)
            }
            if commands.planning {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if !commands.isPaused { ProgressView().controlSize(.small) }
                        Text(commands.execution.phase.rawValue)
                            .font(.caption.bold())
                            .foregroundStyle(commands.isPaused ? Color.orange : mint)
                        if !commands.execution.targetSummary.isEmpty {
                            Text("· " + commands.execution.targetSummary)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if !commands.execution.verifiedSummary.isEmpty {
                            Text(commands.execution.verifiedSummary)
                                .font(.caption).foregroundStyle(mint).monospacedDigit()
                        }
                    }
                    HStack {
                        Text(commands.progress?.title ?? "Planning next step…").font(.callout).lineLimit(2)
                        Spacer()
                        Button(commands.isPaused ? "Resume" : "Pause") { commands.togglePause() }
                            .buttonStyle(.borderless)
                        Button("Cancel") { commands.cancel(); clearGuide() }
                    }
                }
            } else if commands.draft.isEmpty && !voice.transcript.isEmpty && voice.errorMessage != nil {
                Button("Edit transcript") {
                    commands.draft = voice.transcript
                    typing = true
                }
                .buttonStyle(.borderless)
            } else if commands.draft.isEmpty {
                HStack {
                    Button { commands.draft = example; typing = true } label: {
                        Label(example, systemImage: "text.bubble")
                    }
                    .help("Fill the command field with an example")
                    if commands.mode == .guide && commands.noteText == nil {
                        Spacer()
                        Button {
                            commands.draft = "Overlay: "
                            typing = true
                        } label: {
                            Label("Screen note", systemImage: "pin")
                        }
                        .help("Add text after the prefix, then press Return to pin it on screen")
                    }
                }
                .font(.callout)
                .buttonStyle(.borderless)
            } else {
                HStack {
                    Text(typing ? "Return to send · Esc to leave" : "⌘K to resume typing")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") { commands.draft = ""; typing = true }
                        .buttonStyle(.borderless)
                }
                .font(.callout)
            }
        }
    }

    private func submit() {
        let command = commands.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, canType else { return }
        typing = false
        commands.draft = ""
        clearGuide()
        commands.submit(command)
    }

    @ViewBuilder private var feedback: some View {
        let errors = [voice.errorMessage, session.captureError, session.observationError].compactMap { $0 }
        if !errors.isEmpty || !voice.transcript.isEmpty || !commands.result.isEmpty || (session.observing && !session.answer.isEmpty) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !commands.result.isEmpty { Text(commands.result) }
                    if !voice.transcript.isEmpty { Text(voice.transcript).foregroundStyle(.secondary) }
                    ForEach(errors.indices, id: \.self) { index in Text(errors[index]).foregroundStyle(.orange) }
                    if let file = commands.screenshot {
                        HStack {
                            Button("Open PNG") { NSWorkspace.shared.open(file) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(mint)
                    }
                    if !commands.busy && session.observing && !session.answer.isEmpty {
                        Text("Last observation").foregroundStyle(mint)
                        Text(session.answer)
                    }
                }
                .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(height: 84)
        }
    }
}
