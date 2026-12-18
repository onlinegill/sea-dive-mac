#if os(macOS) && DEBUG
import AppKit
import ApplicationServices
import AVFoundation
import XCTest
@testable import SeaDive

@MainActor
final class InputControllerTests: XCTestCase {
    private final class TestSpeaker: ReplySpeaker {
        var isSpeaking = false
        var prepared: [URLRequest] = []
        var delay: Duration = .zero
        var failure: ObservationError?
        var plays = 0
        func prepare(_ request: URLRequest) async throws {
            prepared.append(request)
            if delay > .zero { try await Task.sleep(for: delay) }
            if let failure { throw failure }
        }
        func play() throws { plays += 1; isSpeaking = true }
        func stop() { isSpeaking = false }
    }

    private func waitForStatus(_ expected: InputController.VoiceStatus, in inputs: InputController,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while inputs.voiceStatus != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(inputs.voiceStatus, expected, file: file, line: line)
    }

    func testTypedDraftResumesWithoutLosingFocusAndSurvivesVoice() async throws {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        center.modelSession = session
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        let initial = cycle
        // An unchanged field / empty draft on focus must never pause input.
        inputs.updateTypedDraft("")
        XCTAssertEqual(inputs.voiceStatus, .listening)
        inputs.updateTypedDraft("My idea")
        XCTAssertEqual(inputs.voiceStatus, .typing)
        inputs.maintainListening()
        voice.receive("Open something", final: true, id: initial)
        XCTAssertFalse(center.busy)
        try await Task.sleep(for: .milliseconds(750))
        inputs.updateTypedDraft("My ideas for later")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(inputs.voiceStatus, .typing)
        try await waitForStatus(.listening, in: inputs)
        XCTAssertNotEqual(initial, cycle)
        voice.receive("Compare those two paragraphs", final: true, id: cycle)
        XCTAssertTrue(center.planning)
        XCTAssertEqual(center.heardRequest, "Compare those two paragraphs")
        XCTAssertEqual(center.draft, "My ideas for later")
        center.cancel()
        try await waitForStatus(.listening, in: inputs)
    }

    func testMicToggleAndListenNowOverrideTypingAndNeverDiscardActiveSpeech() async throws {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        var cycle = 0
        var starts = 0
        let inputs = InputController(voice: voice, commands: center, defaults: preferences()) {
            starts += 1
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.listenNow()
        inputs.updateTypedDraft("First")
        inputs.setMicrophone(false)
        inputs.setMicrophone(true)
        XCTAssertEqual(inputs.voiceStatus, .listening)
        inputs.updateTypedDraft("Second")
        inputs.listenNow()
        XCTAssertEqual(inputs.voiceStatus, .listening)
        XCTAssertEqual(center.draft, "Second")
        voice.receive("This is a sentence", final: false, id: cycle)
        XCTAssertEqual(inputs.voiceHint, "This is a sentence")
        XCTAssertTrue(inputs.canFinish)
        inputs.listenNow()
        XCTAssertEqual(starts, 3)
        inputs.finishUtterance()
        XCTAssertEqual(inputs.voiceStatus, .finishing)
        inputs.maintainListening(at: .now + .seconds(8))
        XCTAssertEqual(starts, 3)
        inputs.setMicrophone(false)
        voice.receive("This is a sentence", final: true, id: cycle)
        try await Task.sleep(for: .milliseconds(1500))
        inputs.maintainListening()
        XCTAssertEqual(starts, 3)
        XCTAssertEqual(inputs.voiceStatus, .off)
        XCTAssertFalse(center.busy)
    }

    func testAudioBuffersRequiredAndStalledInputRecoversWithoutReplaying() async throws {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        center.modelSession = session
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
        }
        inputs.setMicrophone(true)
        let first = cycle
        XCTAssertEqual(inputs.voiceStatus, .starting)
        let start = ContinuousClock.now
        voice.meter(0, id: first, at: start + .seconds(10))
        inputs.maintainListening(at: start + .seconds(11))
        XCTAssertEqual(inputs.voiceStatus, .listening)
        voice.receive("A partial", final: false, id: first)
        inputs.maintainListening(at: start + .seconds(15))
        XCTAssertEqual(inputs.voiceStatus, .retrying)
        XCTAssertEqual(center.draft, "A partial")
        XCTAssertTrue(inputs.microphone)
        inputs.maintainListening(at: start + .seconds(16))
        XCTAssertEqual(first, cycle)
        voice.receive("A partial request", final: true, id: first)
        XCTAssertFalse(center.busy)
        try await waitForStatus(.starting, in: inputs)
        XCTAssertNotEqual(first, cycle)
        voice.meter(0, id: cycle)
        XCTAssertEqual(inputs.voiceStatus, .listening)
        voice.stop()
        inputs.maintainListening()
        XCTAssertEqual(inputs.voiceStatus, .starting)
        inputs.maintainListening(at: .now + .seconds(5))
        XCTAssertEqual(inputs.voiceStatus, .retrying)
        inputs.setMicrophone(false)
        inputs.maintainListening(at: .now + .seconds(20))
        XCTAssertEqual(inputs.voiceStatus, .off)
    }

