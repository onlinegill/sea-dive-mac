import Combine
import Foundation

/// The menu switches control this session. Only the launch preferences survive a restart.
@MainActor
final class InputController: ObservableObject {
    enum VoiceStatus: String {
        case off = "Mic off"
        case unavailable = "Mic unavailable"
        case waiting = "Waiting for screen"
        case starting = "Starting mic…"
        case retrying = "Reconnecting…"
        case listening = "Listening"
        case finishing = "Transcribing…"
        case typing = "Paused for typing"
        case speaking = "Speaking"
        case working = "Working"
        case following = "Listening…"
    }

    @Published var screenAtLaunch: Bool {
        didSet { defaults.set(screenAtLaunch, forKey: "screenAtLaunch") }
    }
    @Published var microphoneAtLaunch: Bool {
        didSet { defaults.set(microphoneAtLaunch, forKey: "microphoneAtLaunch") }
    }
    @Published private(set) var microphone = false
    @Published var speakReplies: Bool {
        didSet {
            defaults.set(speakReplies, forKey: "speakReplies")
            if !speakReplies { stopSpeaking() }
        }
    }
    @Published var speechModel: String {
        didSet { defaults.set(speechModel, forKey: "speechModel"); speechSettingsChanged() }
    }
    @Published var speechVoice: String {
        didSet { defaults.set(speechVoice, forKey: "speechVoice"); speechSettingsChanged() }
    }
    @Published private(set) var speechError: String?
    @Published private(set) var playingReply = false
    var hasReply: Bool { speech != nil }
    private let speaker: any ReplySpeaker
    @Published private var speech: Task<Void, Never>?
    private let defaults: UserDefaults
    private let voice: VoiceSession
    private weak var screenSession: LiveSession?
    private let commands: CommandCenter
    private let listen: () -> Void
    @Published private var editing = false
    @Published private var waitingForScreen = false
    @Published private var retrying = false
    private var typingTimeout: Task<Void, Never>?
    private var resume: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    var beforeCommand: (() -> Void)?

