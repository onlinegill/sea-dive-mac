import Foundation
#if os(macOS)
import Combine
#endif

struct VideoPattern: Sendable {
    enum Hue: String, CaseIterable, Sendable {
        case red, green, blue, yellow
    }

    let order: [Hue]
    static let question = "Which three solid colors appear in this video, from first to last? Reply only with the three English color names separated by commas."

    init(order: [Hue] = Array(Hue.allCases.shuffled().prefix(3))) {
        self.order = order
    }

    // Never present the server's raw reply or pass it to the command router.
    func assess(_ reply: String) -> (matches: Bool, message: String) {
        let words = reply.lowercased().split { !$0.isLetter }.filter { $0 != "then" && $0 != "and" }
        let colors = words.compactMap { Hue(rawValue: String($0)) }
        let expected = order.map(\.rawValue).joined(separator: " → ")
        guard words.count == colors.count, colors.count == order.count else {
            return (false, "Connected, but couldn’t verify the color order. Expected \(expected).")
        }
        if colors == order { return (true, "Matched \(expected).") }
        let actual = colors.map(\.rawValue).joined(separator: " → ")
        return (false, "Expected \(expected). Received \(actual). Check video support and sampling.")
    }
}

#if os(macOS)
/// One trace per user-initiated check or live clip. Never retain request bodies or endpoint URLs.
@MainActor
struct ModelActivity {
    private let log: LiveLog
    private let id: Int
    private let key: String
    private let start = ProcessInfo.processInfo.systemUptime

    init(log: LiveLog, title: String, baseURL: String, model: String? = nil, key: String, detail: String = "") {
        self.log = log
        id = log.nextTrace()
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var context: [String] = []
        if let model { context.append(model.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                         encodingInvalidCharacters: false),
           let host = url.host, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil {
            context.append(host + (url.port.map { ":\($0)" } ?? ""))
        }
        let description = [context.joined(separator: " · "), detail].filter { !$0.isEmpty }.joined(separator: "\n")
        update(title, description)
    }

    func update(_ title: String, _ detail: String = "") {
        log.record(.model, title, detail, trace: id, redacting: key)
    }

    private var duration: String {
        String(format: "%.2f s", ProcessInfo.processInfo.systemUptime - start)
    }

    func finish(_ title: String, _ detail: String, success: Bool = true) {
        log.record(success ? .response : .error, "\(title) · \(duration)", detail, trace: id, redacting: key)
    }

    func cancel() {
        log.record(.session, "Model request cancelled · \(duration)", trace: id)
    }
}

@MainActor
final class VideoCheck: ObservableObject {
    let log: LiveLog
    private let sessionConfiguration: URLSessionConfiguration?
    private var activity: ModelActivity?
    @Published private(set) var running = false
    @Published private(set) var progress = ""
    @Published private(set) var comparison: LogoComparison?
    @Published private(set) var loadingModels = false
    @Published private(set) var models: [String] = []
    @Published private(set) var feedback: (success: Bool, message: String)?
    private var task: Task<Void, Never>?

    init(log: LiveLog? = nil, sessionConfiguration: URLSessionConfiguration? = nil) {
        self.log = log ?? LiveLog()
        self.sessionConfiguration = sessionConfiguration
    }

    func reset(clearModels: Bool = true) {
        task?.cancel()
        task = nil
        activity?.cancel()
        activity = nil
        running = false
        loadingModels = false
        if clearModels { models = [] }
        feedback = nil
        comparison = nil
        progress = ""
    }

    func loadModels(baseURL: String, key: String, provider: ModelProvider = .compatible) {
        reset()
        loadingModels = true
        let request = ModelActivity(log: log, title: "Requesting model list", baseURL: baseURL, key: key)
        activity = request
        task = Task { [weak self, sessionConfiguration] in
            let session = URLSession(configuration: sessionConfiguration ?? .ephemeral)
            defer { session.invalidateAndCancel() }
            do {
                let ids = try await VideoEndpoint.models(baseURL: baseURL, apiKey: key, session: session, provider: provider)
                try Task.checkCancellation()
                guard !ids.isEmpty else { throw ObservationError("No models listed. Check the API key or enter a model ID.") }
                self?.models = ids
                request.finish("Model list received", "\(ids.count) available in Live tuning.")
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? ObservationError)?.errorDescription ?? "Couldn’t list models. Enter the model ID manually."
                self?.feedback = (false, message)
                request.finish("Model list failed", message, success: false)
            }
            self?.activity = nil
            self?.loadingModels = false
            self?.task = nil
        }
    }

