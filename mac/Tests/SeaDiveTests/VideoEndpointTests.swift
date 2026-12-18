import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SeaDive

// Synthetic 64×36 H.264 MP4, two frames at 2 FPS (red then blue), generated with ffmpeg.
// Keep the 933-byte fixture inline so the same tests run on hosts without a video encoder.
private let fixture = Data(base64Encoded: """
AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMybW9vdgAAAGxtdmhkAAAAAAAAAAAA
AAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAA
AABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAl10cmFrAAAAXHRraGQAAAADAAAA
AAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAA
AAAAAAAAAABAAAAAAEAAAAAkAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAA
AAHVbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZp
ZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABgG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAA
ACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAUBzdGJsAAAAwHN0c2QAAAAAAAAA
AQAAALBhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAJABIAAAASAAAAAAAAAABFUxhdmM2
MS4xOS4xMDEgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAANmF2Y0MBZAAK/+EAGWdkAAqs2UR/nwEQ
AAADABAAAAMAQPEiWWABAAZo6+PLIsD9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAA
AhgAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAIAACAAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAcc3Rz
YwAAAAAAAAABAAAAAQAAAAIAAAABAAAAHHN0c3oAAAAAAAAAAAAAAAIAAAApAAAAGgAAABRzdGNv
AAAAAAAAAAEAAANiAAAAYXVkdGEAAABZbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwA
AAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2MS43LjEwMwAAAAhm
cmVlAAAAS21kYXQAAAAlZYiEABL//ujJ/MsrL+PUN7NGKbNJpxzCPR0j/rkHZkvIIcFiwQAAABZB
miFjngfgJ8BQAP4D8A/UEv/+tTlY
""", options: .ignoreUnknownCharacters)!

// 64×36 blue JPEG matching the second frame in the video fixture.
private let still = Data(base64Encoded: """
/9j/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYxLjE5LjEwMQD/2wBDAAgEBAQEBAUFBQUFBQYG
BgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABNAAEB
AAAAAAAAAAAAAAAAAAAABwEBAQEAAAAAAAAAAAAAAAAAAAUHEAEAAAAAAAAAAAAAAAAAAAAAEQEA
AAAAAAAAAAAAAAAAAAAA/8AAEQgAJABAAwEiAAIRAAMRAP/aAAwDAQACEQMRAD8AjgDf0sAAAAAA
AAAAAAAAAAAAAAAB/9k=
""", options: .ignoreUnknownCharacters)!

private let screenshot = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

