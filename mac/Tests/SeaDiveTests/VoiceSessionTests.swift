import AVFoundation
import Speech
import XCTest
@testable import SeaDive

final class VoiceSessionTests: XCTestCase {
    @MainActor
    func testTranscriptRevisionsAreTimecodedAndTraceableWithoutDuplicates() throws {
        let log = LiveLog()
        log.currentKey = { "fake-test-key" }
        let voice = VoiceSession(log: log)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let id = voice.beginSimulatedUtterance(origin: start)
        voice.receive("Read", final: false, id: id)
        voice.receive("Read that", final: false, id: id, speechRange: 0.65..<2.25)
        XCTAssertEqual(log.transcript.map(\.detail), ["Read that"])
        let trace = voice.trace
        voice.receive("Read that back", final: true, id: id, speechRange: 0.75..<3.5)
        voice.receive("old phrase", final: true, id: id, speechRange: 0..<2)
        let second = voice.beginSimulatedUtterance()
        voice.receive("Then write fake-test-key", final: true, id: second)
        XCTAssertEqual(log.transcript.map(\.detail), ["Read that back", "Then write [redacted]"])
        let first = try XCTUnwrap(log.transcript.first)
        let stamp = try XCTUnwrap(first.speech)
        XCTAssertEqual(first.trace, trace)
        XCTAssertEqual(stamp.start.timeIntervalSince(start), 0.75, accuracy: 0.0001)
        XCTAssertEqual(stamp.end.timeIntervalSince(start), 3.5, accuracy: 0.0001)
        XCTAssertFalse(stamp.estimated)
        XCTAssertEqual(log.transcript.compactMap { $0.speech?.sequence }, [1, 2])
        XCTAssertEqual(log.transcript.last?.speech?.estimated, true)
        XCTAssertTrue(log.text(for: log.transcript).contains(stamp.label))
        XCTAssertFalse(log.text(for: log.entries).contains("fake-test-key"))
        log.clear()
        XCTAssertTrue(log.transcript.isEmpty)
    }

    func testNextAudioIsBufferedBeforePreviousResultArrivesAndMuteClosesTap() throws {
        final class Request: SFSpeechAudioBufferRecognitionRequest {
            var frames: AVAudioFrameCount = 0
            var ends = 0
            override func append(_ audioPCMBuffer: AVAudioPCMBuffer) { frames += audioPCMBuffer.frameLength }
            override func endAudio() { ends += 1 }
        }
        let first = Request(), second = Request()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256
        buffer.floatChannelData?[0].initialize(repeating: 0.25, count: 256)
        let tap = VoiceTap(request: first, id: 1) { _, _ in }
        tap.append(buffer)
        tap.replace(with: second, id: 2)
        tap.append(buffer)
        tap.append(buffer)
        tap.end()
        tap.append(buffer)
        tap.end()
        XCTAssertEqual(first.frames, 256)
        XCTAssertEqual(first.ends, 1)
        XCTAssertEqual(second.frames, 512)
        XCTAssertEqual(second.ends, 1)
    }

