#if os(macOS) && DEBUG
import XCTest
@testable import SeaDive

@MainActor
final class SpeechOnsetTests: XCTestCase {
    func testImpulseAndSteadyNoiseCannotKeepAnActionOnHold() {
        let voice = VoiceSession()
        let id = voice.beginSimulatedUtterance()
        let start = ContinuousClock.now
        voice.meter(0.95, id: id, at: start)
        voice.meter(0.05, id: id, at: start + .milliseconds(25))
        XCTAssertFalse(voice.hasPendingSpeech(at: start + .milliseconds(50)))
        for index in 1...80 {
            let now = start + .milliseconds(index * 50)
            voice.meter(0.56, id: id, at: now)
            if index == 3 { XCTAssertTrue(voice.hasPendingSpeech(at: now)) }
            if index >= 30 { XCTAssertFalse(voice.hasPendingSpeech(at: now)) }
        }
        for index in 1...8 {
            voice.meter(0.15, id: id, at: start + .seconds(4) + .milliseconds(index * 50))
        }
        voice.meter(0.56, id: id, at: start + .milliseconds(4450))
        voice.meter(0.56, id: id, at: start + .milliseconds(4500))
        XCTAssertTrue(voice.hasPendingSpeech(at: start + .milliseconds(4550)))
        XCTAssertFalse(voice.hasPendingSpeech(at: start + .seconds(6)))
        voice.receive("Actually", final: false, id: id)
        XCTAssertTrue(voice.hasPendingSpeech(at: start + .seconds(10)))
        voice.stop()
        XCTAssertFalse(voice.hasPendingSpeech)
    }

    func testBufferedCorrectionHoldsThroughFinalOrTimeoutThenDeliversOnce() throws {
        for finalArrived in [true, false] {
            let voice = VoiceSession()
            voice.modelVoice = true
            voice.onIdle = {}
            var inputs: [String] = []
            voice.onCommand = { inputs.append($0) }
            let first = voice.beginSimulatedStream()
            let second = first + 1
            // The user clicks Finish without going quiet between phrases.
            let start = ContinuousClock.now - .milliseconds(120)
            voice.meter(0.58, id: first, at: start)
            voice.meter(0.66, id: first, at: start + .milliseconds(65))
            voice.receive("Read the document", final: false, id: first)
            let firstTrace = try XCTUnwrap(voice.trace)
            voice.finish()
            XCTAssertTrue(voice.isReceivingAudio)
            XCTAssertFalse(voice.isListening)
            let now = ContinuousClock.now
            voice.meter(0.51, id: second, at: now)
            voice.meter(0.65, id: second, at: now + .milliseconds(75))
            voice.meter(0.04, id: first, at: now + .milliseconds(95))
            XCTAssertEqual(voice.level, 0.65)
            if finalArrived {
                voice.receive("Read the document", final: true, id: first)
            } else {
                voice.timeLimitReached(id: first)
            }
            XCTAssertEqual(inputs, ["Read the document"])
            XCTAssertNotEqual(firstTrace, voice.trace)
            XCTAssertTrue(voice.isListening)
            XCTAssertTrue(voice.transcript.isEmpty)
            XCTAssertTrue(voice.hasPendingSpeech)
            XCTAssertFalse(voice.hasPendingSpeech(at: .now + .seconds(2)))
            voice.receive("Stale final", final: true, id: first)
            voice.receive("No, the second one", final: false, id: second)
            XCTAssertTrue(voice.hasPendingSpeech(at: .now + .seconds(2)))
            voice.receive("No, the second one", final: true, id: second)
            XCTAssertEqual(inputs, ["Read the document", "No, the second one"])
            XCTAssertFalse(voice.hasPendingSpeech)
            voice.stop()
        }
    }

