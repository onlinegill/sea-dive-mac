import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// Neither closing the popover nor closing Live tuning ends a running session.
@main
@MainActor
final class SeaDiveApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let log = LiveLog()
    private lazy var session = LiveSession(log: log, store: ConnectionStore())
    private lazy var videoCheck = VideoCheck(log: log)
    private lazy var voice = VoiceSession(log: log)
    private lazy var commands = CommandCenter(log: log)
    private lazy var inputs = InputController(voice: voice, commands: commands)
    private let guide = GuidePanel()
    private let voicePanel = VoicePanel()
    private let launcher = FloatingLauncherController()
    private let popover = NSPopover()
    private lazy var shortcut = CommandShortcut { [weak self] in self?.typeTask() }
    private var item: NSStatusItem?
    private var tuningWindow: NSWindow?
    private var logWindow: NSWindow?
    private var memoryWindow: NSWindow?
    private let memory = TaskMemory()
    private var subscriptions = Set<AnyCancellable>()
    private var unread = false
    private var hideVoiceError: Task<Void, Never>?

    static func main() {
        let app = NSApplication.shared
        let delegate = SeaDiveApp()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        commands.modelSession = session
        commands.memory = memory
        commands.showMemory = { [weak self] in self?.openMemory() }
        memory.prepare()
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.memory.prepare()
            }.store(in: &subscriptions)
        // Control Center can hide newly appended items behind a camera cutout,
        // even when isVisible is true. Suggest a spot near the clock on first use.
        // Registered defaults never overwrite a position chosen by the user.
        let itemName = "SeaDiveStatus"
        UserDefaults.standard.register(defaults: ["NSStatusItem Preferred Position " + itemName: 345.0])
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.autosaveName = itemName
        item.isVisible = true
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityIdentifier("SeaDiveControls")
        item.button?.setAccessibilityHelp("Open SeaDive controls")
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        popover.behavior = .transient
        let host = NSHostingController(rootView: MenuBar(
            session: session, voice: voice, commands: commands, inputs: inputs,
            launcherSettings: launcher.settings,
            openLog: { [weak self] in self?.openLog() },
            openTuning: { [weak self] in self?.openTuning() },
            stop: { [weak self] in self?.stopSession() },
            clearGuide: { [weak self] in self?.guide.hide() },
            resize: { [weak self] size in
                guard let self, self.popover.contentSize != size else { return }
                self.popover.contentSize = size
            }
        ))
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        session.onStop = { [weak self] in self?.stopSession() }
        session.onType = { [weak self] in self?.typeTask() }
        session.onCancelTask = { [weak self] in self?.commands.cancel() }
        session.onTogglePause = { [weak self] in self?.commands.togglePause() }
        session.onCorrectStep = { [weak self] text in self?.commands.submit(text) }
        session.shortcutAvailable = shortcut.register()
        log.record(.session, session.shortcutAvailable ? "Control–Space ready" : "Control–Space unavailable",
                   session.shortcutAvailable ? "Opens the task field from any app." : "Use Controls or ⇧⌘D in SeaDive.")
        commands.useModel = UserDefaults.standard.object(forKey: "useModel") as? Bool ?? true
        commands.$useModel.dropFirst().sink { UserDefaults.standard.set($0, forKey: "useModel") }.store(in: &subscriptions)
        Publishers.Merge3(session.$baseURL, session.$model, session.$apiKey).dropFirst(3)
            .sink { [weak self] _ in
                self?.session.clearHUDResult()
                self?.inputs.speechSettingsChanged()
                self?.commands.connectionChanged()
            }.store(in: &subscriptions)
        Publishers.CombineLatest(session.chatGPT.$signedIn, session.chatGPT.$selected).dropFirst()
            .sink { [weak self] _ in
                guard let self, self.session.provider == .chatGPT else { return }
                self.session.clearHUDResult()
                self.inputs.speechSettingsChanged()
                self.commands.connectionChanged()
                self.session.objectWillChange.send()
            }.store(in: &subscriptions)
        commands.showResult = { [weak self] in
            guard let self, self.tuningWindow?.isVisible != true else { return }
            self.showCommandMenu()
        }
        log.currentKey = { [weak self] in self?.session.apiKey ?? "" }
        log.currentDecisionKey = { [weak self] in self?.session.decisionKey ?? "" }
        commands.$progress.combineLatest(commands.$busy, commands.$result)
            .sink { [weak self] progress, busy, result in
                if self?.session.taskRunning != busy { self?.session.taskRunning = busy }
                self?.session.activeStep = busy ? progress : nil
                self?.session.taskActivity = busy ? result : ""
            }.store(in: &subscriptions)
        commands.$execution
            .sink { [weak self] snapshot in
                self?.session.execution = snapshot
            }.store(in: &subscriptions)
        inputs.beforeCommand = { [weak self] in self?.guide.hide() }
        commands.$mode.dropFirst().sink { [weak self] _ in self?.guide.hide() }.store(in: &subscriptions)
        commands.highlight = { [weak self] rect, label in
            self?.guide.show(rect: rect, label: label)
        }
        commands.closeMenu = { [weak self] in self?.popover.performClose(nil) }
        inputs.objectWillChange
            .receive(on: RunLoop.main)
            .compactMap { [weak self] in self?.inputs.voiceStatus }
            .removeDuplicates()
            .sink { [weak self] status in
                guard let self else { return }
                self.hideVoiceError?.cancel()
                if status == .unavailable {
                    self.voicePanel.show(voice: self.voice, inputs: self.inputs)
                    self.hideVoiceError = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        if self?.voice.errorMessage != nil { self?.voicePanel.hide() }
                    }
                } else if self.inputs.microphone || (status == .off && self.voicePanel.isVisible) {
                    // Muting keeps the same bar and position for one-click unmute.
                    // Stop all explicitly dismisses it.
                    self.voicePanel.show(voice: self.voice, inputs: self.inputs)
                } else {
                    self.voicePanel.hide()
                }
                self.refreshIcon()
            }.store(in: &subscriptions)
        session.$state.combineLatest(session.$observing)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &subscriptions)
        session.$answer.merge(with: commands.$result)
            .merge(with: voice.$errorMessage.compactMap { $0 }, session.$captureError.compactMap { $0 },
                   session.$observationError.compactMap { $0 })
            .receive(on: RunLoop.main).sink { [weak self] reply in
                guard let self, !reply.isEmpty, !self.popover.isShown, !self.unread else { return }
                self.unread = true
                self.refreshIcon()
            }.store(in: &subscriptions)
        Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                self?.session.measure()
                self?.inputs.maintainListening()
            }.store(in: &subscriptions)
        refreshIcon()
        inputs.start(session)
        launcher.start(
            session: session,
            commands: commands,
            inputs: inputs,
            onToggleInterface: { [weak self] in self?.togglePopover(nil) },
            onOpenTuning: { [weak self] in self?.openTuning() },
            onOpenLog: { [weak self] in self?.openLog() },
            onOpenMemory: { [weak self] in self?.openMemory() }
        )
        if session.decisions.enabled == true && session.decisions.source == .laya {
            let raw = (session.decisions.gateway ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let baseURL = raw.isEmpty ? DecisionService.layaDefaultBaseURL : raw
            if LayaAddonManager.isLocalURL(baseURL), LayaAddonManager.locateBinary() != nil {
                Task { @MainActor [weak self] in
                    await self?.session.layaAddon.ensureRunningIfLocal(baseURL: baseURL)
                }
            }
        }
        openTuning()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openTuning()
        return true
    }

    private func refreshIcon() {
        guard let button = item?.button else { return }
        let capturing = session.state == .live
        let observing = session.observing
        let listening = voice.isReceivingAudio
        let screen = observing ? "Sending video" : (capturing ? "Local screen" : "Screen off")
        let audio = inputs.voiceStatus.rawValue
        let description = "SeaDive · " + screen + " · " + audio + (unread ? " · New reply" : "")
        button.image = MenuIcon.image(capturing: capturing, observing: observing,
                                      listening: listening, unread: unread)
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown { popover.performClose(nil) }
        else { showCommandMenu(fromStatusItem: sender is NSStatusBarButton) }
    }

    @objc private func typeTask() {
        commands.setEditingUpdate(true)
        showCommandMenu()
        session.focusCommand &+= 1
    }

    @objc private func listenNow() { inputs.listenNow() }

    private func showCommandMenu(fromStatusItem: Bool = false) {
        commands.rememberFrontmostApp()
        unread = false
        refreshIcon()
        NSApp.activate()
        if !popover.isShown {
            // A status item may exist even if macOS has no room to draw it.
            // The main Controls menu, HUD and keyboard must still open the panel.
            if let button = item?.button, button.window != nil,
               fromStatusItem || (item?.isVisible == true && button.window?.occlusionState.contains(.visible) == true) {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
            if !popover.isShown {
                if tuningWindow?.isVisible != true || tuningWindow?.isMiniaturized == true { openTuning() }
                if let view = tuningWindow?.contentView {
                    let rect = NSRect(x: view.bounds.midX, y: view.isFlipped ? 48 : view.bounds.height - 48,
                                      width: 1, height: 1)
                    popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
                }
            }
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc private func openTuning() {
        popover.performClose(nil)
        if tuningWindow == nil {
            let view = Dashboard(session: session, check: videoCheck, commands: commands, inputs: inputs,
                                 launcherSettings: launcher.settings,
                                 openLog: { [weak self] in self?.openLog() },
                                 showControls: { [weak self] in self?.togglePopover(nil) })
                .frame(minWidth: 900, minHeight: 590)
                .preferredColorScheme(.dark)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "SeaDive · Live tuning"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1060, height: 785))
            window.center()
            window.setFrameAutosaveName("SeaDiveTuning")
            tuningWindow = window
        }
        NSApp.activate()
        tuningWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func openLog() {
        popover.performClose(nil)
        if logWindow == nil {
            let view = LiveLogView(log: log).frame(minWidth: 680, minHeight: 420)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "SeaDive · Live log"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 820, height: 540))
            window.center()
            window.setFrameAutosaveName("SeaDiveLiveLog")
            logWindow = window
        }
        NSApp.activate()
        logWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func openMemory() {
        popover.performClose(nil)
        if memoryWindow == nil {
            let view = TaskMemoryView(memory: memory, commands: commands, session: session) { [weak self] in
                self?.memoryWindow?.close()
                self?.openTuning()
            }.frame(minWidth: 780, minHeight: 520)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "SeaDive · Task memory"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 940, height: 650))
            window.center()
            window.setFrameAutosaveName("SeaDiveTaskMemory")
            memoryWindow = window
        }
        NSApp.activate()
        memoryWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === tuningWindow {
            videoCheck.reset()
            tuningWindow = nil
        } else if window === logWindow {
            logWindow = nil
        } else if window === memoryWindow {
            memoryWindow = nil
        }
    }

    private func stopSession() {
        videoCheck.reset()
        inputs.setMicrophone(false)
        commands.stopSession()
        guide.hide()
        voicePanel.hide()
        session.stop()
        log.record(.session, "Session stopped")
        unread = false
        refreshIcon()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if commands.busy { commands.cancel(reason: "SeaDive closed") }
        guard memory.saving else { return .terminateNow }
        Task {
            await memory.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        launcher.stop()
        session.layaAddon.stopServer(updateStatus: false)
        shortcut.unregister()
        session.flushKey()
        session.flushDecisionKey()
        stopSession()
    }

    // Route Cmd-C/V/X/A to focused fields.
    private func installMenus() {
        let menu = NSMenu()
        let app = NSMenu(title: "SeaDive")
        let commandsMenu = NSMenu(title: "Controls")
        let controls = commandsMenu.addItem(withTitle: "Show Controls", action: #selector(togglePopover(_:)), keyEquivalent: "d")
        controls.keyEquivalentModifierMask = [.command, .shift]
        controls.target = self
        let type = commandsMenu.addItem(withTitle: "Type a Task…", action: #selector(typeTask), keyEquivalent: " ")
        type.keyEquivalentModifierMask = [.control]
        type.target = self
        commandsMenu.addItem(.separator())
        let settings = app.addItem(withTitle: "Live tuning…", action: #selector(openTuning), keyEquivalent: ",")
        settings.target = self
        commandsMenu.addItem(withTitle: "Live tuning…", action: #selector(openTuning), keyEquivalent: "").target = self
        commandsMenu.addItem(withTitle: "Live log…", action: #selector(openLog), keyEquivalent: "l").target = self
        commandsMenu.addItem(withTitle: "Task memory…", action: #selector(openMemory), keyEquivalent: "y").target = self
        let listen = commandsMenu.addItem(withTitle: "Listen Now", action: #selector(listenNow), keyEquivalent: "l")
        listen.keyEquivalentModifierMask = [.command, .shift]
        listen.target = self
        app.addItem(withTitle: "Quit SeaDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for submenu in [app, edit, commandsMenu, window] {
            let entry = NSMenuItem()
            menu.addItem(entry)
            entry.submenu = submenu
        }
        NSApp.mainMenu = menu
    }
}

private let emerald = Color(red: 0.40, green: 0.92, blue: 0.70)
private let graphite = Color(red: 0.054, green: 0.067, blue: 0.078)

private extension View {
    func panel() -> some View {
        padding(18)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.09)))
    }
}

@MainActor
struct Dashboard: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var check: VideoCheck
    var commands: CommandCenter?
    var inputs: InputController?
    var launcherSettings: FloatingLauncherSettings?
    var openLog: () -> Void = {}
    var showControls: () -> Void = {}
    @State private var inspectingControls = false
    @State private var showDiagnostics = false
    @State private var headerOnly = false
    @AppStorage("fastLogoCoordinates") private var fastCoordinates = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            if let commands, let inputs {
                TaskBar(commands: commands, inputs: inputs, session: session) { inspectingControls = true }
                .sheet(isPresented: $inspectingControls) {
                    ControlInspector(inspect: { try await commands.inspectActiveApp() }) {
                        commands.highlight?($0, $1)
                    }
                }
            }
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 16) {
                        ProviderSettings(session: session, check: check)
                            .disabled(session.observing || commands?.busy == true)
                            .panel()
                        if let commands {
                            DecisionModelSettings(session: session, commands: commands).panel()
                        }
                        if let error = session.captureError { warning(error) }
                        HStack(spacing: 16) {
                            monitor
                            controls.frame(width: 300).panel()
                        }
                        if let inputs, let commands, session.provider.supportsSpeech {
                            ReplyVoiceSettings(inputs: inputs, commands: commands).panel()
                        }
                        if session.provider.customServer { observation.panel() }
                    }
                    .padding(20)
                }
                .onChange(of: check.comparison != nil) { _, ready in
                    guard ready else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        reader.scrollTo("logo-result", anchor: .bottom)
                    }
                }
            }
        }
        .background(graphite)
        .tint(emerald)
        .onChange(of: headerOnly) { check.reset(clearModels: false) }
        .onChange(of: fastCoordinates) { check.reset(clearModels: false) }
        .onChange(of: session.provider) { check.reset() }
        .onChange(of: session.baseURL) { check.reset() }
        .onChange(of: session.model) { check.reset(clearModels: false) }
        .onChange(of: session.apiKey) { check.reset() }
        .onChange(of: session.observing) { if session.observing { check.reset(clearModels: false) } }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.down.2")
                .font(.system(size: 18, weight: .black))
                .frame(width: 34, height: 34)
                .foregroundStyle(graphite)
                .background(emerald, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text("SeaDive").font(.title2.bold())
            Divider().frame(height: 19)
            Text("Live tuning").font(.title3).foregroundStyle(.secondary)
            Spacer()
            Button(action: showControls) { Label("Controls", systemImage: "menubar.arrow.up.rectangle") }
                .help("Show controls (⇧⌘D). Press Control–Space to type from any app.")
            Button(action: openLog) { Label("Live log", systemImage: "list.bullet.rectangle") }
                .help("See voice, action and model events (⌘L)")
            if let launcherSettings {
                LauncherToggle(settings: launcherSettings)
            }
            Toggle("Floating HUD", isOn: $session.showHUD)
                .toggleStyle(.switch).controlSize(.small)
                .disabled(session.state != .live)
                .help("Show task progress and screen status in a floating panel")
            switch session.state {
            case .idle:
                Button { session.start() } label: {
                    Label("Start capture", systemImage: "play.fill").foregroundStyle(graphite)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r", modifiers: .command)
            case .starting, .live:
                Button { session.pauseScreen() } label: {
                    Label("Stop capture", systemImage: "stop.fill")
                }
                .keyboardShortcut(.escape, modifiers: [])
                .buttonStyle(.borderedProminent)
                .tint(.red)
            case .stopping:
                Text("Stopping…").foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 22).padding(.vertical, 15)
    }

    private var monitor: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Main display", systemImage: "display").font(.headline)
                Spacer()
                if session.state == .live {
                    Label(session.observing ? "Observing" : "Local preview", systemImage: "circle.fill")
                        .font(.callout.weight(.medium)).foregroundStyle(emerald)
                } else {
                    Text(session.state == .starting ? "Connecting…" : "Offline")
                        .foregroundStyle(.secondary)
                }
            }
            PreviewSurface(frames: session.frames, waiting: session.state != .idle)
                .frame(minHeight: 236, maxHeight: .infinity)
            HStack(spacing: 20) {
                metric("Applied limit", session.appliedFPS.map { "\($0) FPS" } ?? "—")
                metric("Observed", session.measuredFPS.map { String(format: "%.1f FPS", $0) } ?? "—")
                metric("Buffered samples", session.observing ? String(session.sampleCount) : "—")
                Spacer()
            }
            Text("The observed rate counts new frames and may fall to zero on a still screen.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .panel()
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .monospaced).weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Video settings").font(.headline)
                Spacer()
                Button("Reset") { session.tuning = Tuning() }
                    .buttonStyle(.borderless)
            }
            knob("Capture rate", "Maximum new frames from the display.",
                 $session.tuning.captureFPS, 5...60, 1, "FPS")
            knob("Model sampling", "Frames kept per second for each clip.",
                 $session.tuning.modelFPS, 1...12, 1, "FPS")
            knob("Video window", "How far back each clip looks.",
                 $session.tuning.window, 1...8, 0.5, "s")
            knob("Update interval", "Minimum time between model requests.",
                 $session.tuning.interval, 0.25...4, 0.25, "s")
            timingHint
        }
    }

    private func knob(_ label: String, _ help: String, _ value: Binding<Double>,
                      _ range: ClosedRange<Double>, _ step: Double, _ unit: String) -> some View {
        let reading = String(format: "%g", value.wrappedValue) + " " + unit
        return VStack(alignment: .leading, spacing: 4) {
            Divider().padding(.bottom, 4)
            HStack {
                Text(label).fontWeight(.medium)
                Spacer()
                Text(reading).monospacedDigit().foregroundStyle(emerald)
            }
            Text(help).font(.caption).foregroundStyle(.secondary)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(label).accessibilityValue(reading).accessibilityHint(help)
        }
    }

    private var timingHint: some View {
        let tuning = session.tuning
        let gap = tuning.interval - tuning.window
        var messages: [String] = []
        if tuning.modelFPS > tuning.captureFPS { messages.append("Capture limits unique frames.") }
        if gap > 0 { messages.append(String(format: "%g s gaps between clips.", gap)) }
        let hint = gap == 0 ? "Clips meet without overlap." : String(format: "%g s target overlap", -gap)
        return Text(messages.isEmpty ? hint : messages.joined(separator: " "))
            .font(.callout.weight(.medium))
            .foregroundStyle(messages.isEmpty ? emerald : Color.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var observation: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Screen descriptions", systemImage: "eye").font(.headline)
                Text(session.status).foregroundStyle(session.observing ? emerald : Color.secondary)
                Spacer()
                if session.observing {
                    Button("Stop observing") { session.endObservation() }
                } else {
                    Button("Start observing") { session.beginObservation() }
                        .disabled(!session.allowsClips || check.running || session.state != .live || [session.baseURL, session.model, session.prompt]
                            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                }
            }
            Text("Optional. Start observing sends repeated screen clips for descriptions. Voice and typed tasks work with this off. SeaDive windows are excluded.")
                .foregroundStyle(.secondary)
            VStack(spacing: 8) {
                TextField("Observation prompt", text: $session.prompt)
            }
            .disabled(session.observing)
            .textFieldStyle(.roundedBorder)
            HStack(spacing: 12) {
                Toggle("Include detail frame", isOn: $session.includeDetail)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                Text("When a change flashes briefly, send one extra still from the clip. Requires video and image support.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !session.observing {
                endpointCheck
                if showDiagnostics, let comparison = check.comparison {
                    LogoComparisonView(comparison: comparison).padding(.bottom, 4).id("logo-result")
                }
            }
            if let error = session.observationError { warning(error) }
            if !session.answer.isEmpty {
                Divider()
                HStack {
                    Text("Last observation").foregroundStyle(emerald)
                    if let seconds = session.lastLatency {
                        Text(String(format: "Response in %.2f s", seconds))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                Text(session.answer).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var endpointCheck: some View {
        let unavailable = check.loadingModels || [session.baseURL, session.model].contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if check.running {
                    Button("Cancel test") { check.reset(clearModels: false) }
                    ProgressView().controlSize(.small)
                    Text(check.progress).foregroundStyle(.secondary)
                } else {
                    Button {
                        check.start(baseURL: session.baseURL, model: session.model, key: session.apiKey)
                    } label: {
                        Label("Test video", systemImage: "film")
                    }
                    .disabled(unavailable)
                    .help("Send one generated MP4 and ask this model to identify the colors in order")
                    Button {
                        check.testReplay(baseURL: session.baseURL, model: session.model, key: session.apiKey)
                    } label: {
                        Label("Test replay", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(unavailable)
                    .help("Send two prerecorded pipeline clips and check which row flashed first")
                    if let report = check.feedback {
                        Label(report.message, systemImage: report.success ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(report.success ? emerald : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } else {
                        Text("These tests use sample clips. No desktop or mic access.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            DisclosureGroup("Diagnostics", isExpanded: $showDiagnostics) {
                HStack(spacing: 12) {
                    Button {
                        check.compareLogo(baseURL: session.baseURL, model: session.model, key: session.apiKey,
                                          headerOnly: headerOnly, fast: fastCoordinates)
                    } label: {
                        Label("Compare logo", systemImage: "scope")
                    }
                    .disabled(unavailable)
                    .help("Compare GitHub’s page markup with the model’s prediction on one unmarked public screenshot.")
                    Picker("Image sent to the model", selection: $headerOnly) {
                        Text("Full view").tag(false)
                        Text("Header only").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 192)
                    .help("Header only sends the top 200 points of the same browser view.")
                    Toggle("Fast coordinates (logo only)", isOn: $fastCoordinates)
                        .toggleStyle(.switch).controlSize(.small).fixedSize()
                        .help("Ask vLLM to disable thinking and return structured coordinates for this test.")
                    Text("Mac tasks get positions from Accessibility.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            }
            .disabled(check.running || check.loadingModels)
        }
        .font(.callout)
    }

    private func warning(_ text: String) -> some View {
        let isScreenPermission = text.localizedCaseInsensitiveContains("Screen Recording") ||
            text.localizedCaseInsensitiveContains("Screen & System Audio Recording")
        return HStack(alignment: .center, spacing: 12) {
            Label(text, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isScreenPermission {
                Button("Open Screen Recording Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
                if session.state == .idle {
                    Button("Retry") { session.start() }
                        .controlSize(.small)
                }
            }
        }
    }
}

@MainActor
private struct PreviewSurface: View {
    @ObservedObject var frames: PreviewFrames
    let waiting: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            graphite
            if let image = frames.image {
                GeometryReader { proxy in
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Live main display preview")
            } else {
                VStack(spacing: 10) {
                    ZStack {
                        Circle().fill(emerald.opacity(0.06)).frame(width: 76, height: 76)
                        Circle().stroke(emerald.opacity(pulse ? 0.05 : 0.35))
                            .frame(width: 76, height: 76)
                            .scaleEffect(pulse ? 1.42 : 1)
                        Image(systemName: "viewfinder").font(.system(size: 38))
                            .foregroundStyle(emerald)
                    }
                    .padding(.bottom, 12)
                    .accessibilityHidden(true)
                    Text(waiting ? "Waiting for a frame" : "Ready to preview").font(.title3.bold())
                    Text("Capture stays on this Mac until you start observing.")
                        .foregroundStyle(.secondary)
                }
                .onAppear {
                    if !reduceMotion {
                        withAnimation(.easeInOut(duration: 2).repeatForever()) { pulse = true }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct ReplyVoiceSettings: View {
    @ObservedObject var inputs: InputController
    @ObservedObject var commands: CommandCenter
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                DisclosureGroup(isExpanded: $expanded) {
                    HStack {
                        TextField("Speech model", text: $inputs.speechModel)
                        TextField("Voice ID", text: $inputs.speechVoice)
                        Button("Use defaults") {
                            inputs.speechModel = OpenAICompatibleSpeaker.defaultModel
                            inputs.speechVoice = OpenAICompatibleSpeaker.defaultVoice
                        }
                    }.textFieldStyle(.roundedBorder).padding(.top, 6)
                    Text("Uses the same API base and saved key. Only reply text goes to the speech endpoint. Recognition stays on this Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("OpenAI-compatible voice", systemImage: "waveform").font(.headline)
                    Text(inputs.speakReplies ? inputs.speechModel + " · " + inputs.speechVoice : "Spoken replies off")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if inputs.hasReply {
                    Button("Stop voice") { inputs.stopSpeaking() }
                } else {
                    Button("Test voice") { inputs.testVoice() }
                        .disabled(commands.busy || inputs.canFinish || inputs.voiceStatus == .finishing)
                        .help("Send a short sample sentence to the configured speech model and play its reply.")
                }
            }
            if let reason = inputs.speechError {
                Text(reason).foregroundStyle(.orange).font(.callout).textSelection(.enabled)
            }
        }
    }
}

private struct TaskBar: View {
    @ObservedObject var commands: CommandCenter
    @ObservedObject var inputs: InputController
    @ObservedObject var session: LiveSession
    let inspect: () -> Void

    @FocusState private var typing: Bool
    private var planning: Bool { commands.modelTasksEnabled }

    private var fieldTitle: String {
        if commands.planning { return "Correct the current task or add a follow-up" }
        let prompt = planning ? "Describe a task" : "Type a local command"
        return session.shortcutAvailable ? prompt + "  ·  Control–Space from any app" : prompt
    }

    private func sendTask() {
        let request = commands.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !commands.busy || commands.planning else { return }
        typing = false
        commands.draft = ""
        commands.submit(request)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 14) {
                Text("Mac tasks").font(.headline)
                    .help("Press Control–Space from any app to type a task")
                Picker("Task mode", selection: $commands.mode) {
                    ForEach(CommandCenter.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize().disabled(commands.busy)
                .help("Watch reads local information. Guide points out controls. Act can run tasks with the selected model.")
                Button(action: inspect) { Label("Mac controls", systemImage: "scope") }
                    .help("Inspect the last active app locally. No screen or labels are sent.")
                if let show = commands.showMemory {
                    Button(action: show) { Label("Memory", systemImage: "clock.arrow.circlepath") }
                        .help("Find earlier tasks, inspect results or change how long tasks are kept (⌘Y).")
                }
                Spacer()
                if planning && session.provider.supportsSpeech {
                    Toggle("Speak replies", isOn: $inputs.speakReplies)
                        .help("Send reply text to the configured speech endpoint. The microphone pauses during playback.")
                }
                if commands.mode == .act {
                    Toggle("Use model", isOn: $commands.useModel)
                        .disabled(commands.busy)
                        .help("Act runs tasks automatically. The model can receive controls and snapshots of the target window.")
                }
                Toggle("Microphone", isOn: Binding(get: { inputs.microphone }, set: { inputs.setMicrophone($0) }))
                    .help(commands.localTaskHint ?? "With the microphone on, speech in any app can reach the model and start tasks. Say “stop” to interrupt.")
            }
            .toggleStyle(.switch).controlSize(.small)
            HStack(spacing: 9) {
                let ready = inputs.voiceStatus == .listening || inputs.voiceStatus == .following
                Label(inputs.voiceStatus.rawValue, systemImage: ready ? "waveform" : "mic")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(ready ? Color.mint : Color.secondary)
                    .fixedSize()
                TranscriptText(text: inputs.voiceHint, followSpeech: inputs.canFinish, limit: 72)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if inputs.canFinish {
                    Button("Finish") { inputs.finishUtterance() }
                } else if !commands.busy {
                    Button("Listen now") { inputs.listenNow() }
                        .disabled(!inputs.canListenNow)
                        .help("Start a fresh listening session and interrupt any spoken reply (⇧⌘L)")
                }
            }
            .controlSize(.small)
            if !session.shortcutAvailable {
                Text("Control–Space is in use. Open Controls here or press ⇧⌘D in SeaDive.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if commands.incompleteDraft != nil {
                HStack {
                    Text("Speech was incomplete. Edit the draft or say it again.").foregroundStyle(.orange)
                    Spacer()
                    Button("Discard") { commands.draft = "" }
                }.font(.callout)
            } else if let heard = commands.heardRequest {
                TranscriptText(text: "Heard “\(heard)”").font(.callout).textSelection(.enabled)
            }
            if let progress = commands.progress {
                PlanStrip(progress: progress)
            }
            PendingInputView(commands: commands)
            if commands.busy {
                HStack {
                    if !commands.isPaused { ProgressView().controlSize(.small) }
                    Text(commands.execution.phase.rawValue)
                        .font(.caption.bold())
                        .foregroundStyle(commands.isPaused ? Color.orange : emerald)
                    Text(commands.result).lineLimit(2)
                    Spacer()
                    Button(commands.isPaused ? "Resume" : "Pause") { commands.togglePause() }
                    Button("Cancel") { commands.cancel() }
                }
            }
            if !commands.busy || commands.planning {
                HStack {
                    TextField(fieldTitle,
                              text: Binding(get: { commands.draft }, set: { inputs.updateTypedDraft($0) }))
                        .textFieldStyle(.roundedBorder).focused($typing).onSubmit { sendTask() }
                        .simultaneousGesture(TapGesture().onEnded { commands.setEditingUpdate(true) })
                        .onExitCommand { typing = false; inputs.endTyping() }
                    Button(commands.planning ? "Update task" : (planning ? "Run task" : "Run locally"), action: sendTask)
                        .disabled(commands.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .buttonStyle(.borderedProminent)
                }
            }
            if !commands.result.isEmpty && !commands.planning && commands.incompleteDraft == nil {
                TranscriptText(text: commands.result, limit: 98)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else if planning && !commands.busy {
                Text("Speech in any app can start a task when the microphone is on. The selected model can receive controls and window images. Actions run automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let hint = commands.localTaskHint, !commands.busy {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: typing) { _, focused in if !focused { inputs.endTyping() } }
        .onDisappear { inputs.endTyping() }
        .padding(.horizontal, 22).padding(.bottom, 12)
    }
}

struct PendingInputView: View {
    @ObservedObject var commands: CommandCenter

    var body: some View {
        if let memory = commands.memory { SelectedMemory(memory: memory) }
        if commands.heldInputCount > 0 {
            HStack {
                Label("\(commands.heldInputCount) waiting for the unfinished task. Say or type “keep going” to retry.",
                      systemImage: "pause.circle")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.orange)
                Spacer()
                Button("Discard") { commands.discardFollowUps() }.buttonStyle(.borderless)
                    .help("Forget these waiting requests")
            }.font(.callout)
        } else if commands.pendingInputCount > 0 {
            Label("\(commands.pendingInputCount) pending · Cancel stops the task and follow-ups.",
                  systemImage: "list.bullet").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PlanStrip: View {
    let progress: TaskProgress
    @State private var showChecklist = false

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(progress.recovering ? "Replanning" : "Task plan")
                        .font(.caption.weight(.semibold)).foregroundStyle(progress.recovering ? Color.orange : emerald)
                    Text("Step \(progress.index + 1) of \(progress.steps.count)").font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: progress.title).font(.headline).lineLimit(1)
            }
            Spacer()
            Button { showChecklist.toggle() } label: {
                HStack(spacing: 7) {
                    ForEach(progress.checklist.items, id: \.step) { item in
                        Image(systemName: item.symbol).foregroundStyle(checkColor(item.state))
                    }
                    Text(progress.checklist.summary).monospacedDigit().font(.callout)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Inspect the task checklist")
            .accessibilityLabel("Task checklist, " + progress.checklist.summary)
            .popover(isPresented: $showChecklist, arrowEdge: .bottom) {
                ChecklistView(progress: progress)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(emerald.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }
}


private func checkColor(_ state: TaskChecklist.State) -> Color {
    switch state {
    case .pending: .secondary
    case .verified: emerald
    case .working: .white
    case .checking: .cyan
    case .blocked: .orange
    }
}

struct ChecklistView: View {
    let progress: TaskProgress
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Task checklist").font(.headline)
                Spacer()
                Text(progress.checklist.summary).font(.callout).foregroundStyle(emerald).monospacedDigit()
            }
            Divider()
            ForEach(progress.checklist.items, id: \.step) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: item.symbol).foregroundStyle(checkColor(item.state))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: progress.steps[item.step - 1])
                            .fontWeight(.medium)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(item.description).font(.caption).foregroundStyle(checkColor(item.state))
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: 340).padding(18)
        .background(graphite)
        .preferredColorScheme(.dark)
    }
}