    func testLevelUsesActualFramesAcrossBothChannels() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000, channels: 2, interleaved: interleaved))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32))
            XCTAssertEqual(VoiceMeter.level(buffer), 0)
            buffer.frameLength = 16
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for (sample, expected) in [(0.0, 0.0), (0.001, 0.0), (0.1, 2.0 / 3), (1.5, 1.0)] {
                for i in 0..<Int(buffer.frameLength) {
                    channels[0][i * buffer.stride] = 0
                    channels[1][i * buffer.stride] = Float(sample)
                }
                XCTAssertEqual(VoiceMeter.level(buffer), expected, accuracy: 0.0001)
            }
        }
    }

    @MainActor
    func testDisconnectedMicStopsAfterThreeRetriesAndIgnoresLateBuffers() {
        let voice = VoiceSession()
        voice.continuousListening = true
        var delays: [Duration] = []
        voice.onRetry = { delays.append($0) }
        voice.onCommand = { _ in XCTFail("An interrupted session cannot issue commands") }
        for attempt in 0...3 {
            let id = voice.beginSimulatedUtterance()
            voice.checkAudio(at: .now + .seconds(5))
            voice.meter(0.8, id: id)
            voice.receive("Old speech", final: true, id: id)
            XCTAssertFalse(voice.hasAudio)
            XCTAssertFalse(voice.isActive)
            if attempt < 3 { XCTAssertNil(voice.errorMessage) }
        }
        XCTAssertEqual(delays, [.seconds(1), .seconds(2), .seconds(4)])
        XCTAssertNotNil(voice.errorMessage)
        let id = voice.beginSimulatedUtterance()
        let now = ContinuousClock.now
        voice.meter(0, id: id, at: now)
        voice.meter(0, id: id, at: now + .seconds(5))
        XCTAssertTrue(voice.hasAudio)
        XCTAssertNil(voice.errorMessage)
        voice.checkAudio(at: now + .seconds(10))
        XCTAssertEqual(delays.last, .seconds(1))
    }

    @MainActor
    func testIdleFinishAndCancelCannotSubmit() async {
        let voice = VoiceSession()
        voice.onCommand = { _ in XCTFail("An idle session cannot send a command") }
        voice.finish()
        voice.stop()
        voice.stop()
        XCTAssertFalse(voice.isStarting)
        XCTAssertFalse(voice.isListening)
        XCTAssertFalse(voice.isFinishing)
        XCTAssertEqual(voice.transcript, "")
        XCTAssertEqual(voice.level, 0)
    }

    @MainActor
    func testPauseFinishesStableSpeechAndOnlyFinalIsSubmittedOnce() async {
        let log = LiveLog()
        let voice = VoiceSession(log: log)
        var submitted = [String]()
        voice.onCommand = { submitted.append($0) }
        let id = voice.beginSimulatedUtterance()
        let start = ContinuousClock.now
        voice.showResponse("Previous reply")
        voice.meter(0, id: id, at: start)
        XCTAssertEqual(voice.response, "Previous reply")
        voice.receive("Open up", final: false, id: id, at: start)
        XCTAssertTrue(voice.response.isEmpty)
        voice.receive("Open up my wallpaper", final: false, id: id, at: start + .seconds(1))
        voice.meter(0, id: id, at: start + .seconds(2))
        XCTAssertTrue(voice.isListening)
        voice.meter(0.8, id: id, at: start + .milliseconds(2200))
        voice.meter(0, id: id, at: start + .seconds(3))
        XCTAssertTrue(voice.isListening)
        voice.receive(" Open up my wallpaper ", final: false, id: id, at: start + .milliseconds(3500))
        voice.meter(0, id: id, at: start + .seconds(4))
        XCTAssertTrue(voice.isFinishing)
        XCTAssertFalse(voice.isListening)
        XCTAssertTrue(submitted.isEmpty)
        let command = "Open up my wallpaper settings"
        voice.receive(command, final: true, id: id)
        voice.receive(command, final: true, id: id)
        voice.timeLimitReached(id: id)
        XCTAssertEqual(submitted, [command])
        XCTAssertFalse(voice.isFinishing)
        XCTAssertNil(voice.errorMessage)
        XCTAssertEqual(log.entries.map(\.title),
                       ["Partial transcript", "Partial transcript", "Pause detected", "Final transcript"])
        XCTAssertEqual(log.entries.last?.detail, command)
        XCTAssertNotNil(voice.trace)
        XCTAssertTrue(log.entries.allSatisfy { $0.trace == voice.trace })
    }

    @MainActor
    func testSteadyNoiseFallbackOnlyRequestsFinalForCurrentPartial() async {
        let voice = VoiceSession()
        var submitted = [String]()
        voice.onCommand = { submitted.append($0) }
        let id = voice.beginSimulatedUtterance()
        voice.receive("Open", final: false, id: id)
        voice.receive("Open Calculator", final: false, id: id)
        voice.meter(0.9, id: id)
        voice.stableTextLimitReached("Open", id: id)
        XCTAssertTrue(voice.isListening)
        voice.stableTextLimitReached("Open Calculator", id: id)
        XCTAssertTrue(voice.isFinishing)
        XCTAssertTrue(submitted.isEmpty)
        voice.receive("Open Calendar", final: true, id: id)
        XCTAssertEqual(submitted, ["Open Calendar"])
    }

    @MainActor
    func testStoppedOrExpiredUtterancesCannotSubmitLateResults() async {
        let voice = VoiceSession()
        voice.onCommand = { _ in XCTFail("Late speech should not execute") }
        voice.onIdle = { XCTFail("A partial transcript is not silence") }
        let first = voice.beginSimulatedUtterance()
        voice.receive("Open", final: false, id: first)
        voice.finish()
        voice.stop()
        XCTAssertTrue(voice.transcript.isEmpty)
        let next = voice.beginSimulatedUtterance()
        voice.receive("Open Calendar", final: true, id: first)
        voice.timeLimitReached(id: first)
        XCTAssertTrue(voice.isListening)
        voice.receive("Open Calculator", final: false, id: next)
        voice.finish()
        voice.timeLimitReached(id: next)
        voice.receive("Open Calculator", final: true, id: next)
        XCTAssertEqual(voice.transcript, "Open Calculator") // Available for manual editing only.
        XCTAssertNotNil(voice.errorMessage)
        XCTAssertFalse(voice.isFinishing)
        XCTAssertEqual(voice.log.entries.last?.kind, .error)
    }

    @MainActor
    func testSilenceCanRearmButRealErrorsAndPartialsDoNotLoop() async {
        let voice = VoiceSession()
        var idles = 0
        voice.onIdle = { idles += 1 }
        voice.onCommand = { _ in XCTFail("Empty or failed recognition cannot submit") }
        let silence = NSError(domain: "kAFAssistantErrorDomain", code: 1110)
        let timeout = voice.beginSimulatedUtterance()
        voice.timeLimitReached(id: timeout)
        voice.timeLimitReached(id: timeout)
        let empty = voice.beginSimulatedUtterance()
        voice.receive(" ", final: true, id: empty)
        let silent = voice.beginSimulatedUtterance()
        voice.receive(nil, final: false, failure: silence, id: silent)
        XCTAssertEqual(idles, 3)
        XCTAssertFalse(voice.isListening)
        XCTAssertTrue(voice.transcript.isEmpty)
        XCTAssertNil(voice.errorMessage)
        let partial = voice.beginSimulatedUtterance()
        voice.receive("Open", final: false, id: partial)
        voice.receive(nil, final: false, failure: silence, id: partial)
        XCTAssertNotNil(voice.errorMessage)
        let failed = voice.beginSimulatedUtterance()
        voice.receive(nil, final: false, failure: NSError(domain: "Fixture", code: 1110), id: failed)
        XCTAssertNotNil(voice.errorMessage)
        XCTAssertEqual(idles, 3)
        XCTAssertEqual(voice.log.entries.filter { $0.kind == .error }.count, 2)
    }
}