    func compareLogo(baseURL: String, model: String, key: String, headerOnly: Bool, fast: Bool) {
        reset(clearModels: false)
        running = true
        progress = "Finding the GitHub logo in a signed-out WebKit page…"
        let request = ModelActivity(log: log, title: "Preparing GitHub comparison", baseURL: baseURL,
                                    model: model, key: key, detail: headerOnly ? "Header only" : "Full page")
        activity = request
        task = Task { [weak self, sessionConfiguration] in
            do {
                try Task.checkCancellation()
                let endpoint = try VideoEndpoint(baseURL: baseURL, model: model, apiKey: key)
                let sample = try await GitHubSnapshot.measure(headerOnly: headerOnly)
                try Task.checkCancellation()
                self?.progress = "Asking the model to find the logo in the unmarked screenshot…"
                let mode = fast ? "Fast coordinates" : "Standard coordinates"
                request.update("Locating GitHub logo", "\(sample.width) × \(sample.height) PNG · \(mode)")
                let session = URLSession(configuration: sessionConfiguration ?? .ephemeral)
                defer { session.invalidateAndCancel() }
                let start = ProcessInfo.processInfo.systemUptime
                let point = try await endpoint.locateGitHubLogo(png: sample.png, session: session, fast: fast)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                try Task.checkCancellation()
                let result = try sample.compare(normalized: point, model: model, requestMS: elapsed)
                self?.comparison = result
                let coordinates = String(format: "(%.0f, %.0f) px · %.0f px from center · %.0f ms round trip",
                                         result.point.x, result.point.y, result.errorPixels, elapsed)
                request.finish(result.hit ? "Logo matched" : "Logo missed", coordinates)
            } catch {
                guard !Task.isCancelled else { return }
                let problem = (error as? ObservationError)?.errorDescription ?? (error as? CommandProblem)?.errorDescription
                let message = problem ?? "Couldn’t prepare the public GitHub comparison."
                self?.feedback = (false, message)
                request.finish("GitHub comparison failed", message, success: false)
            }
            self?.activity = nil
            self?.running = false
            self?.task = nil
        }
    }

    func start(baseURL: String, model: String, key: String) {
        runTest(baseURL: baseURL, model: model, key: key, status: "Checking video input…") { endpoint, session, request in
            let pattern = VideoPattern()
            let clip = try await VideoObserver.syntheticClip(pattern)
            try Task.checkCancellation()
            request.update("Testing color order", "3 s MP4 · 4 FPS · \(clip.count) bytes\n\(VideoPattern.question)")
            let start = ProcessInfo.processInfo.systemUptime
            let reply = try await endpoint.observe(mp4: clip, prompt: VideoPattern.question, session: session)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let result = pattern.assess(reply)
            return (result.matches, result.message + String(format: "  ·  %.2f s round trip", elapsed))
        }
    }

    func testReplay(baseURL: String, model: String, key: String) {
        runTest(baseURL: baseURL, model: model, key: key, status: "Preparing replays…") { [weak self] endpoint, session, request in
            let results = try await ReplayChallenge.run(endpoint: endpoint, session: session) { index in
                guard !Task.isCancelled else { return }
                self?.progress = "Checking warning order in clip \(index) of 2…"
                request.update("Testing replay \(index) of 2", ReplayChallenge.prompt)
            }
            let report = zip(["A", "B"], results).map { name, score in
                let time = String(format: "%.2f s", score.seconds)
                return "\(name) \(score.correct ? "matched" : "missed") in \(time)"
            }
            return (results.allSatisfy(\.correct), "Warning order  ·  " + report.joined(separator: "  ·  "))
        }
    }

    private func runTest(baseURL: String, model: String, key: String, status: String,
                         operation: @escaping @MainActor (VideoEndpoint, URLSession, ModelActivity) async throws -> (Bool, String)) {
        reset(clearModels: false)
        progress = status
        running = true
        let request = ModelActivity(log: log, title: status, baseURL: baseURL, model: model, key: key)
        activity = request
        task = Task { [weak self, sessionConfiguration] in
            do {
                try Task.checkCancellation()
                let endpoint = try VideoEndpoint(baseURL: baseURL, model: model, apiKey: key)
                let session = URLSession(configuration: sessionConfiguration ?? .ephemeral)
                defer { session.invalidateAndCancel() }
                let result = try await operation(endpoint, session, request)
                try Task.checkCancellation()
                self?.feedback = result
                request.finish(result.0 ? "Video test passed" : "Video test missed", result.1)
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? ObservationError)?.errorDescription ?? "Couldn’t complete the video test."
                self?.feedback = (false, message)
                request.finish("Video test failed", message, success: false)
            }
            self?.activity = nil
            self?.running = false
            self?.task = nil
        }
    }
}
#endif
