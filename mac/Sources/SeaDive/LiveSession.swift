import Combine
import CoreGraphics
import Foundation

struct Tuning: Codable {
    var captureFPS = 30.0
    var modelFPS = 2.0
    var window = 4.0
    var interval = 1.0
}

// Keep frame-rate updates local to the preview view.
@MainActor
final class PreviewFrames: ObservableObject {
    @Published var image: CGImage?
}

@MainActor
final class LiveSession: ObservableObject {
    enum State { case idle, starting, live, stopping }

    let log: LiveLog
    let frames = PreviewFrames()
    let layaAddon = LayaAddonManager()
    // The HUD can stop the whole session, while the Screen switch only stops capture.
    var onStop: (() -> Void)?
    var onType: (() -> Void)?
    var onCancelTask: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onCorrectStep: ((String) -> Void)?
    @Published var hudCollapsed = false
    @Published var taskRunning = false {
        didSet { if taskRunning && !oldValue { clearHUDResult() } }
    }
    @Published private(set) var hudResult = ""
    private var resultTimeout: Task<Void, Never>?

    func clearHUDResult() {
        resultTimeout?.cancel()
        resultTimeout = nil
        hudResult = ""
    }

    func presentResult(_ text: String) {
        guard showHUD, !hudCollapsed, !text.isEmpty else { return }
        clearHUDResult()
        hudResult = text.hasPrefix("Model · ") ? String(text.dropFirst(8)) : text
        let lifetime = VoiceSession.readingTime(hudResult)
        resultTimeout = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.hudResult = ""
        }
    }
    @Published var focusCommand = 0
    @Published var shortcutAvailable = false
    @Published var activeStep: TaskProgress?
    @Published var taskActivity = ""
    @Published var execution = ExecutionSnapshot()
    var hudTitle: String {
        if let activeStep { return "Step \(activeStep.index + 1) of \(activeStep.steps.count)" }
        if taskRunning || !taskActivity.isEmpty { return "Task" }
        if !hudResult.isEmpty { return "Result" }
        if observing { return "Screen descriptions" }
        return "Local preview"
    }
    var hudDetail: String {
        if let activeStep { return activeStep.title + (taskActivity.isEmpty ? "" : "\n" + taskActivity) }
        if !taskActivity.isEmpty { return taskActivity }
        if taskRunning { return "Planning your request…" }
        if !hudResult.isEmpty { return hudResult }
        if observing { return answer.isEmpty ? status : answer }
        return "Screen descriptions are off. Use your voice or type a task."
    }
    @Published private(set) var state = State.idle
    private(set) var manuallyPaused = false
    @Published private(set) var appliedFPS: Int?
    @Published private(set) var measuredFPS: Double?
    @Published private(set) var captureError: String?
    @Published private(set) var observing = false
    @Published private(set) var status = "Local preview only"
    @Published private(set) var answer = ""
    @Published private(set) var lastLatency: Double?
    @Published private(set) var observationError: String?
    @Published private(set) var sampleCount = 0
    @Published var showHUD = false {
        didSet {
            if showHUD && state == .live { overlay.show(session: self) }
            else {
                hudCollapsed = false
                clearHUDResult()
                overlay.hide()
            }
        }
    }

    private let store: ConnectionStore?
    private var profiles = [String: ModelProfile]()
    private var switching = false
    @Published private(set) var provider = ModelProvider.compatible
    @Published var fastPlanning: Bool? { didSet { saveSettings() } }
    var useFastPlanning: Bool { fastPlanning ?? model.lowercased().contains("qwen") }
    var allowsClips: Bool { provider.customServer && provider.accepts(baseURL) }
    lazy var chatGPT: ChatGPTAccounts = {
        let accounts = ChatGPTAccounts(defaults: store?.defaults,
            keys: store?.keys is KeychainKeys ? KeychainKeys(service: KeychainKeys.namespace + ".chatgpt") : nil)
        accounts.onModel = { [weak self] slug in
            guard let self, self.provider == .chatGPT else { return }
            self.model = slug
        }
        return accounts
    }()
    private var pendingKey: Task<Void, Never>?
    private var dirtyKey = false
    @Published private(set) var keyStatus = ""
    @Published private(set) var keyError = false
    @Published var baseURL = "http://127.0.0.1:8000/v1" {
        willSet {
            if !switching && VideoEndpoint.scope(newValue) != VideoEndpoint.scope(baseURL) { flushKey() }
        }
        didSet {
            guard store != nil, !switching else { return }
            if VideoEndpoint.scope(baseURL) != VideoEndpoint.scope(oldValue) { loadKey() }
            saveSettings()
        }
    }
    @Published var model = ModelProvider.compatible.suggestedModel { didSet { saveSettings() } }
    @Published var decisions = DecisionSettings() {
        willSet {
            if !switching && newValue.keyScope != decisions.keyScope { flushDecisionKey() }
        }
        didSet {
            if !switching && oldValue.keyScope != decisions.keyScope { loadDecisionKey() }
            saveSettings()
        }
    }
    private var pendingDecisionKey: Task<Void, Never>?
    private var dirtyDecisionKey = false
    @Published private(set) var decisionKey = ""
    @Published private(set) var decisionKeyStatus = ""
    @Published private(set) var decisionKeyError = false
    @Published private(set) var apiKey = ""
    @Published var prompt = "Briefly describe what changed on this screen, in order." { didSet { saveSettings() } }
    @Published var includeDetail = false { didSet { saveSettings() } }
    @Published var tuning = Tuning() {
        didSet {
            saveSettings()
            if tuning.captureFPS != oldValue.captureFPS { scheduleUpdate() }
            if observing && (tuning.modelFPS != oldValue.modelFPS || tuning.window != oldValue.window) {
                beginObservation()
            }
        }
    }

    private let capture = DisplayCapture()
    private let video = VideoObserver()
    private let overlay = OverlayController()
    private var observationStart = 0.0
    private var revision = 0
    private var updateTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var request: ModelActivity?
    private var frameCount = 0
    private var measuredFrom = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // Only the app opts into persistence. Tests and previews use isolated sessions.
    init(log: LiveLog? = nil, store: ConnectionStore? = nil) {
        self.log = log ?? LiveLog()
        self.store = store
        if let saved = store?.load() {
            provider = saved.provider ?? .compatible
            profiles = saved.profiles ?? [:]
            if let local = profiles.removeValue(forKey: "local"), ModelProvider.compatible.accepts(local.baseURL) {
                let current = profiles[ModelProvider.compatible.rawValue]
                if provider == .compatible && saved.baseURL == local.baseURL {
                    profiles["otherCompatible"] = current
                    profiles[ModelProvider.compatible.rawValue] = local
                } else if current == nil {
                    profiles[ModelProvider.compatible.rawValue] = local
                } else {
                    profiles["otherCompatible"] = local
                }
            }
            fastPlanning = saved.fastPlanning
            baseURL = saved.baseURL
            model = saved.model
            prompt = saved.prompt
            includeDetail = saved.includeDetail
            tuning = saved.tuning
            decisions = (saved.decisions ?? DecisionSettings()).migratingLegacyDefault()
        }
        loadKey()
        loadDecisionKey()
        if provider == .chatGPT { chatGPT.resume() }
    }

    private func rememberProfile() {
        guard provider.accepts(baseURL) else { return }
        profiles[provider.rawValue] = ModelProfile(baseURL: baseURL, model: model,
                                                   decisions: decisions, fastPlanning: fastPlanning)
    }

    var otherServer: String? {
        guard provider == .compatible, let other = profiles["otherCompatible"],
              provider.accepts(other.baseURL), other.baseURL != baseURL else { return nil }
        return other.baseURL
    }

    func selectOtherServer() {
        guard otherServer != nil, let other = profiles["otherCompatible"] else { return }
        flushKey()
        flushDecisionKey()
        guard !dirtyKey && !dirtyDecisionKey else { return }
        if observing { endObservation() }
        rememberProfile()
        profiles["otherCompatible"] = profiles[provider.rawValue]
        switching = true
        baseURL = other.baseURL
        model = other.model
        decisions = other.decisions ?? .init()
        fastPlanning = other.fastPlanning
        switching = false
        loadKey()
        loadDecisionKey()
        saveSettings()
    }

    func selectProvider(_ next: ModelProvider) {
        guard next != provider else { return }
        flushKey()
        flushDecisionKey()
        guard !dirtyKey && !dirtyDecisionKey else { return }
        if observing { endObservation() }
        if provider == .chatGPT { chatGPT.pause() }
        rememberProfile()
        switching = true
        provider = next
        let saved = profiles[next.rawValue].flatMap { next.accepts($0.baseURL) ? $0 : nil }
        baseURL = saved?.baseURL ?? next.baseURL
        model = saved?.model ?? next.suggestedModel
        decisions = saved?.decisions ?? DecisionSettings.initial(for: next)
        fastPlanning = next.customServer ? saved?.fastPlanning : nil
        switching = false
        loadKey()
        loadDecisionKey()
        saveSettings()
        if next == .chatGPT { chatGPT.resume() }
    }

    func makeEndpoint() throws -> VideoEndpoint {
        let plan = provider == .chatGPT ? try chatGPT.inference(model: model) : nil
        return try VideoEndpoint(baseURL: baseURL, model: model, apiKey: apiKey, decisions: decisions,
                                 provider: provider, fastPlanning: fastPlanning, plan: plan, decisionKey: decisionKey)
    }

    func decisionConnection(timeout: TimeInterval? = nil) throws -> DecisionConnection {
        try DecisionConnection(settings: decisions, provider: provider, baseURL: baseURL,
                               planner: model, sharedKey: apiKey, separateKey: decisionKey,
                               timeout: timeout)
    }

    func selectDecisionService(_ next: DecisionService) {
        guard decisions.source != next, next != .shared || provider.customServer else { return }
        flushDecisionKey()
        guard !dirtyDecisionKey else { return }
        let gateway: String?
        if next == .laya {
            let existing = (decisions.gateway ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            gateway = existing.isEmpty ? DecisionService.layaDefaultBaseURL : existing
        } else {
            gateway = decisions.gateway
        }
        decisions = DecisionSettings(enabled: decisions.enabled, model: next.defaultID, service: next,
                                     gateway: gateway)
    }

    private func loadDecisionKey() {
        pendingDecisionKey?.cancel()
        dirtyDecisionKey = false
        decisionKey = ""
        decisionKeyStatus = ""
        decisionKeyError = false
        guard let store, let scope = decisions.keyScope else { return }
        do {
            decisionKey = try store.keys.read(scope)
            if !decisionKey.isEmpty { decisionKeyStatus = "Saved in Keychain" }
        } catch {
            decisionKeyError = true
            decisionKeyStatus = "Couldn’t read the decision key from Keychain."
        }
    }

    func editDecisionKey(_ value: String) {
        guard decisions.keyScope != nil else { return }
        decisionKey = value
        guard store != nil else { return }
        pendingDecisionKey?.cancel()
        dirtyDecisionKey = true
        decisionKeyError = false
        decisionKeyStatus = "Saving decision key…"
        pendingDecisionKey = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            self?.flushDecisionKey()
        }
    }

    func flushDecisionKey() {
        pendingDecisionKey?.cancel()
        pendingDecisionKey = nil
        guard dirtyDecisionKey, let store else { return }
        let value = decisionKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scope = decisions.keyScope, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            decisionKeyStatus = "Check the decision endpoint and key. Key not saved."
            decisionKeyError = true
            return
        }
        do {
            try store.keys.save(value, for: scope)
            dirtyDecisionKey = false
            decisionKeyStatus = value.isEmpty ? "Decision key removed" : "Saved in Keychain"
            decisionKeyError = false
        } catch {
            decisionKeyStatus = "Couldn’t update the decision key in Keychain."
            decisionKeyError = true
        }
    }

    private func saveSettings() {
        guard let store, !switching else { return }
        rememberProfile()
        store.save(ModelSettings(baseURL: baseURL, model: model, prompt: prompt,
                                 includeDetail: includeDetail, tuning: tuning, decisions: decisions,
                                 provider: provider, profiles: profiles, fastPlanning: fastPlanning))
    }

    private func loadKey() {
        pendingKey?.cancel()
        dirtyKey = false
        apiKey = ""
        keyStatus = ""
        keyError = false
        guard provider != .chatGPT, provider.accepts(baseURL), VideoEndpoint.permitsKey(baseURL), let store, let scope = VideoEndpoint.scope(baseURL) else { return }
        do {
            apiKey = try store.keys.read(scope)
            if !apiKey.isEmpty { keyStatus = "Saved in Keychain" }
        } catch {
            keyStatus = "Keychain unavailable. Reopen the app or re-enter the key."
            keyError = true
        }
    }

    func editKey(_ value: String) {
        guard provider != .chatGPT, provider.accepts(baseURL), VideoEndpoint.permitsKey(baseURL) else { return }
        apiKey = value
        guard store != nil else { return }
        pendingKey?.cancel()
        dirtyKey = true
        keyError = false
        keyStatus = "Saving key…"
        pendingKey = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            self?.flushKey()
        }
    }

    func flushKey() {
        pendingKey?.cancel()
        pendingKey = nil
        guard dirtyKey, let store else { return }
        let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider != .chatGPT, provider.accepts(baseURL), VideoEndpoint.permitsKey(baseURL), let scope = VideoEndpoint.scope(baseURL),
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            keyStatus = "Check the endpoint and key. Key not saved."
            keyError = true
            return
        }
        do {
            try store.keys.save(value, for: scope)
            dirtyKey = false
            keyError = false
            keyStatus = value.isEmpty ? "Key removed" : "Saved in Keychain"
        } catch {
            keyStatus = value.isEmpty ? "Couldn’t remove the saved key." : "Couldn’t save the key to Keychain."
            keyError = true
        }
    }

    func start() {
        guard state == .idle else { return }
        manuallyPaused = false
        captureError = nil
        observationError = nil
        answer = ""
        state = .starting
        revision += 1
        let session = revision
        let fps = Int(tuning.captureFPS)
        log.record(.session, "Starting screen capture", "Main display · up to \(fps) FPS · local only")
        Task { [self] in
            guard revision == session else { return }
            do {
                try await capture.start(fps: fps, onFrame: { [weak self] image, time in
                    guard let self, self.revision == session else { return }
                    if self.frames.image == nil {
                        self.log.record(.session, "First screen frame", "\(image.width) × \(image.height) px")
                    }
                    self.frames.image = image
                    self.frameCount += 1
                    if self.observing { self.ingest(image, at: time) }
                }, onError: { [weak self] message in
                    guard let self, self.revision == session else { return }
                    self.log.record(.error, "Screen capture interrupted", message)
                    self.captureError = message
                    self.stop()
                })
                guard revision == session else { return }
                measuredFrom = now
                frameCount = 0
                appliedFPS = fps
                state = .live
                log.record(.session, "Screen capture active", "SeaDive windows excluded.")
                scheduleUpdate()
            } catch {
                guard revision == session else { return }
                log.record(.error, "Screen capture failed", error.localizedDescription)
                captureError = error.localizedDescription
                stop()
            }
        }
    }

    func pauseScreen() {
        manuallyPaused = true
        stop()
    }

    func stop() {
        guard state == .live || state == .starting else { return }
        revision += 1
        state = .stopping
        showHUD = false
        endObservation()
        updateTask?.cancel()
        updateTask = nil
        frames.image = nil
        appliedFPS = nil
        measuredFPS = nil
        Task {
            await capture.stop()
            state = .idle
            log.record(.session, "Screen capture stopped")
        }
    }

    func measure() {
        guard state == .live else { return }
        if observing && sampleCount != video.sampleCount { sampleCount = video.sampleCount }
        let time = now
        let elapsed = time - measuredFrom
        guard elapsed >= 0.5 else { return }
        measuredFPS = Double(frameCount) / elapsed
        frameCount = 0
        measuredFrom = time
    }

    // Serialize stream updates. Changes made during an update are applied next.
    private func scheduleUpdate() {
        guard state == .live, updateTask == nil else { return }
        updateTask = Task {
            while appliedFPS != Int(tuning.captureFPS) {
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    let fps = Int(tuning.captureFPS)
                    try await capture.update(fps: fps)
                    guard !Task.isCancelled else { return }
                    appliedFPS = fps
                    captureError = nil
                    log.record(.session, "Capture rate updated", "Up to \(fps) FPS")
                } catch {
                    guard !Task.isCancelled else { return }
                    log.record(.error, "Couldn’t change capture rate", error.localizedDescription)
                    captureError = error.localizedDescription
                    if let appliedFPS { tuning.captureFPS = Double(appliedFPS) }
                    break
                }
            }
            updateTask = nil
        }
    }

    private func ingest(_ image: CGImage, at time: Double) {
        guard time >= observationStart else { return }
        video.ingest(image, at: time, fps: Int(tuning.modelFPS), window: tuning.window)
    }

    func endObservation() {
        observationTask?.cancel()
        observationTask = nil
        request?.cancel()
        request = nil
        if observing { log.record(.session, "Stopped sending screen clips") }
        observing = false
        video.reset()
        sampleCount = 0
        status = "Local preview only"
    }

    func beginObservation() {
        guard allowsClips else { observationError = "Choose a compatible video server first."; return }
        guard state == .live else {
            log.record(.error, "Video observation unavailable", "Start screen capture first.")
            return
        }
        endObservation()
        observationError = nil
        answer = ""
        lastLatency = nil
        observing = true
        status = "Collecting video…"
        log.record(.session, "Collecting screen clips", "Model replies are displayed only. They cannot run commands.")
        let start = now
        observationStart = start
        if let image = frames.image { ingest(image, at: start) }
        observationTask = Task {
            var lastRequest: Double?
            var waitingForSample = false
            do {
                while !Task.isCancelled {
                    // JPEG compression may complete after the last display update.
                    if sampleCount != video.sampleCount { sampleCount = video.sampleCount }
                    let due = lastRequest.map { $0 + tuning.interval } ?? (start + tuning.window)
                    guard sampleCount > 0, now >= due else {
                        if sampleCount == 0, now > due + 1, !waitingForSample {
                            log.record(.session, "Waiting for a screen sample", "No clip is ready to send yet.")
                            waitingForSample = true
                        }
                        try await Task.sleep(for: .milliseconds(75))
                        continue
                    }
                    waitingForSample = false
                    // Await one response before requesting another. Skip missed intervals.
                    status = "Describing the screen…"
                    let sent = now
                    lastRequest = sent
                    let timing = String(format: "%g s window · %g FPS · %g s interval",
                                        tuning.window, tuning.modelFPS, tuning.interval)
                    let detail = includeDetail ? " · detail selection on" : ""
                    request = ModelActivity(log: log, title: "Preparing screen observation", baseURL: baseURL,
                                            model: model, key: apiKey,
                                            detail: "\(sampleCount) buffered samples · \(timing)\(detail)\n\(prompt)")
                    let text = try await video.observe(
                        baseURL: baseURL, model: model, apiKey: apiKey, prompt: prompt,
                        detailEnabled: includeDetail, fastPlanning: fastPlanning
                    )
                    try Task.checkCancellation()
                    answer = text
                    lastLatency = now - sent
                    status = "Descriptions on"
                    request?.finish("Screen description", text)
                    request = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                request?.finish("Screen observation failed", error.localizedDescription, success: false)
                request = nil
                endObservation()
                observationError = error.localizedDescription
            }
        }
    }
}