    init(voice: VoiceSession, commands: CommandCenter, defaults: UserDefaults = .standard,
         speaker: (any ReplySpeaker)? = nil,
         listen: (() -> Void)? = nil) {
        self.voice = voice
        self.commands = commands
        self.defaults = defaults
        self.listen = listen ?? { voice.start() }
        speakReplies = defaults.bool(forKey: "speakReplies")
        screenAtLaunch = defaults.object(forKey: "screenAtLaunch") as? Bool ?? true
        microphoneAtLaunch = defaults.object(forKey: "microphoneAtLaunch") as? Bool ?? true
        self.speaker = speaker ?? OpenAICompatibleSpeaker()
        speechModel = defaults.string(forKey: "speechModel") ?? OpenAICompatibleSpeaker.defaultModel
        speechVoice = defaults.string(forKey: "speechVoice") ?? OpenAICompatibleSpeaker.defaultVoice
        commands.mode = defaults.string(forKey: "commandMode").flatMap(CommandCenter.Mode.init(rawValue:)) ?? .act
        commands.$mode.sink { [weak self] mode in
            guard let self else { return }
            self.defaults.set(mode.rawValue, forKey: "commandMode")
            self.voice.modeName = mode.rawValue
            self.pause()
            self.schedule()
        }.store(in: &subscriptions)
        commands.wantsSpokenReply = { [weak self] in self?.speakReplies == true && self?.commands.modelSession?.provider.supportsSpeech == true }
        commands.speechInProgress = { [weak voice] in
            guard let voice else { return false }
            return voice.hasPendingSpeech
        }
        commands.onInputBoundary = { [weak self] in
            guard let self, self.microphone, self.voice.isActive else { return }
            // An explicit stop or change of recipient invalidates late callbacks
            // and any audio already staged for the next recognition request.
            self.voice.stop()
            self.schedule(after: .zero)
        }
        commands.$pendingInputCount.sink { [weak voice] count in
            voice?.waitingPhrases = count
        }.store(in: &subscriptions)
        voice.onCancelTask = { [weak commands] in commands?.cancel() }
        commands.$progress.combineLatest(commands.$result).sink { [weak voice] progress, status in
            guard let progress else { voice?.taskStatus = ""; return }
            voice?.taskStatus = progress.caption + (status.isEmpty ? "" : "\n" + status)
        }.store(in: &subscriptions)
        voice.onStop = { [weak self] in self?.setMicrophone(false) }
        voice.continuousListening = true
        voice.onIdle = { [weak self] in self?.schedule() }
        voice.onRetry = { [weak self] delay in
            self?.schedule(after: delay, reconnecting: true)
        }
        // Forward changes relevant to the controls, without redrawing the dashboard
        // for every audio buffer. Focus and the microphone switch don't tell us
        // whether the engine is actually receiving audio.
        voice.$isListening.combineLatest(voice.$isStarting, voice.$isFinishing, voice.$hasAudio)
            .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        voice.$transcript.combineLatest(voice.$response, voice.$errorMessage, commands.$busy)
            .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        voice.$errorMessage.compactMap { $0 }.sink { [weak self] _ in
            // Keep errors and partial text available for editing. Do not loop on denied permissions.
            self?.cancelResume()
            self?.microphone = false
        }.store(in: &subscriptions)
        commands.$mode.combineLatest(commands.$useModel).sink { [weak self] mode, useModel in
            guard let self else { return }
            self.voice.modelVoice = mode == .act && useModel && self.commands.modelSession != nil
            if !self.voice.modelVoice { self.stopSpeaking() }
        }.store(in: &subscriptions)
        voice.$transcript.filter { !$0.isEmpty }.sink { [weak self] _ in
            // New speech takes precedence over a reply still being generated.
            guard let self, self.hasReply, !self.playingReply else { return }
            self.stopSpeaking()
        }.store(in: &subscriptions)
        voice.onIncomplete = { [weak self] text in
            guard let self, self.canListen, self.voice.modelVoice else { return }
            guard let request = Self.directedRequest(text) else { return }
            guard self.commands.draft.isEmpty else {
                self.voice.showResponse("Speech was incomplete. Try again. Your typed draft is unchanged.")
                return
            }
            self.commands.recoverVoiceDraft(request)
            self.voice.showResponse("I only caught part of that. Check the draft or say it again.")
            if !self.commands.busy { self.commands.showResult?() }
        }
        voice.onCommand = { [weak self] text in
            guard let self, self.canListen else { return }
            defer { self.schedule(after: .zero) }
            guard let request = Self.directedRequest(text) else { return }
            if self.commands.busy {
                let words = request.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                // Emergency stops do not wait for the model or more speech.
                if CommandCenter.isStop(words) {
                    self.commands.cancel(reason: "Stopped by voice")
                    self.voice.showResponse("Task cancelled.")
                    return
                }
                if ["yes", "ok", "okay", "confirm", "approve"].contains(words) {
                    self.commands.log.record(.decision, "Speech ignored", "An acknowledgement cannot approve an action.",
                                             trace: self.voice.trace)
                    return
                }
            }
            self.beforeCommand?()
            self.commands.submit(request, source: .voice, voiceTrace: self.voice.trace,
                                 partialSpeech: self.voice.usedPartial, speech: self.voice.timecode)
        }
        commands.onBusy = { [weak self] busy in
            guard let self else { return }
            if busy {
                self.clearTypingPause()
                self.stopSpeaking()
            }
            // Busy transitions must never cut off an in-progress utterance.
            if !self.voice.isActive && !self.retrying { self.schedule(after: .zero) }
        }
        commands.onOutcome = { [weak self] source, text in
            guard let self else { return }
            self.screenSession?.presentResult(text)
            if source == .voice {
                // An empty outcome means the model heard background conversation.
                self.voice.showResponse(text)
                if self.microphone && !text.isEmpty && self.speakReplies && self.voice.modelVoice { self.speak(text) }
            }
        }
    }

    static func directedRequest(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let prefix = #"(?i)^\s*(?:hey[\s,]+)?dive\s*deck\b[\s,:.!?–—-]*"#
        if let match = text.range(of: prefix, options: .regularExpression) {
            let request = String(text[match.upperBound...])
            return request.isEmpty ? nil : request
        }
        return text
    }