// Intercept all HTTP traffic. Each request selects its response without shared mutable state.
private final class VideoStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let scenario = String(host.prefix { $0 != "." })
        if scenario == "timeout" || scenario == "offline" {
            client?.urlProtocol(self, didFailWithError: URLError(scenario == "timeout" ? .timedOut : .notConnectedToInternet))
            return
        }
        let status = Int(scenario) ?? 200
        let payload: String
        switch scenario {
        case "models", "gateway", "custom":
            let paths = ["models": "/v1/models", "gateway": "/gateway/v1/models", "custom": "/custom/models"]
            XCTAssertEqual(url.path, paths[scenario])
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           scenario == "custom" ? nil : "Bearer test-credential")
            payload = #"{"data":[{"id":"vision/z"},{"id":" a "},{"id":"vision/z"},{"id":"  "}]}"#
        case "modelecho":
            payload = #"{"data":[{"id":"Bearer test-credential"},{"id":"data:video/mp4;base64,AA=="},{"id":"ok"}]}"#
        case "nomodels":
            payload = #"{"data":[]}"#
        case "logo", "fastlogo":
            do { try verifyRequest(scenario) } catch { XCTFail("Invalid image request: \(error)") }
            payload = #"{"choices":[{"message":{"content":"{\"x\":137,\"y\":902}"}}]}"#
        case "fenced":
            payload = #"{"choices":[{"message":{"content":"```json\n{\"x\":0,\"y\":1000}\n```"}}]}"#
        case "absent": payload = #"{"choices":[{"message":{"content":"null"}}]}"#
        case "outside": payload = #"{"choices":[{"message":{"content":"{\"x\":1001,\"y\":0}"}}]}"#
        case "negative": payload = #"{"choices":[{"message":{"content":"{\"x\":0,\"y\":-1}"}}]}"#
        case "fraction": payload = #"{"choices":[{"message":{"content":"{\"x\":0.5,\"y\":78}"}}]}"#
        case "extra": payload = #"{"choices":[{"message":{"content":"{\"x\":1,\"y\":2,\"click\":1}"}}]}"#
        case "missing": payload = #"{"choices":[{"message":{"content":"{\"x\":27}"}}]}"#
        case "prose": payload = #"{"choices":[{"message":{"content":"{\"x\":0,\"y\":10} then click"}}]}"#
        case "auth", "anonymous", "proxy", "detail":
            do { try verifyRequest(scenario) } catch { XCTFail("Invalid chat request: \(error)") }
            payload = #"{"choices":[{"message":{"content":"  Red, then blue.\n"}}]}"#
        case "limit": payload = #"{"choices":[{"finish_reason":"length","message":{"content":null,"reasoning_content":"hidden"}}]}"#
        case "partial": payload = #"{"choices":[{"finish_reason":"length","message":{"content":"unfinished"}}]}"#
        case "badjson": payload = "not JSON"
        case "empty": payload = #"{"choices":[]}"#
        case "blank": payload = #"{"choices":[{"message":{"content":"  "}}]}"#
        case "keyecho": payload = #"{"choices":[{"message":{"content":"Bearer test-credential"}}]}"#
        case "clipecho": payload = #"{"choices":[{"message":{"content":"data:video/mp4;base64,AA=="}}]}"#
        case "blocked":
            XCTFail("Invalid or cancelled input reached the transport")
            payload = "{}"
        default: payload = #"{"error":"test-credential data:video/mp4;base64,AA=="}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func verifyRequest(_ scenario: String) throws {
        let path = scenario == "proxy" ? "/gateway/v1/chat/completions" : "/v1/chat/completions"
        XCTAssertEqual(request.url?.path, path)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       ["auth", "detail", "logo", "fastlogo"].contains(scenario) ? "Bearer test-credential" : nil)
        let data: Data
        if let body = request.httpBody {
            data = body
        } else {
            // Darwin can expose request bodies as streams to URLProtocol.
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            var bytes = Data()
            while true {
                let count = stream.read(&buffer, maxLength: 4096)
                guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                if count == 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            data = bytes
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "test-video")
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertEqual(body["max_tokens"] as? Int, ["logo", "fastlogo"].contains(scenario) ? 512 : 4096)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("test-credential"))
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["role"] as? String, "user")
        let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        let types = parts.compactMap { $0["type"] as? String }
        if scenario == "fastlogo" {
            XCTAssertEqual(body["chat_template_kwargs"] as? [String: Bool], ["enable_thinking": false])
            let expected = """
                {"type":"json_schema","json_schema":{"name":"location","strict":true,"schema":{
                  "anyOf":[{"type":"object","additionalProperties":false,"required":["x","y"],"properties":{
                    "x":{"type":"integer","minimum":0,"maximum":1000},
                    "y":{"type":"integer","minimum":0,"maximum":1000}
                  }},{"type":"null"}]
                }}}
                """
            let schema = try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary
            XCTAssertEqual(body["response_format"] as? NSDictionary, schema)
        } else {
            XCTAssertNil(body["chat_template_kwargs"])
            XCTAssertNil(body["response_format"])
        }
        if scenario == "logo" || scenario == "fastlogo" {
            XCTAssertEqual(body["temperature"] as? Int, 0)
            XCTAssertEqual(types, ["image_url", "text"])
            let image = try XCTUnwrap(parts.first?["image_url"] as? [String: String])
            XCTAssertEqual(image["url"], "data:image/png;base64," + screenshot.base64EncodedString())
            let question = try XCTUnwrap(parts.last?["text"] as? String)
            XCTAssertTrue(question.contains("GitHub logo"))
            XCTAssertTrue(question.contains("top left"))
            XCTAssertTrue(question.contains("1000"))
            return
        }
        XCTAssertNil(body["temperature"])
        let video = try XCTUnwrap(parts.first?["video_url"] as? [String: String])
        XCTAssertEqual(video["url"], "data:video/mp4;base64," + fixture.base64EncodedString())
        if scenario == "detail" {
            XCTAssertEqual(types, ["video_url", "image_url", "text"])
            let image = try XCTUnwrap(parts.dropFirst().first?["image_url"] as? [String: String])
            XCTAssertEqual(image["url"], "data:image/jpeg;base64," + still.base64EncodedString())
            XCTAssertEqual(parts.last?["text"] as? String,
                           "The still is a detail frame from 0.50 seconds in the video. Which colour appeared first?")
        } else {
            XCTAssertEqual(types, ["video_url", "text"])
            XCTAssertEqual(parts.last?["text"] as? String, "Which colour appeared first?")
        }
    }
}

