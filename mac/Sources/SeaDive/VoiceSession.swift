import Accelerate
import AVFoundation
import Combine
import Foundation
import Speech

/// One microphone stream, with a separate recognition request for each utterance.
@MainActor
final class VoiceSession: ObservableObject {
    @Published private(set) var isStarting = false
    @Published private(set) var isListening = false
    @Published private(set) var isFinishing = false
    @Published private(set) var hasAudio = false
    var isActive: Bool { isStarting || isListening || isFinishing }
    var isReceivingAudio: Bool { hasAudio && (isListening || nextRequest != nil) }
    var hasPendingSpeech: Bool { hasPendingSpeech(at: .now) }
    func hasPendingSpeech(at now: ContinuousClock.Instant) -> Bool {
        isActive && (!transcript.isEmpty || onset.pending(at: now))
    }
    var authorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && SFSpeechRecognizer.authorizationStatus() == .authorized
    }
    private(set) var inputName: String?
    @Published private(set) var level = 0.0
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var response = ""
    @Published var modeName = ""
    let log: LiveLog
    private(set) var trace: Int?
    var onCommand: ((String) -> Void)?
    var onIncomplete: ((String) -> Void)?
    @Published var taskStatus = ""
    @Published var waitingPhrases = 0
    @Published var hudShowsTask = false
    var onCancelTask: (() -> Void)?
    var onStop: (() -> Void)?
    var onIdle: (() -> Void)?
    var onRetry: ((Duration) -> Void)?
    var continuousListening = false
    @Published var modelVoice = false
    private(set) var usedPartial = false

    private var generation = 0
    private var engine: AVAudioEngine?
    private var tap: VoiceTap?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var nextRequest: (request: SFSpeechAudioBufferRecognitionRequest, origin: Date)?
    private var origin = Date()
    private var firstWords: Date?
    private(set) var timecode: SpeechTimecode?
    private var deviceChanges: AnyCancellable?
    private var timeout: Task<Void, Never>?
    private var stableTextTimeout: Task<Void, Never>?
    private var lastActivity: ContinuousClock.Instant?
    private var lastBufferAt: ContinuousClock.Instant?
    private var firstBufferAt: ContinuousClock.Instant?
    private var onset = SpeechOnset()
    private var usedIdleGrace = false
    private var retries = 0
    private var responseTimeout: Task<Void, Never>?

    init(log: LiveLog? = nil) {
        self.log = log ?? LiveLog()
    }

    func showResponse(_ text: String) {
        responseTimeout?.cancel()
        response = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty else { return }
        let duration = Self.readingTime(response)
        responseTimeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.response = ""
        }
    }

    static func readingTime(_ text: String) -> Duration {
        .seconds(min(45, max(5, 2 + text.count / 14)))
    }

    private func beginUtterance(origin: Date = Date()) -> Int {
        generation &+= 1
        usedIdleGrace = false
        self.origin = origin
        firstWords = nil
        timecode = nil
        usedPartial = false
        trace = log.nextTrace()
        transcript = ""
        errorMessage = nil
        return generation
    }

    func start() {
        guard !isStarting, !isListening, !isFinishing else { return }
        let id = beginUtterance()
        log.record(.voice, "Starting microphone", "Checking on-device speech and microphone access.", trace: trace)

        // macOS terminates a process that requests protected input without usage strings.
        let keys = ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]
        guard keys.allSatisfy({ !(Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }) else {
            fail("Open the packaged SeaDive app to use the microphone, or type your command.")
            return
        }
        isStarting = true
        Task { [weak self] in
            let speech = await Self.authorizeSpeech()
            guard self?.generation == id else { return }
            guard speech else {
                self?.fail("Allow Speech Recognition in System Settings → Privacy & Security, or type your command.")
                return
            }
            let locale = Locale.current
            guard let recognizer = SFSpeechRecognizer(locale: locale),
                  recognizer.locale.language.languageCode == locale.language.languageCode,
                  recognizer.supportsOnDeviceRecognition else {
                let name = locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                self?.fail("On-device recognition is unavailable for \(name). Check Keyboard → Dictation language settings, or type your command.")
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, self.generation == id else { return }
            guard granted else {
                self.fail("Allow Microphone access in System Settings → Privacy & Security, or type your command.")
                return
            }
            self.listen(using: recognizer, id: id)
        }
    }

    /// Seal the old request. Audio arriving during finalization goes to the next request.
    func finish() {
        finish(reason: "Finish requested")
    }

    private func finish(reason: String) {
        guard isListening else { return }
        isFinishing = true
        if prepareNextRequest() {
            isListening = false
            stableTextTimeout?.cancel()
            log.record(.voice, reason, "Finalizing this phrase. The microphone is still receiving audio.", trace: trace)
        } else {
            closeMicrophone()
            log.record(.voice, reason, "Microphone closed. Waiting for the final transcript.", trace: trace)
        }
        expire(after: 6)
    }

    /// Cancel pending permissions, recording, or finalization without submitting anything.
    func stop(keepResponse: Bool = false) {
        if isStarting || isListening || isFinishing {
            log.record(.voice, "Listening paused", transcript.isEmpty ? "" : "Discarded unfinished speech.", trace: trace)
        }
        reset()
        retries = 0
        if !keepResponse { showResponse("") }
        transcript = ""
        errorMessage = nil
    }

    private nonisolated static func authorizeSpeech() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status != .notDetermined { return status == .authorized }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func listen(using recognizer: SFSpeechRecognizer, id: Int) {
        // Speech may otherwise ignore requiresOnDeviceRecognition on unsupported devices.
        guard recognizer.supportsOnDeviceRecognition else {
            fail("On-device speech is unavailable. Check the Dictation language settings or type your command.")
            return
        }
        guard recognizer.isAvailable else {
            retryInput("On-device speech is temporarily unavailable. Try again in a moment.")
            return
        }
        guard let device = AVCaptureDevice.default(for: .audio) else {
            retryInput("Connect a microphone or type your command.")
            return
        }
        inputName = device.localizedName
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            retryInput("Select an input in System Settings → Sound, or type your command.")
            return
        }

        let request = Self.makeRequest()
        let tap = VoiceTap(request: request, id: id) { [weak self] value, cycle in
            let captured = ContinuousClock.now
            DispatchQueue.main.async { [weak self] in
                self?.meter(value, id: cycle, at: captured)
            }
        }
        self.engine = engine
        self.tap = tap
        self.recognizer = recognizer
        tap.install(on: input)
        recognizer.queue = .main
        recognize(request, using: recognizer, id: id)
        do {
            engine.prepare()
            origin = Date()
            try engine.start()
            lastBufferAt = .now
            isListening = true
            isStarting = false
            deviceChanges = NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: engine)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak engine] _ in
                    guard let self, let engine, self.engine === engine, !engine.isRunning else { return }
                    self.retryInput("The microphone disconnected or changed. Check Sound settings and try again.")
                }
            expire(after: 30)
        } catch {
            retryInput("Couldn’t start the microphone. \(error.localizedDescription)")
        }
    }

    private static func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = ["SeaDive", "Hey SeaDive"]
        return request
    }

    private func recognize(_ request: SFSpeechAudioBufferRecognitionRequest, using recognizer: SFSpeechRecognizer,
                           id: Int) {
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcription = result?.bestTranscription
            let text = transcription?.formattedString
            let final = result?.isFinal ?? false
            let failure = error as NSError?
            let range: Range<TimeInterval>? = {
                guard let first = transcription?.segments.first, let last = transcription?.segments.last,
                      first.timestamp < last.timestamp + last.duration else { return nil }
                return first.timestamp..<(last.timestamp + last.duration)
            }()
            DispatchQueue.main.async { [weak self] in
                self?.receive(text, final: final, failure: failure, id: id, speechRange: range)
            }
        }
    }

    private var canRotate: Bool {
        guard continuousListening, tap != nil else { return false }
        #if DEBUG
        if simulatingStream { return true }
        #endif
        return engine?.isRunning == true && recognizer?.isAvailable == true
    }

    private func prepareNextRequest() -> Bool {
        guard canRotate, let tap else { return false }
        if nextRequest == nil {
            // Finish can split two spoken phrases without intervening silence.
            // A silent renewal must keep a steady background sound latched.
            if !transcript.isEmpty { onset = SpeechOnset() }
            let request = Self.makeRequest()
            let start = Date()
            tap.replace(with: request, id: generation &+ 1)
            nextRequest = (request, start)
        }
        return true
    }

    /// Keep the old trace and partial flag until the command is handed off. The
    /// recognition tasks never overlap, even when Speech ends a request itself.
    private func completeCycle(_ deliver: () -> Void) {
        guard prepareNextRequest(), let nextRequest else {
            reset()
            deliver()
            return
        }
        timeout?.cancel()
        stableTextTimeout?.cancel()
        lastActivity = nil
        isListening = false
        isFinishing = true
        recognition?.cancel()
        let ending = generation
        deliver()
        guard generation == ending else { return } // Muted or stopped from the callback.
        self.nextRequest = nil
        onset.activateBufferedRequest(at: .now)
        let id = beginUtterance(origin: nextRequest.origin)
        lastBufferAt = .now
        isFinishing = false
        isListening = true
        if let recognizer { recognize(nextRequest.request, using: recognizer, id: id) }
        expire(after: 30)
    }

    #if DEBUG
    private var simulatingStream = false

    /// Exercise request rotation without audio hardware or the speech service.
    func beginSimulatedStream() -> Int {
        let id = beginSimulatedUtterance()
        simulatingStream = true
        continuousListening = true
        tap = VoiceTap(request: Self.makeRequest(), id: id) { _, _ in }
        return id
    }

    /// Feed the normal callback path in offline tests without opening a microphone.
    func beginSimulatedUtterance(origin: Date = Date()) -> Int {
        let id = beginUtterance(origin: origin)
        lastBufferAt = .now
        isListening = true
        return id
    }
    #endif

    /// A silent buffer is healthy. A stopped audio tap can leave the engine
    /// reporting that it is running even after a device or sleep transition.
    func checkAudio(at now: ContinuousClock.Instant) {
        guard isListening || nextRequest != nil, let lastBufferAt, now - lastBufferAt >= .seconds(4) else { return }
        retryInput("No audio is arriving. Check System Settings → Sound → Input, then choose Listen now.")
    }

    private func retryInput(_ message: String) {
        guard continuousListening, let onRetry, retries < 3 else {
            retries = 0
            fail(message)
            return
        }
        let delay = 1 << retries
        retries += 1
        let partial = transcript
        reset()
        transcript = ""
        log.record(.voice, "Reconnecting microphone", "Retry \(retries) of 3 in \(delay)s. " + message, trace: trace)
        if !partial.isEmpty { onIncomplete?(partial) }
        onRetry(.seconds(delay))
    }

    // Wait for both stable text and quiet input before requesting finalization.
    func meter(_ value: Double, id: Int, at now: ContinuousClock.Instant = .now) {
        let buffering = isFinishing && nextRequest != nil && id == generation &+ 1
        guard buffering || (generation == id && isListening) else { return }
        lastBufferAt = max(lastBufferAt ?? now, now)
        if !hasAudio {
            firstBufferAt = now
            hasAudio = true
            if let recognizer {
                log.record(.voice, "Listening", "Receiving audio · On-device speech · \(recognizer.locale.identifier)", trace: trace)
            }
        } else if retries > 0, let firstBufferAt, now - firstBufferAt >= .seconds(4) {
            retries = 0
        }
        level = value
        onset.observe(value, buffering: buffering, at: now)
        // A staged request can contain a correction before its recognizer
        // starts. Its audio cannot extend the preceding phrase's silence timer.
        guard !buffering else { return }
        guard let lastActivity else { return }
        if value >= 0.40 { // -36 dBFS on VoiceMeter's scale
            self.lastActivity = now
        } else if now - lastActivity >= .milliseconds(1600) {
            finish(reason: "Pause detected")
        }
    }

    func receive(_ text: String?, final: Bool, failure: NSError? = nil, id: Int,
                 at now: ContinuousClock.Instant = .now, speechRange: Range<TimeInterval>? = nil) {
        guard generation == id, isListening || isFinishing else { return }
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let silence = failure?.domain == "kAFAssistantErrorDomain" && failure?.code == 1110
        if let failure, !silence {
            if engine?.isRunning == false || recognizer?.isAvailable == false {
                retryInput("The microphone or on-device speech session was interrupted.")
                return
            }
            fail("On-device recognition failed. \(failure.localizedDescription) Try again or type your command.")
            return
        }
        if !value.isEmpty {
            let arrival = Date()
            if firstWords == nil { firstWords = arrival }
            if speechRange != nil || timecode?.estimated != false {
                timecode = SpeechTimecode.make(sequence: timecode?.sequence ?? log.nextSpeech(), origin: origin,
                                                first: firstWords ?? arrival, now: arrival, range: speechRange)
            }
        }
        // A final transcription can arrive alongside a no-speech status.
        if final && !value.isEmpty {
            if !response.isEmpty { showResponse("") }
            transcript = value
            log.record(.voice, "Final transcript", value, trace: trace, speech: timecode)
            completeCycle { onCommand?(value) }
            return
        }
        if silence || final {
            if !value.isEmpty { transcript = value }
            idleOrFail("No speech detected. Try again or type your command.", recognitionEnded: true)
            return
        }
        guard !value.isEmpty else { return }
        if !response.isEmpty { showResponse("") }
        if value != transcript {
            if isListening { expire(after: 30) }
            transcript = value
            lastActivity = now
            log.record(.voice, "Partial transcript", value, trace: trace, speech: timecode)
            if isListening {
                // A fan or other steady noise can hold the meter above the silence threshold.
                stableTextTimeout?.cancel()
                stableTextTimeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.stableTextLimitReached(value, id: id)
                }
            }
        }
    }

    func stableTextLimitReached(_ text: String, id: Int) {
        guard generation == id, !text.isEmpty, text == transcript else { return }
        finish(reason: "Transcript unchanged for 5 seconds")
    }

    private func expire(after seconds: Int) {
        timeout?.cancel()
        let id = generation
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.timeLimitReached(id: id)
        }
    }

    func timeLimitReached(id: Int, at now: ContinuousClock.Instant = .now) {
        guard generation == id else { return }
        if isFinishing {
            idleOrFail("No final transcript arrived. Try again or type your command.", recognitionEnded: true)
        } else if isListening && transcript.isEmpty && canRotate {
            // Speech may be starting just as an idle request expires. Give it
            // one short grace period, then drain any last words before rotating.
            if !usedIdleGrace && onset.justStarted(at: now) {
                usedIdleGrace = true
                expire(after: 2)
            } else {
                finish(reason: "Refreshing speech recognition")
            }
        } else if isListening {
            idleOrFail("Microphone stopped after 30 seconds. Try a shorter command or type it.")
        }
    }

    private func idleOrFail(_ message: String, recognitionEnded: Bool = false) {
        guard let onIdle, transcript.isEmpty || continuousListening else { fail(message); return }
        let incomplete = transcript
        // Speech can end with 1110 or an empty final before our silence timer
        // fires. Screen the latest words once, even if they changed at the end.
        // A recording cut off mid-sentence or disconnected remains a draft.
        if recognitionEnded, modelVoice, continuousListening,
           incomplete.contains(where: { $0.isLetter || $0.isNumber }) {
            usedPartial = true
            log.record(.voice, "Checking partial speech", incomplete, trace: trace, speech: timecode)
            completeCycle { onCommand?(incomplete) }
            return
        }
        completeCycle {
            transcript = ""
            if incomplete.isEmpty {
                log.record(.voice, "No speech detected", "Listening cycle ended without a command.", trace: trace)
            } else {
                log.record(.voice, "Incomplete transcript", incomplete, trace: trace,
                           context: ["Speech ended without a final result. Nothing submitted."], speech: timecode)
                onIncomplete?(incomplete)
            }
            onIdle()
        }
    }

    private func closeMicrophone() {
        stableTextTimeout?.cancel()
        stableTextTimeout = nil
        lastActivity = nil
        firstBufferAt = nil
        lastBufferAt = nil
        inputName = nil
        hasAudio = false
        deviceChanges = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        tap?.end()
        tap = nil
        nextRequest = nil
        onset = SpeechOnset()
        #if DEBUG
        simulatingStream = false
        #endif
        isListening = false
        level = 0
    }

    private func reset() {
        generation &+= 1
        timeout?.cancel()
        timeout = nil
        closeMicrophone()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        isStarting = false
        isFinishing = false
    }

    private func fail(_ message: String) {
        reset()
        errorMessage = message
        log.record(.error, "Voice failed", message, trace: trace)
    }
}