    func testSpokenReplyAutoResumesOrCanBeInterruptedAndIgnoredSpeechIsSilent() async throws {
        let speaker = TestSpeaker()
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        center.modelSession = session
        var starts = 0
        let inputs = InputController(voice: voice, commands: center, defaults: preferences(), speaker: speaker) {
            starts += 1
            let cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        inputs.speakReplies = true
        center.onOutcome?(.voice, "Here's your answer")
        try await waitForStatus(.speaking, in: inputs)
        XCTAssertTrue(speaker.isSpeaking)
        XCTAssertEqual(inputs.voiceStatus, .speaking)
        inputs.maintainListening()
        XCTAssertEqual(starts, 1)
        speaker.isSpeaking = false
        try await waitForStatus(.listening, in: inputs)
        XCTAssertEqual(starts, 2)
        center.onOutcome?(.voice, "A second answer")
        try await waitForStatus(.speaking, in: inputs)
        inputs.listenNow()
        XCTAssertFalse(speaker.isSpeaking)
        XCTAssertTrue(inputs.speakReplies)
        XCTAssertEqual(inputs.voiceStatus, .listening)
        center.onOutcome?(.voice, "")
        XCTAssertFalse(speaker.isSpeaking)
        XCTAssertTrue(voice.response.isEmpty)
        XCTAssertTrue(inputs.voiceHint.contains("Say your request"))
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(starts, 3)
        inputs.setMicrophone(false)
    }

    func testCompatibleReplyIsScopedAndNewSpeechCancelsPendingAudio() async throws {
        let speaker = TestSpeaker()
        speaker.delay = .seconds(1)
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        session.baseURL = "https://test.invalid/lite/v1/chat/completions"
        session.editKey("mock-credential")
        center.modelSession = session
        let defaults = preferences()
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: defaults, speaker: speaker) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        inputs.speakReplies = true
        inputs.speechVoice = "example-voice"
        inputs.speechModel = "example-model"
        center.onOutcome?(.typed, "No audio for this.")
        XCTAssertFalse(inputs.hasReply)
        center.onOutcome?(.voice, "Model · A quick test.")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(inputs.voiceStatus, .listening)
        XCTAssertTrue(inputs.hasReply)
        let request = try XCTUnwrap(speaker.prepared.first)
        XCTAssertEqual(request.url?.absoluteString, "https://test.invalid/lite/v1/audio/speech")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mock-credential")
        XCTAssertEqual(request.httpMethod, "POST")
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: data),
                       ["model":"example-model", "voice":"example-voice", "response_format":"wav", "input":"A quick test."])
        XCTAssertEqual(defaults.string(forKey: "speechVoice"), "example-voice")
        XCTAssertEqual(defaults.string(forKey: "speechModel"), "example-model")
        XCTAssertFalse(center.log.text(for: center.log.entries).contains("mock-credential"))
        voice.receive("One more thing", final: false, id: cycle)
        XCTAssertFalse(inputs.hasReply)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(speaker.plays, 0)
        XCTAssertTrue(inputs.microphone)
        XCTAssertEqual(voice.transcript, "One more thing")
    }

    func testFailedSpeechPreservesTextAndListeningAndNeverFallsBack() async throws {
        let speaker = TestSpeaker()
        speaker.failure = ObservationError("Speech offline.")
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        center.modelSession = session
        let inputs = InputController(voice: voice, commands: center, defaults: preferences(), speaker: speaker) {
            let cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        inputs.speakReplies = true
        center.onOutcome?(.voice, "This still works as text.")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(inputs.speechError, "Speech offline.")
        XCTAssertEqual(voice.response, "This still works as text.")
        XCTAssertEqual(inputs.voiceStatus, .listening)
        XCTAssertFalse(inputs.hasReply)
        XCTAssertEqual(speaker.plays, 0)
        XCTAssertEqual(speaker.prepared.count, 1)
        XCTAssertThrowsError(try VideoEndpoint.speechRequest(baseURL: "https://test.invalid/v1",
            apiKey: "private-value", model: "test", voice: "test", text: "Contains private-value"))
    }

    func testWhileWorkingQueuesFollowUpsAndStopCancelsEverything() async throws {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false, wallpaper: wallpaper {
            try await Task.sleep(for: .seconds(15))
        })
        let session = LiveSession()
        center.modelSession = session
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        center.submit("Open Wallpaper settings", source: .menu)
        defer { center.cancel() }
        XCTAssertTrue(center.busy)
        try await waitForStatus(.following, in: inputs)
        XCTAssertFalse(inputs.canListenNow)
        voice.receive("Another task", final: true, id: cycle)
        XCTAssertTrue(center.busy)
        XCTAssertNil(center.heardRequest)
        XCTAssertEqual(center.pendingInputCount, 1)
        try await waitForStatus(.following, in: inputs)
        voice.receive("Stop!", final: true, id: cycle)
        XCTAssertFalse(center.busy)
        XCTAssertEqual(center.pendingInputCount, 0)
        try await waitForStatus(.listening, in: inputs)
    }

    private func preferences() -> UserDefaults {
        let suite = "io.github.onlinegill.SeaDive.tests." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testVoiceAndTypedRoutingReflectTheActiveModeAndModelSetting() {
        let session = LiveSession()
        let commands = CommandCenter(observeWorkspace: false)
        commands.modelSession = session
        let voice = VoiceSession()
        let inputs = InputController(voice: voice, commands: commands, defaults: preferences()) {
            let id = voice.beginSimulatedUtterance()
            voice.meter(0, id: id)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        for mode in [CommandCenter.Mode.watch, .guide] {
            commands.mode = mode
            XCTAssertTrue(commands.useModel)
            XCTAssertFalse(commands.modelTasksEnabled)
            XCTAssertFalse(voice.modelVoice)
            XCTAssertTrue(commands.localTaskHint?.contains(mode.rawValue) == true)
            commands.submit("Find the forecast and write a short report")
            XCTAssertTrue(commands.result.contains("Choose Act"), commands.result)
            XCTAssertFalse(commands.busy)
        }
        commands.mode = .act
        XCTAssertNil(commands.localTaskHint)
        XCTAssertTrue(commands.modelTasksEnabled && voice.modelVoice)
        commands.useModel = false
        XCTAssertFalse(commands.modelTasksEnabled || voice.modelVoice)
        XCTAssertTrue(commands.localTaskHint?.contains("Use model") == true)
        commands.useModel = true
        XCTAssertTrue(commands.modelTasksEnabled && voice.modelVoice)
    }

    func testLaunchDefaultsAndModePersistIndependentlyOfSession() async {
        let settings = preferences()
        let voice = VoiceSession()
        let commands = CommandCenter(observeWorkspace: false)
        let inputs = InputController(voice: voice, commands: commands, defaults: settings, listen: {})
        XCTAssertTrue(inputs.screenAtLaunch)
        XCTAssertTrue(inputs.microphoneAtLaunch)
        XCTAssertEqual(commands.mode, .act)
        XCTAssertEqual(voice.modeName, "Act")
        inputs.screenAtLaunch = false
        commands.mode = .watch
        let session = LiveSession()
        inputs.start(session)
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.observing)
        XCTAssertTrue(inputs.microphone)
        inputs.setMicrophone(false)
        let next = CommandCenter(observeWorkspace: false)
        let restored = InputController(voice: VoiceSession(), commands: next, defaults: settings)
        XCTAssertEqual(next.mode, .watch)
        XCTAssertFalse(restored.screenAtLaunch)
        XCTAssertTrue(restored.microphoneAtLaunch)
        restored.microphoneAtLaunch = false
        let off = InputController(voice: VoiceSession(), commands: CommandCenter(observeWorkspace: false),
                                  defaults: settings, listen: { XCTFail("Microphone opted out") })
        off.start(session)
        XCTAssertFalse(off.microphone)
        XCTAssertEqual(session.state, .idle)
    }

    func testStartingVoiceRespectsManualScreenPauseAndNeverEnablesSharing() {
        let voice = VoiceSession()
        let inputs = InputController(voice: voice, commands: CommandCenter(observeWorkspace: false),
                                     defaults: preferences(), listen: {})
        let screen = LiveSession()
        inputs.screenAtLaunch = false
        inputs.microphoneAtLaunch = false
        inputs.start(screen)
        inputs.screenAtLaunch = true
        inputs.setMicrophone(true)
        XCTAssertEqual(screen.state, .starting)
        XCTAssertFalse(screen.observing)
        screen.pauseScreen()
        XCTAssertTrue(screen.manuallyPaused)
        voice.onStop?()
        XCTAssertTrue(voice.compactPanel(inputs))
        XCTAssertFalse(inputs.microphone)
        inputs.setMicrophone(true)
        XCTAssertNotEqual(screen.state, .starting)
        XCTAssertTrue(screen.manuallyPaused)
        inputs.setMicrophone(false)
    }

    func testLogInspectionRestrictsRelatedEventsAndRedactsDetails() throws {
        let log = LiveLog()
        log.currentKey = { "unit-key" }
        log.record(.model, "Plan", trace: 5, context: ["Planner · unit-key", "https://sample.invalid/a?x=private"])
        log.record(.action, "Other", trace: 6)
        log.record(.action, "Write", trace: 5)
        let first = try XCTUnwrap(log.entries.first)
        let timeline = log.related(to: first)
        XCTAssertEqual(timeline.map(\.title), ["Plan", "Write"])
        XCTAssertFalse(log.text(for: timeline).contains("private"))
        XCTAssertFalse(first.context.joined().contains("unit-key"))
        log.clear()
        XCTAssertTrue(log.related(to: first).isEmpty)
    }

    private func wallpaper(open: @escaping @MainActor () async throws -> Void) -> WallpaperCommand {
        WallpaperCommand(openSettings: open, pictures: { throw CommandProblem("Unexpected Pictures lookup") },
                         choose: { XCTFail("Unexpected picker"); return nil },
                         display: { throw CommandProblem("Unexpected display lookup") },
                         review: { _, _, _ in XCTFail("Unexpected review"); return false },
                         apply: { _, _ in XCTFail("Unexpected write"); return false })
    }

    func testPauseFinalActionReplyAndResumeShareOneTrace() async throws {
        let log = LiveLog()
        let voice = VoiceSession(log: log)
        var opens = 0
        let commands = CommandCenter(observeWorkspace: false, wallpaper: wallpaper { opens += 1 }, log: log)
        var cycle = 0
        let inputs = InputController(voice: voice, commands: commands, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
        }
        inputs.setMicrophone(true)
        let first = cycle
        let trace = try XCTUnwrap(voice.trace)
        let phrase = "Open up my wallpaper settings"
        let now = ContinuousClock.now
        voice.receive("Open up my wallpaper", final: false, id: cycle, at: now)
        voice.meter(0, id: cycle, at: now + .seconds(2))
        XCTAssertTrue(voice.isFinishing)
        XCTAssertEqual(opens, 0)
        voice.receive(phrase, final: true, id: first)
        voice.receive(phrase, final: true, id: first)
        await commands.waitForCommand()
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(voice.response.contains("Requested Wallpaper"), commands.result)
        let events = log.entries.filter { $0.trace == trace }
        XCTAssertEqual(events.map(\.kind), [.voice, .voice, .voice, .input, .decision, .action, .response])
        XCTAssertTrue(events.contains { $0.detail == phrase && $0.kind == .input })
        XCTAssertTrue(events.contains { $0.detail == WallpaperCommand.settingsURL.absoluteString })
        let deadline = ContinuousClock.now + .seconds(3)
        while cycle == first && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNotEqual(cycle, first)
        XCTAssertTrue(voice.isListening)
        inputs.updateTypedDraft("A draft")
        XCTAssertFalse(voice.isListening)
        voice.receive(phrase, final: true, id: cycle)
        inputs.endTyping()
        voice.onStop?()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(inputs.microphone)
        XCTAssertFalse(voice.isListening)
        XCTAssertEqual(opens, 1)
    }

    func testIdleCanResumeButErrorsDoNotRetry() async throws {
        let voice = VoiceSession()
        let commands = CommandCenter(observeWorkspace: false)
        var cycle = 0
        let inputs = InputController(voice: voice, commands: commands, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
        }
        inputs.setMicrophone(true)
        let first = cycle
        voice.timeLimitReached(id: cycle)
        let deadline = ContinuousClock.now + .seconds(3)
        while cycle == first && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNotEqual(first, cycle)
        voice.receive("Open up my", final: false, id: cycle)
        voice.timeLimitReached(id: cycle)
        XCTAssertTrue(inputs.microphone)
        XCTAssertTrue(voice.transcript.isEmpty)
        XCTAssertNil(voice.errorMessage)
        XCTAssertFalse(commands.busy)
        let next = voice.beginSimulatedUtterance()
        voice.receive("unfinished", final: false, id: next)
        voice.receive(nil, final: false, failure: NSError(domain: "kAFAssistantErrorDomain", code: 1110), id: next)
        XCTAssertTrue(inputs.microphone)
        XCTAssertTrue(voice.transcript.isEmpty)
        let last = voice.beginSimulatedUtterance()
        voice.receive(nil, final: false, failure: NSError(domain: "audio", code: 75), id: last)
        XCTAssertFalse(inputs.microphone)
        XCTAssertNotNil(voice.errorMessage)
        XCTAssertFalse(commands.busy)
    }

    func testNoMatchWithheldActionFailureAndCancelAreDistinct() async {
        let log = LiveLog()
        let center = CommandCenter(observeWorkspace: false,
                                   wallpaper: wallpaper { throw CommandProblem("Settings unavailable") }, log: log)
        center.submit("Do the thing")
        XCTAssertEqual(log.entries.last?.kind, .error)
        center.submit("Open up my wallpaper settings")
        await center.waitForCommand()
        XCTAssertTrue(log.entries.contains { $0.title == "Action withheld" })
        XCTAssertFalse(log.entries.contains { $0.kind == .action })
        center.mode = .act
        center.submit("Open up my wallpaper settings")
        await center.waitForCommand()
        XCTAssertEqual(log.entries.last?.kind, .error)
        XCTAssertEqual(log.entries.last?.detail, "Settings unavailable")
        center.submit("Open Wallpaper settings")
        center.cancel()
        XCTAssertEqual(log.entries.last?.title, "Command cancelled")
        XCTAssertFalse(center.busy)
    }

    func testLogLimitsAndRedactionBeforePublicationAndCopy() async {
        let log = LiveLog()
        for index in 1...502 { log.record(.session, String(index)) }
        XCTAssertEqual(log.entries.count, 500)
        XCTAssertEqual(log.entries.first?.title, "3")
        log.clear()
        log.currentKey = { "hidden-credential" }
        log.record(.input, "hidden-credential", "Open https://u:private@test.example/foo?code=secret")
        log.record(.model, "Reply", "Bearer secret-token", redacting: "other-key")
        log.record(.voice, "Partial transcript", "Type “private field")
        log.record(.input, "Input", #"Type "private field" into "Notes""#)
        let copied = log.text(for: log.entries)
        XCTAssertTrue(copied.contains("test.example"))
        XCTAssertTrue(copied.contains("Notes"))
        for secret in ["private", "hidden-credential", "secret"] {
            XCTAssertFalse(copied.contains(secret))
            XCTAssertFalse(log.entries.contains { $0.detail.contains(secret) || $0.title.contains(secret) })
        }
        log.clear()
        XCTAssertTrue(log.entries.isEmpty)
    }

    /// Only run on an explicitly selected, trusted Mac. Open a pane, never choose an image.
    func testOpenRealWallpaperSettings() async throws {
        guard ProcessInfo.processInfo.environment["SEA_DIVE_TEST_WALLPAPER"] == "1" else {
            throw XCTSkip("Opt in to opening System Settings on an interactive Mac.")
        }
        _ = NSApplication.shared
        let log = LiveLog()
        let voice = VoiceSession(log: log)
        let commands = CommandCenter(observeWorkspace: false, log: log)
        var cycle = 0
        let inputs = InputController(voice: voice, commands: commands, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        voice.receive("Open up my wallpaper settings", final: true, id: cycle)
        await commands.waitForCommand()
        XCTAssertTrue(commands.result.contains("Requested Wallpaper"), commands.result)
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.systempreferences" {
                print("System Settings is frontmost after the Wallpaper request.")
                if AXIsProcessTrusted() {
                    let ax = AXUIElementCreateApplication(app.processIdentifier)
                    var window: CFTypeRef?
                    var title: CFTypeRef?
                    if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &window) == .success,
                       let window, AXUIElementCopyAttributeValue(window as! AXUIElement,
                           kAXTitleAttribute as CFString, &title) == .success,
                       (title as? String)?.localizedCaseInsensitiveContains("Wallpaper") == true {
                        print("Verified Wallpaper in the focused window title.")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                print("Accessibility unavailable. Pane title not inspected.")
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences", true,
                       "Wallpaper request was sent but System Settings could not be verified in front.")
        print("Pane title not verified.")
    }
}
#endif

#if os(macOS) && DEBUG
extension InputControllerTests {
    func testFreeFormVoiceTransfersTheWholeRequestOnce() async {
        let log = LiveLog()
        let voice = VoiceSession(log: log)
        let session = LiveSession()
        let center = CommandCenter(observeWorkspace: false, log: log)
        center.modelSession = session
        let input = InputController(voice: voice, commands: center, defaults: preferences(), listen: {})
        input.setMicrophone(true)
        defer { input.setMicrophone(false) }
        for request in ["Open calc", "Find a map of Paris and then check how far it is to Lyon",
                        "What changed in this window?", "A blank document with a short birthday poem, please"] {
            let id = voice.beginSimulatedUtterance()
            let trace = voice.trace
            voice.receive(request, final: false, id: id)
            voice.stableTextLimitReached(request, id: id)
            XCTAssertFalse(center.busy)
            voice.receive(request, final: true, id: id)
            voice.receive(request, final: true, id: id)
            XCTAssertTrue(center.planning)
            XCTAssertEqual(center.heardRequest, request)
            XCTAssertEqual(log.entries.filter { $0.trace == trace && $0.kind == .input }.map(\.detail), [request])
            center.cancel()
        }
    }

    func testCutOffMidSentenceKeepsDraftAndRearmsWithoutExecution() async throws {
        let voice = VoiceSession()
        let session = LiveSession()
        let center = CommandCenter(observeWorkspace: false)
        center.modelSession = session
        var cycle = 0
        let input = InputController(voice: voice, commands: center, defaults: preferences()) {
            cycle = voice.beginSimulatedUtterance()
        }
        input.setMicrophone(true)
        defer { input.setMicrophone(false) }
        let first = cycle
        let partial = "Can you open the calculator and do 10+"
        let start = ContinuousClock.now
        voice.receive(partial, final: false, id: cycle, at: start)
        voice.timeLimitReached(id: cycle)
        voice.receive(partial, final: true, id: first)
        XCTAssertEqual(center.incompleteDraft, partial)
        XCTAssertEqual(center.draft, partial)
        XCTAssertFalse(center.busy)
        let deadline = ContinuousClock.now + .seconds(3)
        while cycle == first && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(voice.isListening)
        XCTAssertNotEqual(first, cycle)
        let corrected = "Open Calculator and do ten times ten"
        voice.receive(corrected, final: true, id: cycle)
        XCTAssertTrue(center.planning)
        XCTAssertEqual(center.heardRequest, corrected)
        XCTAssertTrue(center.draft.isEmpty)
        center.cancel()
    }

    func testIncompleteSpeechCannotReplaceTypedWork() async {
        let voice = VoiceSession()
        let session = LiveSession()
        let center = CommandCenter(observeWorkspace: false)
        center.modelSession = session
        let input = InputController(voice: voice, commands: center, defaults: preferences(), listen: {})
        input.setMicrophone(true)
        defer { input.setMicrophone(false) }
        center.draft = "Existing typed work"
        let id = voice.beginSimulatedUtterance()
        voice.receive("Change the", final: false, id: id)
        voice.receive("", final: true, id: id)
        XCTAssertTrue(center.planning)
        XCTAssertEqual(center.draft, "Existing typed work")
        XCTAssertNil(center.incompleteDraft)
        center.cancel()
    }

    func testListeningPanelGrowsWithoutLosingTextAndCapsItsHeight() {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let inputs = InputController(voice: voice, commands: center, defaults: preferences(), listen: {})
        let screen = NSRect(x: 0, y: 0, width: 1496, height: 930)
        func size() -> CGSize { VoicePanel.size(for: voice, inputs: inputs, in: screen) }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        let cycle = voice.beginSimulatedUtterance()
        voice.meter(0, id: cycle)
        XCTAssertEqual(size().height, 56)
        voice.receive("Read the forecast", final: false, id: cycle)
        let short = size()
        let long = String(repeating: "Read the forecast and write all three details into the blank note. ", count: 4)
        voice.receive(long, final: false, id: cycle)
        XCTAssertGreaterThan(size().height, short.height)
        let full = String(repeating: long, count: 6) + "Keep the final sentence."
        voice.receive(full, final: false, id: cycle)
        XCTAssertEqual(size().height, 300)
        XCTAssertEqual(voice.panelCaption(inputs), "Heard “" + full + "”")
        XCTAssertGreaterThan(VoiceSession.readingTime(long), VoiceSession.readingTime("Yes"))
        XCTAssertLessThanOrEqual(VoiceSession.readingTime(full), .seconds(45))
    }
}
#endif

#if os(macOS) && DEBUG
extension InputControllerTests {
    func testPausedSpeechSurvivesEmptyAppleResultOnce() {
        let log = LiveLog()
        let voice = VoiceSession(log: log)
        let session = LiveSession()
        let center = CommandCenter(observeWorkspace: false, log: log)
        center.modelSession = session
        let input = InputController(voice: voice, commands: center, defaults: preferences(), listen: {})
        input.setMicrophone(true)
        defer { input.setMicrophone(false) }
        let error = NSError(domain: "kAFAssistantErrorDomain", code: 1110)
        for request in ["Open the calculator and do 10+10", "Compare the first two results then show the cheaper option"] {
            let id = voice.beginSimulatedUtterance()
            let trace = voice.trace
            let now = ContinuousClock.now
            voice.receive(request, final: false, id: id, at: now)
            voice.meter(0, id: id, at: now + .seconds(2))
            XCTAssertFalse(center.busy)
            voice.receive(nil, final: false, failure: error, id: id)
            voice.receive(request, final: true, id: id)
            XCTAssertTrue(center.planning)
            XCTAssertEqual(log.entries.filter { $0.trace == trace && $0.kind == .input }.map(\.detail), [request])
            center.cancel()
        }
    }
}
#endif