final class VideoEndpointTests: XCTestCase {
    private func locate(_ host: String, png: Data = screenshot, fast: Bool = false) async throws -> CGPoint {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let endpoint = try VideoEndpoint(baseURL: "https://\(host).invalid/v1", model: "test-video",
                                         apiKey: "test-credential")
        return try await endpoint.locateGitHubLogo(png: png, session: session, fast: fast)
    }

    func testLogoUsesJustOnePNGAndNormalizesCoordinates() async throws {
        let point = try await locate("logo")
        XCTAssertEqual(point, CGPoint(x: 0.137, y: 0.902))
        let corner = try await locate("fenced")
        XCTAssertEqual(corner, CGPoint(x: 0, y: 1))
    }

    func testFastCoordinatesUseSchemaAndHandleUnsupportedEndpoints() async throws {
        let point = try await locate("fastlogo", fast: true)
        XCTAssertEqual(point, CGPoint(x: 0.137, y: 0.902))
        for code in ["400", "415", "422"] {
            do {
                _ = try await locate(code, fast: true)
                XCTFail("Expected a fast coordinates rejection")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Disable Fast coordinates"))
                XCTAssertFalse(error.localizedDescription.contains("test-credential"))
                XCTAssertFalse(error.localizedDescription.contains("base64,"))
            }
        }
    }

    func testLogoRejectsMissingInvalidAndUnsafeReplies() async {
        for host in ["absent", "outside", "negative", "fraction", "extra", "missing", "prose",
                     "keyecho", "clipecho", "422", "401", "timeout"] {
            do {
                _ = try await locate(host)
                XCTFail("Unexpected logo result from \(host)")
            } catch {
                XCTAssertTrue(error is ObservationError)
                XCTAssertFalse(error.localizedDescription.contains("test-credential"))
                XCTAssertFalse(error.localizedDescription.contains("base64,"))
                if host == "422" { XCTAssertTrue(error.localizedDescription.contains("image_url")) }
                if host == "absent" { XCTAssertTrue(error.localizedDescription.contains("could not find")) }
            }
        }
    }

    func testInvalidScreenshotNeverLeavesClient() async {
        for bytes in [Data(), still, screenshot.dropLast(), Data(repeating: 0, count: 16 * 1024 * 1024 + 1)] {
            do {
                _ = try await locate("blocked", png: bytes)
                XCTFail("Accepted invalid screenshot")
            } catch {
                XCTAssertTrue(error is ObservationError)
            }
        }
    }

