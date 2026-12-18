import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ReplayChallenge {
    static let prompt = "Which two pipeline rows briefly show an amber warning, in chronological order? Reply with only the two row names separated by a comma."
    static let clips = [("warnings-a.mp4", false), ("warnings-b.mp4", true)]

    static var directory: URL {
        if Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL {
            return resources.appendingPathComponent("Replay")
        }
        #if DEBUG
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #else
        // Keep the build machine's checkout path out of the distributed executable.
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        #endif
        return root.appendingPathComponent("Fixtures/Replay")
    }

    static func run(endpoint: VideoEndpoint, session: URLSession, directory: URL = directory,
                    progress: @MainActor (Int) -> Void = { _ in }) async throws -> [(correct: Bool, seconds: Double)] {
        var results: [(Bool, Double)] = []
        for (name, reversed) in clips {
            try Task.checkCancellation()
            guard let clip = try? Data(contentsOf: directory.appendingPathComponent(name)) else {
                throw ObservationError("Replay clips are missing. Rebuild or reinstall SeaDive.")
            }
            await progress(results.count + 1)
            let start = ProcessInfo.processInfo.systemUptime
            let reply = try await endpoint.observe(mp4: clip, prompt: prompt, session: session)
            try Task.checkCancellation()
            results.append((matches(reply, reversed: reversed), ProcessInfo.processInfo.systemUptime - start))
        }
        return results
    }

    /// Accept punctuation and case differences. Never return or execute the model's text.
    static func matches(_ answer: String, reversed: Bool) -> Bool {
        guard answer.utf8.count <= 96 else { return false }
        let words = answer.lowercased().split { !$0.isLetter && !$0.isNumber }
        let build = ["build", "assets"], tests = ["run", "tests"]
        return words.map(String.init) == (reversed ? tests + build : build + tests)
    }
}