/// A brief local hold for the interval between speech onset and the first
/// transcript. Audio levels can delay a desktop action but never issue one.
private struct SpeechOnset {
    private var loudSince: ContinuousClock.Instant?
    private var quietSince: ContinuousClock.Instant?
    private var previous: ContinuousClock.Instant?
    private var latched = false
    private var buffered = false
    private var holdUntil: ContinuousClock.Instant?

    func pending(at now: ContinuousClock.Instant) -> Bool {
        buffered || holdUntil.map { now < $0 } == true
    }

    func justStarted(at now: ContinuousClock.Instant) -> Bool {
        pending(at: now) || loudSince.map { now - $0 < .milliseconds(200) } == true
    }

    mutating func observe(_ value: Double, buffering: Bool, at now: ContinuousClock.Instant) {
        if let previous, now - previous > .milliseconds(200) { loudSince = nil }
        previous = now
        guard value >= 0.40 else {
            loudSince = nil
            if value < 0.34 {
                if quietSince == nil { quietSince = now }
                if let quietSince, now - quietSince >= .milliseconds(300) { latched = false }
            } else {
                quietSince = nil
            }
            return
        }
        quietSince = nil
        guard !latched else { return }
        guard let loudSince else { self.loudSince = now; return }
        guard now - loudSince >= .milliseconds(50) else { return }
        // Do not renew this hold on every buffer from a steady fan. Only a
        // quiet interval can rearm it. Short taps never reach this threshold.
        latched = true
        self.loudSince = nil
        if buffering {
            buffered = true
        } else if !pending(at: now) {
            holdUntil = now + .milliseconds(1200)
        }
    }