    private func list(_ url: String, key: String = " test-credential ") async throws -> [String] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await VideoEndpoint.models(baseURL: url, apiKey: key, session: session)
    }

    func testModelListPreservesGatewayAndNormalizesIDs() async throws {
        for base in ["https://models.invalid:8000", "https://models.invalid/v1/",
                     "https://gateway.invalid/gateway/v1", "https://gateway.invalid/gateway/v1/chat/completions",
                     "https://gateway.invalid/gateway/v1/chat/completions/"] {
            let ids = try await list(base)
            XCTAssertEqual(ids, ["a", "vision/z"])
        }
        let anonymous = try await list("http://custom.invalid/custom", key: " ")
        XCTAssertEqual(anonymous, ["a", "vision/z"])
        let empty = try await list("https://nomodels.invalid")
        XCTAssertTrue(empty.isEmpty)
    }

    func testModelListRejectsBadInputsAndHidesPayloads() async throws {
        let ids = try await list("https://modelecho.invalid")
        XCTAssertEqual(ids, ["ok"])
        for (host, expected) in [("401", "API key"), ("404", "HTTP 404"), ("badjson", "format"),
                                 ("offline", "network"), ("blocked", "control characters"),
                                 ("blocked?key=test-credential", "URL")] {
            do {
                _ = try await list("https://\(host).invalid", key: host == "blocked" ? "a\nb" : "test-credential")
                XCTFail("Accepted malformed model request or response")
            } catch {
                let message = error.localizedDescription
                XCTAssertTrue(message.contains(expected), message)
                XCTAssertFalse(message.contains("test-credential"))
                XCTAssertFalse(message.contains("base64,"))
            }
        }
    }

    private func observe(_ host: String, path: String = "", key: String = "test-credential",
                         mp4: Data = fixture, detail: VideoDetail? = nil) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let endpoint = try VideoEndpoint(baseURL: "https://\(host).invalid:8000\(path)",
                                         model: " test-video ", apiKey: key)
        return try await endpoint.observe(mp4: mp4, prompt: "Which colour appeared first?", session: session,
                                          detail: detail)
    }

    func testDetailFrameRequestAndMixedMediaRejection() async throws {
        let detail = VideoDetail(jpeg: still, seconds: 0.5)
        let reply = try await observe("detail", detail: detail)
        XCTAssertEqual(reply, "Red, then blue.")
        for code in ["400", "415", "422"] {
            do {
                _ = try await observe(code, detail: detail)
                XCTFail("Expected mixed media rejection")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("disable Include detail frame"))
                XCTAssertFalse(error.localizedDescription.contains("test-credential"))
            }
        }
    }

    func testInvalidDetailNeverLeavesClient() async {
        let oversized = Data(repeating: 0, count: 16 * 1024 * 1024 - fixture.count + 1)
        for (image, seconds, message) in [
            (still, -0.1, "timestamp"), (still, Double.nan, "timestamp"), (still, Double.infinity, "timestamp"),
            (still.dropFirst(), 0, "JPEG"), (still.dropLast(), 0, "JPEG"), (oversized, 0, "too large")
        ] {
            do {
                _ = try await observe("blocked", detail: VideoDetail(jpeg: image, seconds: seconds))
                XCTFail("Accepted invalid detail frame")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(message))
            }
        }
    }

    func testMP4RequestAndAuthentication() async throws {
        for path in ["", "/", "/v1", "/v1/", "/v1/chat/completions"] {
            let text = try await observe("auth", path: path, key: " test-credential ")
            XCTAssertEqual(text, "Red, then blue.")
        }
    }

    func testOptionalKeyAndGatewayPrefix() async throws {
        let local = try await observe("anonymous", key: "")
        let proxy = try await observe("proxy", path: "/gateway/v1", key: "  ")
        XCTAssertEqual(local, "Red, then blue.")
        XCTAssertEqual(proxy, local)
    }

    func testRejectInvalidConfiguration() {
        for url in ["", "file:///tmp/test", "http://", "https://user:secret@localhost",
                    "http://localhost?token=test", "http://localhost#test"] {
            XCTAssertThrowsError(try VideoEndpoint(baseURL: url, model: "test-video", apiKey: ""))
        }
        XCTAssertThrowsError(try VideoEndpoint(baseURL: "http://localhost", model: "  ", apiKey: ""))
        XCTAssertThrowsError(try VideoEndpoint(baseURL: "http://localhost", model: "test-video", apiKey: "x\ny"))
    }

    func testInvalidMediaNeverLeavesClient() async {
        for bytes in [Data(), Data("not an MP4".utf8), fixture.prefix(32), fixture.dropLast(1),
                      Data(repeating: 0, count: 16 * 1024 * 1024 + 1)] {
            do {
                _ = try await observe("blocked", mp4: bytes)
                XCTFail("Accepted invalid data")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(bytes.count > 16 * 1024 * 1024 ? "too large" : "MP4"))
            }
        }
    }

    func testRejectedRequestsAndNetworkErrors() async {
        for (host, expected) in [("401", "API key"), ("403", "API key"), ("404", "model name"),
                                 ("413", "too large"), ("422", "video_url"), ("429", "busy"),
                                 ("503", "HTTP 503"), ("timeout", "timed out"), ("offline", "network")] {
            do {
                _ = try await observe(host)
                XCTFail("Expected failure for \(host)")
            } catch {
                let message = error.localizedDescription
                XCTAssertTrue(message.contains(expected), message)
                XCTAssertFalse(message.contains("test-credential"))
                XCTAssertFalse(message.contains("base64,"))
            }
        }
    }

    func testTokenLimitDoesNotExposeReasoningOrPartialAnswers() async {
        for host in ["limit", "partial"] {
            do {
                _ = try await observe(host)
                XCTFail("Accepted truncated completion")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("4096-token limit"))
                XCTAssertFalse(error.localizedDescription.contains("hidden"))
                XCTAssertFalse(error.localizedDescription.contains("unfinished"))
            }
        }
    }

    #if os(macOS)
    func testLiveGeneratedVideoUsesTheObservationRoute() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_VISUAL_TEST"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"],
              let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to a synthetic MP4 test with no screen capture.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let pattern = VideoPattern(order: [.red,.green,.blue])
        let clip = try await VideoObserver.syntheticClip(pattern)
        let reply = try await endpoint.observe(mp4: clip, prompt: VideoPattern.question, session: network)
        let result = pattern.assess(reply)
        XCTAssertTrue(result.matches, result.message)
    }
    #endif

    func testRejectEmptyMalformedAndEchoedReplies() async {
        for host in ["empty", "blank", "badjson", "keyecho", "clipecho"] {
            do {
                _ = try await observe(host)
                XCTFail("Accepted invalid assistant output")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("No usable assistant text"))
            }
        }
    }

    func testCancelledRequestNeverLeavesClient() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await self.observe("blocked")
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