    func testIdleRenewalLetsLateWordsFinishAndDoesNotExtendForever() {
        let voice = VoiceSession()
        voice.onIdle = {}
        var inputs: [String] = []
        voice.onCommand = { inputs.append($0) }
        let id = voice.beginSimulatedStream()
        let now = ContinuousClock.now
        voice.meter(0.64, id: id, at: now)
        voice.timeLimitReached(id: id, at: now + .milliseconds(10))
        XCTAssertTrue(voice.isListening)
        voice.meter(0.65, id: id, at: now + .milliseconds(80))
        voice.timeLimitReached(id: id, at: now + .milliseconds(100))
        XCTAssertTrue(voice.isFinishing)
        XCTAssertTrue(voice.isReceivingAudio)
        voice.receive("Take a note", final: true, id: id)
        voice.receive("Then open the map", final: true, id: id + 1)
        XCTAssertEqual(inputs, ["Take a note", "Then open the map"])
        voice.stop()
    }

    func testSilentRenewalAndStopInvalidateBothRequests() {
        let voice = VoiceSession()
        var idles = 0
        voice.onIdle = { idles += 1 }
        voice.onCommand = { _ in XCTFail("Stopped audio must not become a command") }
        let id = voice.beginSimulatedStream()
        voice.meter(0, id: id)
        voice.timeLimitReached(id: id)
        XCTAssertTrue(voice.isReceivingAudio)
        XCTAssertTrue(voice.isFinishing)
        XCTAssertFalse(voice.hasPendingSpeech)
        voice.timeLimitReached(id: id)
        XCTAssertTrue(voice.isListening)
        XCTAssertEqual(idles, 1)
        voice.finish()
        let now = ContinuousClock.now
        voice.meter(0.55, id: id + 2, at: now)
        voice.meter(0.65, id: id + 2, at: now + .milliseconds(60))
        XCTAssertTrue(voice.hasPendingSpeech)
        voice.stop()
        voice.receive("Earlier correction", final: true, id: id + 1)
        voice.receive("Buffered phrase", final: true, id: id + 2)
        XCTAssertFalse(voice.isReceivingAudio)
        XCTAssertFalse(voice.hasPendingSpeech)
        XCTAssertTrue(voice.transcript.isEmpty)
    }

    func testCancellationDuringDeliveryCannotRestartBufferedAudio() {
        let voice = VoiceSession()
        var received: [String] = []
        voice.onCommand = { [weak voice] text in
            received.append(text)
            voice?.stop()
        }
        let id = voice.beginSimulatedStream()
        voice.meter(0.15, id: id)
        voice.receive("Stop", final: false, id: id)
        voice.finish()
        let now = ContinuousClock.now
        voice.meter(0.7, id: id + 1, at: now)
        voice.meter(0.8, id: id + 1, at: now + .milliseconds(60))
        voice.receive("Stop", final: true, id: id)
        voice.receive("Stale audio", final: true, id: id + 1)
        XCTAssertEqual(received, ["Stop"])
        XCTAssertFalse(voice.isActive)
        XCTAssertFalse(voice.isReceivingAudio)
        XCTAssertFalse(voice.hasPendingSpeech)
    }

    func testWatchdogMonitorsTheBufferedStreamWithoutReplayingWords() {
        let voice = VoiceSession()
        var retries: [Duration] = []
        voice.onRetry = { retries.append($0) }
        voice.onCommand = { _ in XCTFail("An interrupted phrase cannot execute") }
        let id = voice.beginSimulatedStream()
        let start = ContinuousClock.now
        voice.meter(0, id: id, at: start)
        voice.receive("Use the next document", final: false, id: id)
        voice.finish()
        voice.meter(0, id: id + 1, at: start + .milliseconds(1500))
        voice.checkAudio(at: start + .milliseconds(4500))
        XCTAssertTrue(voice.isReceivingAudio)
        XCTAssertTrue(retries.isEmpty)
        voice.checkAudio(at: start + .milliseconds(5500))
        voice.receive("Use the next document", final: true, id: id)
        voice.receive("Late audio", final: true, id: id + 1)
        XCTAssertEqual(retries, [.seconds(1)])
        XCTAssertFalse(voice.hasPendingSpeech)
        XCTAssertFalse(voice.isReceivingAudio)
    }
}
#endif