    mutating func activateBufferedRequest(at now: ContinuousClock.Instant) {
        // Start this deadline when recognition begins, even if the preceding
        // request took several seconds to finalize. Finalization has its own cap.
        holdUntil = buffered ? now + .milliseconds(1200) : nil
        buffered = false
    }
}

/// The tap runs off the main actor. Serialize the last append with endAudio(), and
/// publish only a scalar meter reading, never the microphone buffer itself.
final class VoiceTap {
    private var request: SFSpeechAudioBufferRecognitionRequest
    private var id: Int
    private let meter: @Sendable (Double, Int) -> Void
    private let lock = NSLock()
    private var open = true

    init(request: SFSpeechAudioBufferRecognitionRequest, id: Int, meter: @escaping @Sendable (Double, Int) -> Void) {
        self.request = request
        self.id = id
        self.meter = meter
    }

    func install(on input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.append(buffer)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        lock.lock()
        guard open else { lock.unlock(); return }
        request.append(buffer)
        let cycle = id
        lock.unlock()
        meter(VoiceMeter.level(buffer), cycle)
    }

    func replace(with next: SFSpeechAudioBufferRecognitionRequest, id: Int) {
        lock.lock()
        guard open else { lock.unlock(); return }
        let previous = request
        request = next
        self.id = id
        lock.unlock()
        previous.endAudio()
    }

    func end() {
        lock.lock()
        guard open else { lock.unlock(); return }
        open = false
        lock.unlock()
        request.endAudio()
    }
}

enum VoiceMeter {
    /// Use the loudest input channel, including on multichannel USB microphones.
    static func level(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        var peak: Float = 0
        for index in 0..<Int(buffer.format.channelCount) {
            var rms: Float = 0
            vDSP_rmsqv(channels[index], vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
            if rms.isFinite { peak = max(peak, rms) }
        }
        // Map -60 dBFS through full scale onto 0...1.
        return min(1, max(0, 1 + log10(max(Double(peak), 0.001)) / 3))
    }
}
