import AppKit
import ImageIO

/// A single supported workflow. The requested site is fixed, independently of the transcript.
@MainActor
struct GitHubLogoCommand {
    struct Capture {
        let png: Data
        let source: String
    }

    let directory: URL
    let capture: @MainActor () async throws -> Capture

    static func live(cue: SafariLogoCue, savingIn output: URL? = nil) throws -> Self {
        let folder = try output ?? FileManager.default.url(for: .picturesDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
            .appendingPathComponent("SeaDive", isDirectory: true)
        return Self(directory: folder) {
            let workspace = NSWorkspace.shared
            guard let safari = workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari"),
                  let url = URL(string: "https://github.com/") else {
                throw CommandProblem("Safari is unavailable on this Mac.")
            }
            let app = try await workspace.open([url], withApplicationAt: safari, configuration: .init())
            try Task.checkCancellation()
            guard app.bundleIdentifier == "com.apple.Safari", !app.isTerminated else {
                throw CommandProblem("Safari did not accept the GitHub link.")
            }
            cue.showWhenReady(for: app.processIdentifier)
            // The PNG comes from a signed-out session, even when the user's Safari tab is logged in.
            let png = try await GitHubSnapshot.render()
            return Capture(png: png, source: "public GitHub page in WebKit")
        }
    }

    func execute() async throws -> (file: URL, source: String) {
        try Task.checkCancellation()
        let image = try await capture()
        try Task.checkCancellation()
        guard image.png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(image.png as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              decoded.width > 0, decoded.height > 0 else {
            throw CommandProblem("The GitHub screenshot was incomplete. No file was saved.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("GitHub-\(UUID().uuidString.prefix(8)).png")
        try Task.checkCancellation()
        try image.png.write(to: file, options: .withoutOverwriting)
        return (file, image.source)
    }
}
