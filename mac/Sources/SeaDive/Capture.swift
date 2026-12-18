import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

@MainActor
final class DisplayCapture {
    private var session: (stream: SCStream, output: FrameOutput, size: CGSize)?
    private var generation = 0

    func start(
        fps: Int,
        onFrame: @escaping (CGImage, Double) -> Void,
        onError: @escaping (String) -> Void
    ) async throws {
        generation &+= 1
        let id = generation
        await closeSession()
        try checkCurrent(id)

        let content: SCShareableContent
        do {
            // Query ScreenCaptureKit directly rather than blocking upfront on
            // CGPreflightScreenCaptureAccess(), which can report stale false values
            // on macOS 15+ even when ScreenCaptureKit access is granted or promptable.
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            if Self.isPermissionError(error) || !CGPreflightScreenCaptureAccess() {
                throw CaptureError(Self.permissionGuidance)
            }
            throw error
        }
        try checkCurrent(id)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw CaptureError("The main display is unavailable. Check the display connection and try again.")
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == pid }
        let filter: SCContentFilter
        if !ownApps.isEmpty {
            // Exclude the entire process so new overlay windows also stay out of the feed.
            filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        } else {
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == pid }
            filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        }
        let rect = filter.contentRect
        guard rect.width > 0, rect.height > 0, filter.pointPixelScale > 0 else {
            throw CaptureError("The main display has no usable capture area.")
        }
        let width = min(1280, (rect.width * CGFloat(filter.pointPixelScale)).rounded())
        let size = CGSize(width: width, height: (width * rect.height / rect.width).rounded())
        let output = FrameOutput(
            frame: { [weak self] image, time in
                guard self?.generation == id else { return }
                onFrame(image, time)
            },
            failure: { [weak self] message in
                guard let self, self.generation == id else { return }
                self.generation &+= 1
                self.session = nil
                onError(message)
            }
        )
        let stream = SCStream(filter: filter, configuration: configuration(size, fps), delegate: output)
        let queue = DispatchQueue(label: "SeaDive.display", qos: .userInitiated)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        do {
            try await stream.startCapture()
            try checkCurrent(id)
            session = (stream, output, size)
        } catch {
            if generation == id { generation &+= 1 }
            try? stream.removeStreamOutput(output, type: .screen)
            try? await stream.stopCapture()
            if Self.isPermissionError(error) {
                throw CaptureError(Self.permissionGuidance)
            }
            throw error
        }
    }

    nonisolated static let permissionGuidance =
        "Allow SeaDive in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen SeaDive. If SeaDive was already listed from an earlier build, remove it (−), re-add it, and reopen."

    nonisolated static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userDeclined.rawValue {
            return true
        }
        let lower = ns.localizedDescription.lowercased()
        return lower.contains("declined") || lower.contains("tcc") || lower.contains("permission") || lower.contains("screen recording")
    }

    func update(fps: Int) async throws {
        guard let session else { return }
        try await session.stream.updateConfiguration(configuration(session.size, fps))
    }

    func stop() async {
        generation &+= 1
        await closeSession()
    }

    private func closeSession() async {
        guard let old = session else { return }
        session = nil
        try? old.stream.removeStreamOutput(old.output, type: .screen)
        try? await old.stream.stopCapture()
    }

    private func checkCurrent(_ id: Int) throws {
        guard generation == id, !Task.isCancelled else { throw CancellationError() }
    }

    private func configuration(_ size: CGSize, _ fps: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clamping: max(1, fps)))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.capturesAudio = false
        config.showsCursor = true
        return config
    }
}

private struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class FrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let frame: @MainActor (CGImage, Double) -> Void
    private let failure: @MainActor (String) -> Void
    private let lock = NSLock()
    private var pending: (CGImage, Double)?
    private var lastTime = -Double.infinity // Accessed only on the serial sample queue.

    init(frame: @escaping @MainActor (CGImage, Double) -> Void,
         failure: @escaping @MainActor (String) -> Void) {
        self.frame = frame
        self.failure = failure
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let message = error.localizedDescription
        DispatchQueue.main.async { [weak self] in self?.failure(message) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let status = info[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete, let pixels = sample.imageBuffer else { return }

        let ticks = info[.displayTime] as? UInt64 ?? 0
        let time = ticks > 0 ? CMClockMakeHostTimeFromSystemUnits(ticks).seconds : ProcessInfo.processInfo.systemUptime
        guard time > lastTime, let image = copyImage(pixels) else { return }
        lastTime = time

        // At most one delivery can be queued. A busy UI sees the newest frame.
        lock.lock()
        let schedule = pending == nil
        pending = (image, time)
        lock.unlock()
        if schedule {
            DispatchQueue.main.async { [weak self] in self?.deliver() }
        }
    }

    @MainActor private func deliver() {
        lock.lock()
        let next = pending
        pending = nil
        lock.unlock()
        if let (image, time) = next { frame(image, time) }
    }

    // The UI can hold a frame indefinitely. Copy the packed BGRA bytes, including row
    // padding, so ScreenCaptureKit can reuse the IOSurface as soon as we return.
    private func copyImage(_ pixels: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        guard let base = CVPixelBufferGetBaseAddress(pixels),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes: base, count: stride * height) as CFData)
        else { return nil }
        let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: CVPixelBufferGetWidth(pixels), height: height, bitsPerComponent: 8,
                       bitsPerPixel: 32, bytesPerRow: stride, space: space,
                       bitmapInfo: alpha.union(.byteOrder32Little), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
