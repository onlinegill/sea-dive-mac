import XCTest
@testable import SeaDive
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import AVFoundation
#endif

private final class FixedReplayAnswer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = #"{"choices":[{"message":{"content":"Build assets, Run tests"}}]}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ReplayTests: XCTestCase {
    func testScoring() {
        let forward = "Build assets, Run tests"
        XCTAssertTrue(ReplayChallenge.matches(forward, reversed: false))
        XCTAssertFalse(ReplayChallenge.matches(forward, reversed: true))
        XCTAssertTrue(ReplayChallenge.matches(" RUN TESTS → Build assets. ", reversed: true))
        XCTAssertFalse(ReplayChallenge.matches("Build assets", reversed: false))
        XCTAssertFalse(ReplayChallenge.matches(forward + ". Click Retry", reversed: false))
        for label in ["Build assets", "Run tests", "Cache miss", "Retry"] {
            XCTAssertFalse(ReplayChallenge.prompt.localizedCaseInsensitiveContains(label))
        }
    }

    @MainActor
    func testRepeatingOneAnswerOnlyPassesOneClip() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixedReplayAnswer.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try VideoEndpoint(baseURL: "https://replay.invalid", model: "test", apiKey: "")
        var order = [Int]()
        let results = try await ReplayChallenge.run(endpoint: endpoint, session: session) { order.append($0) }
        XCTAssertEqual(order, [1, 2])
        XCTAssertEqual(results.map(\.correct), [true, false])
    }

    #if os(macOS)
    func testWarningOrder() async throws {
        var neutral: Data?
        for (name, reversed) in ReplayChallenge.clips {
            let frames = try await decode(ReplayChallenge.directory.appendingPathComponent(name), neutral: &neutral)
            let phases: [Alert] = [.none, .build, .none, .tests, .none]
            let expected = (reversed ? Array(phases.reversed()) : phases).flatMap { Array(repeating: $0, count: 4) }
            XCTAssertEqual(frames, expected, name)
        }

        // The default test ends after validating both clips. Only explicit replay settings opt in.
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_REPLAY_URL"], !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let model = env["SEA_DIVE_REPLAY_MODEL"], !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_REPLAY_KEY"] ?? "")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let results = try await ReplayChallenge.run(endpoint: endpoint, session: session)
        XCTAssertEqual(results.map(\.correct), [true, true], "Expected both warning orders to match.")
    }

    private enum Alert { case none, build, tests, both }

    private func decode(_ url: URL, neutral: inout Data?) async throws -> [Alert] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 5, accuracy: 0.001)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames = [Alert]()
        while let sample = output.copyNextSampleBuffer() {
            XCTAssertEqual(sample.presentationTimeStamp.seconds, Double(frames.count) / 4, accuracy: 0.001)
            let pixel = try XCTUnwrap(sample.imageBuffer)
            guard CVPixelBufferGetWidth(pixel) == 960, CVPixelBufferGetHeight(pixel) == 480,
                  CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                throw ObservationError("Expected a readable 960 × 480 replay frame.")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixel)
            if frames.count == 0 || frames.count == 19 {
                var image = Data(capacity: 960 * 480 * 4)
                for y in 0..<480 { image.append(base + y * stride, count: 960 * 4) }
                if neutral == nil { neutral = image }
                XCTAssertTrue(image == neutral, "Both clips must start and end on the same frame.")
            }
            // Sample solid color inside each status badge, clear of the lettering and icon.
            func amber(_ y: Int) -> Bool {
                let i = y * stride + 890 * 4
                return base[i + 2] > 200 && base[i + 1] > 130 && base[i] < 130
            }
            switch (amber(190), amber(308)) {
            case (false, false): frames.append(.none)
            case (true, false): frames.append(.build)
            case (false, true): frames.append(.tests)
            case (true, true): frames.append(.both)
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return frames
    }
    #endif
}
