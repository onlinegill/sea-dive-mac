import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import SeaDive

// A private URLSession keeps this test off the network. Echo the request so the
// test can inspect the MP4 after it crosses the real chat-completions boundary.
private final class EchoTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let data: Data
            if let body = request.httpBody {
                data = body
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 8192)
                var body = Data()
                while true {
                    let size = stream.read(&bytes, maxLength: 8192)
                    if size < 0 { throw URLError(.cannotDecodeRawData) }
                    if size == 0 { break }
                    body.append(contentsOf: bytes.prefix(size))
                }
                data = body
            } else {
                throw URLError(.zeroByteResource)
            }
            let envelope = [
                "path": request.url?.path ?? "",
                "method": request.httpMethod ?? "",
                "body": String(decoding: data, as: UTF8.self)
            ]
            // The real client rejects replies containing a raw data URI.
            let echo = try JSONEncoder().encode(envelope).base64EncodedString()
            let responseBody = try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": echo]]]
            ])
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseBody)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class VideoObserverTests: XCTestCase {
    @MainActor
    private func submittedParts(levels: [CGFloat], detailEnabled: Bool? = nil) async throws -> [[String: Any]] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EchoTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let observer = VideoObserver(session: session)
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 180,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))

        for (i, level) in levels.enumerated() {
            context.setFillColor(red: level, green: level, blue: level, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            observer.ingest(try XCTUnwrap(context.makeImage()), at: 100 + Double(i) * 0.5,
                            fps: 2, window: 4)
            for _ in 0..<200 {
                if observer.sampleCount > i { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(observer.sampleCount, i + 1)
        }

        let endpoint = "http://127.0.0.1:8000/v1"
        let echo: String
        if let detailEnabled {
            echo = try await observer.observe(baseURL: endpoint, model: "video-test", apiKey: "",
                                              prompt: "What changed?", detailEnabled: detailEnabled)
        } else {
            echo = try await observer.observe(baseURL: endpoint, model: "video-test", apiKey: "", prompt: "What changed?")
        }
        observer.reset()
        XCTAssertEqual(observer.sampleCount, 0)
        let envelope = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(Data(base64Encoded: echo)))
        XCTAssertEqual(envelope["path"], "/v1/chat/completions")
        XCTAssertEqual(envelope["method"], "POST")
        let body = try XCTUnwrap(envelope["body"])
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "video-test")
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
    }

    @MainActor
    func testRollingClipSentAsOnePlayableVideo() async throws {
        let parts = try await submittedParts(levels: [0, 1, 0])
        XCTAssertEqual(parts.compactMap { $0["type"] as? String }, ["video_url", "text"])
        let media = parts.compactMap { ($0["video_url"] as? [String: String])?["url"] }
        XCTAssertEqual(media.count, 1)
        let video = try XCTUnwrap(media.first)
        let prefix = "data:video/mp4;base64,"
        XCTAssertTrue(video.hasPrefix(prefix))
        let bytes = try XCTUnwrap(Data(base64Encoded: String(video.dropFirst(prefix.count))))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while output.copyNextSampleBuffer() != nil { count += 1 }
        XCTAssertGreaterThanOrEqual(count, 3)
        XCTAssertEqual(reader.status, .completed)
    }

    @MainActor
    func testDetailUsesStrongestBriefChangeAndItsClipTime() async throws {
        let parts = try await submittedParts(levels: [0, 0.25, 0, 1, 0], detailEnabled: true)
        XCTAssertEqual(parts.compactMap { $0["type"] as? String }, ["video_url", "image_url", "text"])
        let text = try XCTUnwrap(parts.last?["text"] as? String)
        XCTAssertTrue(text.contains("1.50 seconds"), text)
        XCTAssertTrue(text.hasSuffix("What changed?"))

        // The winning frame is white and full size, not a thumbnail or the earlier gray flash.
        let uri = try XCTUnwrap(parts.compactMap { ($0["image_url"] as? [String: String])?["url"] }.first)
        let prefix = "data:image/jpeg;base64,"
        XCTAssertTrue(uri.hasPrefix(prefix))
        let data = try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count))))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)
        let gray = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(gray.data).load(as: UInt8.self)
        XCTAssertGreaterThan(pixel, 230)
    }

    @MainActor
    func testMonotonicAndStaticScenesNeedNoExtraImage() async throws {
        for levels: [CGFloat] in [[0, 0.5, 1], [0, 0, 0]] {
            let parts = try await submittedParts(levels: levels, detailEnabled: true)
            XCTAssertEqual(parts.compactMap { $0["type"] as? String }, ["video_url", "text"])
            XCTAssertEqual(parts.last?["text"] as? String, "What changed?")
        }
    }
}
