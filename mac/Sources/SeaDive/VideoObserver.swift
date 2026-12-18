import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct Sample: Sendable {
    let time: Double
    let jpeg: Data
}

/// One rolling history per source. Only the caller decides when to request an observation.
@MainActor
final class VideoObserver {
    private let session: URLSession
    private var samples: [Sample] = []
    private var bytes = 0
    private var rate = 2
    private var duration = 4.0
    private var lastTime: Double?
    private var lastArrival = 0.0
    private var pending: (image: CGImage, time: Double)?
    private var sampler: Task<Void, Never>?
    private var generation = 0

    init(session: URLSession = URLSession(configuration: .ephemeral)) { self.session = session }

    var sampleCount: Int { samples.count }

    /// This check cannot access an observer's live frame history.
    nonisolated static func syntheticClip(_ pattern: VideoPattern) async throws -> Data {
        let error = ObservationError("Couldn’t prepare the color test clip.")
        guard pattern.order.count == 3,
              let context = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw error }
        var frames: [Sample] = []
        for (second, color) in pattern.order.enumerated() {
            try Task.checkCancellation()
            context.setFillColor(red: color == .red || color == .yellow ? 1 : 0,
                                 green: color == .green || color == .yellow ? 1 : 0,
                                 blue: color == .blue ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            guard let image = context.makeImage(), let jpeg = await ClipEncoder.compress(image) else { throw error }
            frames.append(Sample(time: Double(second), jpeg: jpeg))
        }
        // The last sample tick is 2.75 s. Each color is held for four frames.
        let clip = try await ClipEncoder.movie(frames, end: 2.75, rate: 4, duration: 3)
        return clip.mp4
    }

    func reset() {
        generation += 1
        sampler?.cancel()
        sampler = nil
        pending = nil
        samples.removeAll()
        bytes = 0
        lastTime = nil
    }

    func ingest(_ image: CGImage, at time: Double, fps: Int, window: Double) {
        guard time.isFinite, window.isFinite else { return }
        if let lastTime, time < lastTime { reset() }
        rate = min(12, max(1, fps))
        duration = min(8, max(1, window))
        lastTime = time
        lastArrival = ProcessInfo.processInfo.systemUptime
        // Keep one pending image so even a final change before an idle display gets sampled.
        pending = (image, time)
        guard sampler == nil else { return }
        sampler = Task { [weak self] in
            guard let self else { return }
            while let next = self.pending {
                if let previous = self.samples.last {
                    let wait = 1 / Double(self.rate) - (next.time - previous.time)
                    if wait > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                    }
                }
                guard !Task.isCancelled, let frame = self.pending else { return }
                self.pending = nil
                let jpeg = await ClipEncoder.compress(frame.image)
                guard !Task.isCancelled else { return }
                guard let jpeg else {
                    self.samples.removeAll()
                    self.bytes = 0
                    continue
                }
                self.samples.append(Sample(time: frame.time, jpeg: jpeg))
                self.bytes += jpeg.count
                // Retain one preceding frame to represent a screen held across the boundary.
                while self.samples.count > 96 || self.bytes > 64 * 1024 * 1024 ||
                        (self.samples.count > 1 && self.samples[1].time <= frame.time - self.duration) {
                    self.bytes -= self.samples.removeFirst().jpeg.count
                }
            }
            self.sampler = nil
        }
    }

    func observe(baseURL: String, model: String, apiKey: String, prompt: String,
                 detailEnabled: Bool = false, fastPlanning: Bool? = nil) async throws -> String {
        guard let lastTime, !samples.isEmpty else { throw ObservationError("Waiting for a screen sample.") }
        let id = generation
        // ScreenCaptureKit may stop sending frames while the display is unchanged.
        let end = lastTime + max(0, ProcessInfo.processInfo.systemUptime - lastArrival)
        let endpoint = try VideoEndpoint(baseURL: baseURL, model: model, apiKey: apiKey, fastPlanning: fastPlanning)
        try Task.checkCancellation()
        let clip = try await ClipEncoder.movie(samples, end: end, rate: rate, duration: duration,
                                               detailEnabled: detailEnabled)
        guard id == generation else { throw CancellationError() }
        let result = try await endpoint.observe(mp4: clip.mp4, prompt: prompt, session: session, detail: clip.detail)
        try Task.checkCancellation()
        guard id == generation else { throw CancellationError() }
        return result
    }
}

