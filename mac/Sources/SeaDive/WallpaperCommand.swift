import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Settings navigation, a local image preview, and one confirmed write to the primary display.
@MainActor
struct WallpaperCommand {
    struct Display: Equatable {
        let id: CGDirectDisplayID
        let name: String
        let size: CGSize
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")!
    let openSettings: @MainActor () async throws -> Void
    let pictures: @MainActor () throws -> URL
    let choose: @MainActor () async throws -> URL?
    let display: @MainActor () throws -> Display
    let review: @MainActor (NSImage, String, Display) async -> Bool
    /// True if macOS also reported the requested image immediately after the write.
    let apply: @MainActor (URL, Display) throws -> Bool

    static let live = Self(
        openSettings: {
            do {
                _ = try await NSWorkspace.shared.open(settingsURL, configuration: .init())
            } catch {
                throw CommandProblem("Couldn’t open Wallpaper. Go to System Settings → Wallpaper.")
            }
        },
        pictures: {
            try FileManager.default.url(for: .picturesDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: false)
        },
        choose: pickImage,
        display: { try primary().display },
        review: { image, filename, screen in
            await WallpaperReview().confirm(image: image, filename: filename, display: screen.name,
                                             aspectRatio: screen.size.width / screen.size.height)
        },
        apply: { url, expected in
            let (screen, current) = try primary()
            guard current == expected else { throw displayChanged }
            let workspace = NSWorkspace.shared
            let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true
            ]
            try workspace.setDesktopImageURL(url, for: screen, options: options)
            return workspace.desktopImageURL(for: screen)?.resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
        })

    func change(filename: String?, openingSettings: Bool,
                report: (LiveLog.Kind, String, String) -> Void = { _, _, _ in }) async throws -> String {
        try Task.checkCancellation()
        if openingSettings {
            report(.action, "Opening System Settings → Wallpaper", Self.settingsURL.absoluteString)
            try await openSettings()
        }
        try Task.checkCancellation()
        let file: URL
        if let filename {
            report(.action, "Looking in Pictures", filename)
            let root = try pictures().resolvingSymlinksInPath()
            file = root.appendingPathComponent(filename).resolvingSymlinksInPath()
            guard file.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
                  FileManager.default.fileExists(atPath: file.path) else {
                throw CommandProblem("Couldn’t find “\(filename)” in Pictures. Try “Change my wallpaper” to choose a file.")
            }
        } else {
            report(.action, "Waiting for a picture", "Choose a file to preview.")
            guard let selected = try await choose() else { return "Cancelled. Wallpaper unchanged." }
            file = selected.resolvingSymlinksInPath()
        }
        try Task.checkCancellation()
        let version = try FileVersion(file)
        let thumbnail = try await Self.thumbnail(of: file)
        try Task.checkCancellation()
        let target = try display()
        let image = NSImage(cgImage: thumbnail, size: .zero)
        report(.decision, "Waiting for wallpaper approval", file.lastPathComponent + " · " + target.name)
        let approved = await review(image, file.lastPathComponent, target)
        try Task.checkCancellation()
        guard approved else { return "Cancelled. Wallpaper unchanged." }

        guard try FileVersion(file) == version else {
            throw CommandProblem("The image changed. Preview it again before setting the wallpaper.")
        }
        guard try display() == target else { throw Self.displayChanged }
        try Task.checkCancellation()
        report(.action, "Setting desktop background", target.name)
        if try apply(file, target) {
            return "Set “\(file.lastPathComponent)” as the wallpaper on \(target.name)."
        }
        return "macOS accepted the change. Check \(target.name) because the new wallpaper couldn’t be verified."
    }

    private static let displayChanged = CommandProblem("The main display changed. Preview the wallpaper again.")

    private static func primary() throws -> (screen: NSScreen, display: Display) {
        // NSScreen.main can follow the focused window to another monitor.
        guard let screen = NSScreen.screens.first,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              !screen.frame.isEmpty else { throw CommandProblem("No main display is available.") }
        return (screen, Display(id: number.uint32Value, name: screen.localizedName, size: screen.frame.size))
    }

    private static func pickImage() async throws -> URL? {
        try Task.checkCancellation()
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.title = "Choose a desktop background"
        panel.prompt = "Preview"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .tiff, .webP]
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        return await withTaskCancellationHandler {
            await panel.begin() == .OK ? panel.url : nil
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
    }

    // Use a bounded, orientation-correct thumbnail. macOS receives the original local file.
    nonisolated private static func thumbnail(of file: URL) async throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let type = CGImageSourceGetType(source),
              let format = UTType(type as String),
              [UTType.jpeg, .png, .heic, .heif, .tiff, .webP].contains(format),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CommandProblem("Couldn’t preview that image. Choose a JPEG, PNG, HEIC, HEIF, TIFF or WebP file.")
        }
        return bitmap
    }

    private struct FileVersion: Equatable {
        let number: UInt64
        let size: UInt64
        let modified: Date

        init(_ url: URL) throws {
            guard url.isFileURL,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let number = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else {
                throw CommandProblem("The picture isn’t available. Choose a local image file.")
            }
            self.number = number.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }
}