    func start(_ session: LiveSession) {
        screenSession = session
        session.$showHUD.combineLatest(session.$hudCollapsed, session.$taskRunning, session.$hudResult)
            .sink { [weak voice] visible, collapsed, running, result in
                let show = visible && !collapsed && (running || !result.isEmpty)
                if voice?.hudShowsTask != show { voice?.hudShowsTask = show }
            }.store(in: &subscriptions)
        commands.log.record(.session, "SeaDive started · " + commands.mode.rawValue,
                            "Screen \(screenAtLaunch ? "on" : "off") · Microphone \(microphoneAtLaunch ? "on" : "off") · Clip sharing off")
        if screenAtLaunch {
            session.start()
            // Let macOS complete its Screen Recording prompt before asking about speech.
            if session.state == .starting && !voice.authorized {
                waitingForScreen = true
                session.$state.first { $0 == .live || $0 == .idle }
                    .receive(on: RunLoop.main).sink { [weak self] _ in
                        self?.waitingForScreen = false
                        self?.schedule()
                    }.store(in: &subscriptions)
            }
        }
        if microphoneAtLaunch { setMicrophone(true, atLaunch: true) }
    }

    func setMicrophone(_ enabled: Bool, atLaunch: Bool = false) {
        if !atLaunch && waitingForScreen { waitingForScreen = false }
        // Start the local preview when starting a new voice session. Respect
        // both an explicit Screen-off choice and the user's launch preference.
        if enabled && !microphone && !atLaunch, let session = screenSession,
           screenAtLaunch && !session.manuallyPaused && session.state == .idle {
            session.start()
        }
        microphone = enabled
        clearTypingPause()
        cancelResume()
        commands.log.record(.session, enabled ? "Voice mode enabled" : "Microphone muted",
                            enabled ? "Listening in all apps. No wake phrase required." :
                            (commands.busy ? "The current task continues. Use Cancel task to stop it." : ""))
        if enabled {
            if canListen && !voice.isActive { listen() }
        } else {
            // A submitted task owns its own lifetime. Only discard unfinished input.
            stopSpeaking()
            voice.stop(keepResponse: commands.busy)
        }
    }

    var voiceStatus: VoiceStatus {
        if voice.errorMessage != nil { return .unavailable }
        if !microphone { return .off }
        if waitingForScreen { return .waiting }
        if playingReply { return .speaking }
        if editing { return .typing }
        if retrying { return .retrying }
        if voice.isFinishing { return .finishing }
        if commands.busy { return voice.isListening && voice.hasAudio ? .following : .working }
        if voice.isListening && voice.hasAudio { return .listening }
        return .starting
    }

    var voiceHint: String {
        switch voiceStatus {
        case .off: return "Turn on the microphone to speak a request."
        case .unavailable: return voice.errorMessage ?? "Check your microphone and try again."
        case .waiting: return "Waiting for Screen Recording permission. You can start voice separately."
        case .starting: return "Waiting for audio from the Mac’s input device."
        case .retrying: return "Retrying the microphone and on-device speech automatically."
        case .typing: return "Listening resumes when you stop typing."
        case .speaking: return "Listening resumes after the reply. Listen now cuts the reply short."
        case .working: return "The task is running. Waiting for microphone audio."
        case .following:
            if !voice.transcript.isEmpty { return voice.transcript }
            if commands.pendingInputCount > 0 { return "\(commands.pendingInputCount) pending · Say “stop” to cancel all." }
            return "You can give a correction, add another request, or say “stop”."
        case .finishing: return voice.transcript.isEmpty ? "Waiting for the final words." : voice.transcript
        case .listening:
            if !voice.transcript.isEmpty { return voice.transcript }
            if hasReply { return "Preparing a spoken reply. You can keep talking." }
            if let speechError { return speechError + " You can keep talking." }
            if !voice.response.isEmpty && commands.result.isEmpty { return voice.response }
            let input = voice.inputName.map { $0 + " · " } ?? ""
            if let hint = commands.localTaskHint { return input + hint }
            return input + "Say your request, then pause for about two seconds. No wake phrase needed."
        }
    }

    var canListenNow: Bool { !commands.busy && !voice.isFinishing && !voice.isStarting }
    var canFinish: Bool { voice.isListening && !voice.transcript.isEmpty }

    func finishUtterance() {
        if canFinish { voice.finish() }
    }

    /// Manual recovery also interrupts a spoken reply, without changing the reply preference.
    func listenNow() {
        guard canListenNow else { return }
        if canFinish { return } // Never discard speech already in progress.
        stopSpeaking()
        if voice.isActive { voice.stop() }
        setMicrophone(true)
    }