/// Select one brief change among the frames that actually went into the MP4.
private struct DetailSelector {
    private struct Frame {
        let index: Int
        let pixels: [UInt8]
        let detail: VideoDetail
    }

    private var previous: Frame?
    private var middle: Frame?
    private var bestScore = 0.0
    private(set) var best: VideoDetail?

    mutating func consider(_ image: CGImage, index: Int, jpeg: Data, time: CMTime) {
        // A static display can hold one captured image across many output ticks.
        let held = middle?.index == index
        guard let pixels = held ? middle?.pixels : Self.thumbnail(image) else {
            previous = nil
            middle = nil
            return
        }
        if !held, let a = previous, let b = middle, a.index != b.index {
            // Per-pixel reversals count. A monotonic fade or a persistent step scores zero.
            var total = 0
            for i in pixels.indices {
                let left = Int(a.pixels[i]), center = Int(b.pixels[i]), right = Int(pixels[i])
                total += max(0, abs(2 * center - left - right) - abs(left - right))
            }
            let score = Double(total) / (2 * Double(pixels.count))
            if score >= 1, score > bestScore {
                bestScore = score
                best = b.detail
            }
        }
        previous = middle
        middle = Frame(index: index, pixels: pixels, detail: VideoDetail(jpeg: jpeg, seconds: time.seconds))
    }

    private static func thumbnail(_ image: CGImage) -> [UInt8]? {
        let width = 64, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        return drawn ? pixels : nil
    }
}

// Nonisolated async work runs on the generic executor, away from capture and the overlay.
private enum ClipEncoder {
    static func compress(_ image: CGImage) async -> Data? {
        autoreleasepool {
            let scale = min(1, 1920.0 / Double(max(image.width, image.height)))
            let width = max(2, Int(Double(image.width) * scale) / 2 * 2)
            let height = max(2, Int(Double(image.height) * scale) / 2 * 2)
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            let data = NSMutableData()
            guard let scaled = ctx.makeImage(),
                  let dst = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(dst, scaled, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
            return CGImageDestinationFinalize(dst) ? data as Data : nil
        }
    }

    private static let encodingError = ObservationError("Could not encode the screen clip. Try a smaller resolution.")

    private static func decode(_ sample: Sample) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(sample.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw encodingError }
        return image
    }

    private static func append(_ image: CGImage, to adapter: AVAssetWriterInputPixelBufferAdaptor,
                               at pts: CMTime) throws {
        var pixel: CVPixelBuffer?
        guard let pool = adapter.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess,
              let pixel, CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { throw encodingError }
        do {
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            let width = CVPixelBufferGetWidth(pixel)
            let height = CVPixelBufferGetHeight(pixel)
            guard let base = CVPixelBufferGetBaseAddress(pixel),
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
            else { throw encodingError }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        guard adapter.append(pixel, withPresentationTime: pts) else { throw encodingError }
    }

    static func movie(_ samples: [Sample], end: Double, rate: Int, duration: Double,
                      detailEnabled: Bool = false) async throws -> (mp4: Data, detail: VideoDetail?) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mp4) else { throw encodingError }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        var current = try decode(samples[0])
        let newest = try (samples.count == 1 ? current : decode(samples[samples.count - 1]))
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: newest.width, AVVideoHeightKey: newest.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000, AVVideoExpectedSourceFrameRateKey: rate,
                AVVideoAllowFrameReorderingKey: false
            ] as [String: Any]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: newest.width, kCVPixelBufferHeightKey as String: newest.height,
            kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw encodingError }
        writer.add(input)
        guard writer.startWriting() else { throw encodingError }
        writer.startSession(atSourceTime: .zero)

        let available = max(0, min(duration, end - samples[0].time))
        let count = max(1, min(Int(duration * Double(rate)), 1 + Int(available * Double(rate))))
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var selector = detailEnabled ? DetailSelector() : nil
        var index = 0
        for i in 0..<count {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline else { throw encodingError }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let tick = end - Double(count - i - 1) / Double(rate)
            let previous = index
            while index + 1 < samples.count, samples[index + 1].time <= tick { index += 1 }
            if index != previous {
                current = try (index == samples.count - 1 ? newest : decode(samples[index]))
            }
            try autoreleasepool {
                let time = CMTime(value: Int64(i), timescale: Int32(rate))
                try append(current, to: adapter, at: time)
                selector?.consider(current, index: index, jpeg: samples[index].jpeg, time: time)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: Int32(rate)))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed, let data = try? Data(contentsOf: file) else { throw encodingError }
        return (data, selector?.best)
    }
}
