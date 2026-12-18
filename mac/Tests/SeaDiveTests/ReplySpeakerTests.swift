#if os(macOS)
import XCTest
@testable import SeaDive

private final class SpeechStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let code = Int(url.host?.components(separatedBy: ".").first ?? "") ?? 200
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Private untrusted content in a gateway error".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ReplySpeakerTests: XCTestCase {
    /// Exercise the real reply transport and audio decoder. The last inch
    /// is silent in the test suite so CI cannot play through a user's speakers.
    private final class SilentOutput: ReplySpeaker {
        let audio = OpenAICompatibleSpeaker()
        private(set) var texts = [String]()
        private(set) var playCount = 0
        var isSpeaking: Bool { false }
        func prepare(_ request: URLRequest) async throws {
            let payload = try JSONDecoder().decode([String:String].self, from: request.httpBody ?? Data())
            texts.append(payload["input"] ?? "")
            try await audio.prepare(request)
        }
        func play() throws { playCount += 1 }
        func stop() { audio.stop() }
    }

    func testGatewayErrorsAreRedactedAndInvalidWavIsRejected() async throws {
        let options = URLSessionConfiguration.ephemeral
        options.protocolClasses = [SpeechStub.self]
        let network = URLSession(configuration: options)
        defer { network.invalidateAndCancel() }
        let player = OpenAICompatibleSpeaker(network: network)
        for (status, clue) in [(200,"WAV"), (401,"denied"), (404,"route"), (500,"500")] {
            let req = try VideoEndpoint.speechRequest(baseURL: "https://\(status).invalid",
                apiKey: "", model: "test", voice: "preset", text: "Hello")
            do {
                try await player.prepare(req)
                XCTFail("Expected the response to be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(clue), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("Private"))
                XCTAssertFalse(player.isSpeaking)
            }
        }
    }

    func testLiveCompatibleVoiceDecodesWithoutPlayback() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_SPEECH_TEST"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"] else {
            throw XCTSkip("Opt in to a sample sentence and in-memory WAV decoding.")
        }
        let request = try VideoEndpoint.speechRequest(baseURL: url,
            apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "", model: env["SEA_DIVE_SPEECH_TEST_MODEL"] ?? OpenAICompatibleSpeaker.defaultModel,
            voice: env["SEA_DIVE_SPEECH_TEST_VOICE"] ?? OpenAICompatibleSpeaker.defaultVoice, text: "Your practice game is ready.")
        let speaker = OpenAICompatibleSpeaker()
        try await speaker.prepare(request)
        XCTAssertFalse(speaker.isSpeaking)
        speaker.stop()
    }

    #if DEBUG
    func testSimulatedSpeechThroughLivePlannerAndVoiceReturnsToListening() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_SPEECH_TEST"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"],
              let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to a live voice round trip using a synthetic question.")
        }
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = LiveSession()
        session.baseURL = url
        session.editKey(env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "")
        session.model = model
        if env["SEA_DIVE_QWEN_FAST"] == "1" { session.fastPlanning = true }
        let unavailable = CommandProblem("No desktop in the speech test.")
        var desktop = DesktopControls(target: { _ in throw unavailable }, trusted: { _ in false },
            find: { _,_,_ in throw unavailable }, restore: { _ in throw unavailable },
            press: { _ in throw unavailable }, fill: { _,_ in throw unavailable })
        desktop.launch = { _ in throw unavailable }
        desktop.browse = { _ in throw unavailable }
        let center = CommandCenter(observeWorkspace: false, controls: desktop)
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        let output = SilentOutput()
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: prefs, speaker: output) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.speechModel = env["SEA_DIVE_SPEECH_TEST_MODEL"] ?? inputs.speechModel
        inputs.speechVoice = env["SEA_DIVE_SPEECH_TEST_VOICE"] ?? inputs.speechVoice
        inputs.speakReplies = true
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        voice.receive("How many minutes are in an hour?", final: true, id: cycle)
        await center.waitForCommand()
        let deadline = ContinuousClock.now + .seconds(50)
        while (inputs.hasReply || inputs.voiceStatus != .listening), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(center.result.hasPrefix("Model · "), center.log.entries.map { $0.title + " " + $0.detail }.joined(separator: " | "))
        XCTAssertEqual(output.texts, [String(center.result.dropFirst("Model · ".count))])
        XCTAssertEqual(output.playCount, 1, inputs.speechError ?? center.result)
        XCTAssertEqual(inputs.voiceStatus, .listening)
        XCTAssertFalse(center.log.entries.contains { $0.kind == .action })
    }
    #endif
}
#endif
