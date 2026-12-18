#if os(macOS)
import XCTest
@testable import SeaDive

// Exercise the real check, replay scorer and log without accessing the network or a display.
private final class ActivityTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let denied = url.host == "denied.invalid"
        let response = HTTPURLResponse(url: url, statusCode: denied ? 401 : 200,
                                       httpVersion: nil, headerFields: nil)!
        let body: String
        if denied {
            body = #"{"error":"hidden-body data:video/mp4;base64,abc"}"#
        } else if url.path.hasSuffix("/models") {
            body = #"{"data":[{"id":"local-video"}]}"#
        } else {
            body = #"{"choices":[{"message":{"content":"Build assets, Run tests"}}]}"#
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ModelActivityTests: XCTestCase {
    @MainActor
    private func makeCheck(_ log: LiveLog) -> VideoCheck {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ActivityTransport.self]
        return VideoCheck(log: log, sessionConfiguration: configuration)
    }

    @MainActor
    private func waitForCompletion(_ check: VideoCheck) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while check.running || check.loadingModels {
            guard ContinuousClock.now < deadline else {
                check.reset()
                return XCTFail("Model check did not finish")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    func testReplayProgressAndScoresStayTogether() async throws {
        let log = LiveLog()
        let check = makeCheck(log)
        let url = "https://local.invalid:8080/private-path/v1"
        check.loadModels(baseURL: url, key: "test-credential")
        try await waitForCompletion(check)
        XCTAssertEqual(check.models, ["local-video"])
        let listTrace = try XCTUnwrap(log.entries.first?.trace)
        XCTAssertEqual(log.entries.last?.trace, listTrace)
        XCTAssertEqual(log.entries.last?.kind, .response)

        check.testReplay(baseURL: url, model: "local-video", key: "test-credential")
        try await waitForCompletion(check)
        let replayTrace = try XCTUnwrap(log.entries.last?.trace)
        XCTAssertNotEqual(listTrace, replayTrace)
        let events = log.entries.filter { $0.trace == replayTrace }
        XCTAssertEqual(events.filter { $0.detail.contains(ReplayChallenge.prompt) }.count, 2)
        let text = log.text(for: events)
        XCTAssertTrue(text.contains("local-video"))
        XCTAssertTrue(text.contains("local.invalid:8080"))
        XCTAssertTrue(text.contains("A matched"))
        XCTAssertTrue(text.contains("B missed"))
        XCTAssertFalse(text.contains("Build assets, Run tests"))
        XCTAssertFalse(text.contains("private-path"))
        XCTAssertFalse(text.contains("test-credential"))
    }

    @MainActor
    func testCancellationAndSanitizedFailures() async throws {
        let log = LiveLog()
        let check = makeCheck(log)
        check.start(baseURL: "https://local.invalid", model: "model test-credential", key: " test-credential ")
        let trace = try XCTUnwrap(log.entries.first?.trace)
        check.reset()
        XCTAssertTrue(log.entries.last?.title.contains("cancelled") == true)
        check.loadModels(baseURL: "https://denied.invalid", key: "test-credential")
        try await waitForCompletion(check)
        XCTAssertEqual(log.entries.filter { $0.trace == trace }.count, 2)
        XCTAssertEqual(log.entries.last?.kind, .error)
        XCTAssertTrue(log.entries.last?.detail.contains("denied access") == true)

        check.loadModels(baseURL: "https://user:hidden-pass@local.invalid?x=hidden-query", key: "")
        try await waitForCompletion(check)
        XCTAssertEqual(log.entries.last?.kind, .error)
        let text = log.text(for: log.entries)
        for secret in ["test-credential", "hidden-pass", "hidden-query", "hidden-body", "base64,"] {
            XCTAssertFalse(text.contains(secret))
        }
    }

    @MainActor
    func testIdleCaptureRejectionIsVisible() async {
        let log = LiveLog()
        let session = LiveSession(log: log)
        session.beginObservation()
        XCTAssertFalse(session.observing)
        XCTAssertEqual(log.entries.last?.kind, .error)
        XCTAssertTrue(log.entries.last?.detail.contains("screen capture") == true)
    }
}
#endif