    // Only writes from a text field count. SwiftUI can focus a newly restored
    // field after a task, and that focus can persist while other apps are active.
    func updateTypedDraft(_ text: String) {
        guard commands.draft != text else { return }
        stopSpeaking()
        commands.draft = text
        if commands.planning { commands.setEditingUpdate(true) }
        guard microphone, !commands.busy else { return }
        if !editing {
            editing = true
            pause()
        }
        typingTimeout?.cancel()
        typingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            self?.endTyping()
        }
    }

    func endTyping() {
        commands.setEditingUpdate(false)
        guard editing else { return }
        clearTypingPause()
        schedule()
    }

    private func clearTypingPause() {
        typingTimeout?.cancel()
        typingTimeout = nil
        if editing { editing = false }
    }

    func maintainListening(at now: ContinuousClock.Instant = .now) {
        guard canListen, resume == nil else { return }
        if voice.isActive {
            voice.checkAudio(at: now)
        } else if voice.errorMessage == nil {
            commands.log.record(.voice, "Resuming microphone", "The listening session ended unexpectedly.")
            listen()
        }
    }

    private var canListen: Bool {
        microphone && !waitingForScreen && !editing && !playingReply
    }

    func speechSettingsChanged() {
        stopSpeaking()
        speechError = nil
    }

    func stopSpeaking() {
        guard speech != nil else { return }
        speech?.cancel()
        speech = nil
        speaker.stop()
        playingReply = false
        schedule()
    }

    func testVoice() {
        guard !commands.busy, !canFinish, !voice.isFinishing else { return }
        speak("SeaDive is ready. What would you like to do next?", preview: true)
    }

    private func speak(_ text: String, preview: Bool = false) {
        guard !text.isEmpty, let connection = commands.modelSession, connection.provider.supportsSpeech,
              connection.provider.accepts(connection.baseURL) else { return }
        stopSpeaking()
        speechError = nil
        let reply = text.hasPrefix("Model · ") ? String(text.dropFirst(8)) : text
        let activity = ModelActivity(log: commands.log, title: preview ? "Testing the voice" : "Preparing a spoken reply",
                                     baseURL: connection.baseURL, model: speechModel, key: connection.apiKey,
                                     detail: "Voice · " + speechVoice)
        let request: URLRequest
        do {
            request = try VideoEndpoint.speechRequest(baseURL: connection.baseURL, apiKey: connection.apiKey,
                                                       model: speechModel, voice: speechVoice, text: reply,
                                                       decisionKey: connection.decisionKey)
        } catch {
            speechError = error.localizedDescription
            activity.finish("Speech unavailable", error.localizedDescription, success: false)
            return
        }
        speech = Task { [weak self, speaker] in
            do {
                try await speaker.prepare(request)
                try Task.checkCancellation()
                guard let self else { return }
                guard !self.commands.busy, !self.canFinish, !self.voice.isFinishing,
                      preview || (self.microphone && self.speakReplies && self.voice.modelVoice) else {
                    self.stopSpeaking()
                    return
                }
                // Keep listening throughout inference. Only pause recognition
                // for real playback, so a slow endpoint cannot mute the user.
                self.playingReply = true
                self.pause()
                try speaker.play()
                activity.update("Playing spoken reply", self.speechModel + " · " + self.speechVoice)
                repeat { try await Task.sleep(for: .milliseconds(100)) } while speaker.isSpeaking
                try Task.checkCancellation()
                activity.finish("Spoken reply finished", self.speechModel)
            } catch {
                guard !Task.isCancelled else {
                    activity.update("Spoken reply interrupted")
                    return
                }
                let reason = (error as? ObservationError)?.localizedDescription ?? "Speech unavailable."
                self?.speechError = reason
                activity.finish("Speech unavailable", reason, success: false)
            }
            guard !Task.isCancelled, let self else { return }
            speaker.stop()
            self.speech = nil
            self.playingReply = false
            self.schedule()
        }
    }

    private func pause() {
        cancelResume()
        if voice.isActive { voice.stop() }
    }

    private func cancelResume() {
        resume?.cancel()
        resume = nil
        if retrying { retrying = false }
    }

    private func schedule(after delay: Duration = .milliseconds(150), reconnecting: Bool = false) {
        cancelResume()
        guard canListen, !voice.isActive else { return }
        if reconnecting { retrying = true }
        resume = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.resume = nil
            if self.retrying { self.retrying = false }
            guard self.canListen, !self.voice.isActive else { return }
            self.listen()
        }
    }
}
