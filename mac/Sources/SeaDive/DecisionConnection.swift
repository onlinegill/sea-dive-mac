import Foundation

enum DecisionService: String, Codable, CaseIterable, Sendable {
    case laya, shared, separate, typeSafe

    static let layaDefaultBaseURL = "http://127.0.0.1:8000"
    static let layaDefaultModel = "convaiinnovations/laya"
    static let layaModelPresets: [(label: String, id: String)] = [
        ("Auto", "convaiinnovations/laya"),
        ("English", "english"),
        ("Multilingual", "multilingual"),
        ("Typed", "typed-decisions")
    ]

    var label: String {
        switch self {
        case .laya: "Laya (addon)"
        case .shared: "Use task server"
        case .separate: "Separate gateway"
        case .typeSafe: "TypeSafe Jev"
        }
    }

    var shortName: String {
        switch self {
        case .laya: "Laya"
        case .typeSafe: "Jev"
        case .shared, .separate: "Decision"
        }
    }

    var defaultID: String {
        switch self {
        case .laya: Self.layaDefaultModel
        case .typeSafe: "jev-latest"
        case .shared, .separate: Self.layaDefaultModel
        }
    }

    var usesSystemOneProtocol: Bool {
        self == .laya || self == .typeSafe
    }
}

extension DecisionSettings {
    var source: DecisionService { service ?? .laya }

    var keyScope: String? {
        guard source != .shared, let url = try? endpoint(sharedBase: "") else { return nil }
        let prefix = source == .laya ? "Laya · " : "Jev · "
        return prefix + url.absoluteString
    }

    func endpoint(sharedBase: String) throws -> URL {
        if source == .typeSafe { return URL(string: "https://api.typesafe.ai/v1/systemone")! }
        if source == .laya {
            let raw = (gateway ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let base = raw.isEmpty ? DecisionService.layaDefaultBaseURL : raw
            guard VideoEndpoint.permitsKey(base), var url = URL(string: base, encodingInvalidCharacters: false),
                  let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = url.host, !host.isEmpty else {
                throw ObservationError("Enter a local Laya URL (e.g. http://127.0.0.1:8000) or an HTTPS Laya server URL.")
            }
            if url.path.hasSuffix("/v1/systemone") {
                return url
            }
            if url.path.hasSuffix("/systemone") {
                return url
            }
            if url.path.hasSuffix("/v1") {
                url.appendPathComponent("systemone")
                return url
            }
            url.appendPathComponent("v1")
            url.appendPathComponent("systemone")
            return url
        }
        let base = source == .shared ? sharedBase : gateway ?? ""
        guard let scope = VideoEndpoint.scope(base), var url = URL(string: scope),
              source == .shared || VideoEndpoint.permitsKey(base) else {
            throw ObservationError("Enter an HTTPS gateway base URL or a loopback address.")
        }
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        if url.lastPathComponent == "decisions" { url.deleteLastPathComponent() }
        url.appendPathComponent("decisions")
        return url
    }

    /// Migrates legacy unconfigured Jev defaults to the Laya addon default.
    func migratingLegacyDefault() -> Self {
        if service == nil && model == "typesafe/jev-latest" && (gateway ?? "").isEmpty {
            return DecisionSettings(
                enabled: enabled ?? true,
                model: DecisionService.layaDefaultModel,
                service: .laya,
                gateway: DecisionService.layaDefaultBaseURL
            )
        }
        return self
    }

    static func initial(for provider: ModelProvider) -> Self {
        DecisionSettings(
            enabled: true,
            model: DecisionService.layaDefaultModel,
            service: .laya,
            gateway: DecisionService.layaDefaultBaseURL
        )
    }
}

/// Only categorical observations reach this service. There is deliberately
/// no parameter for task text, OCR, window titles, images or account tokens.
struct DecisionConnection: Sendable {
    let model: String
    let source: DecisionService
    let endpointURL: URL
    private let request: URLRequest

    init(settings: DecisionSettings, provider: ModelProvider, baseURL: String, planner: String,
         sharedKey: String, separateKey: String, timeout: TimeInterval? = nil) throws {
        guard let model = settings.modelID(for: planner) else {
            throw ObservationError("Enable a decision model and enter its model ID.")
        }
        let source = settings.source
        guard source != .shared || (provider.customServer && provider.accepts(baseURL)) else {
            throw ObservationError("Select Laya, TypeSafe, or a separate decision gateway with this provider.")
        }
        let url = try settings.endpoint(sharedBase: baseURL)
        let key = (source == .shared ? sharedKey : separateKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard source != .typeSafe || !key.isEmpty else {
            throw ObservationError("Enter a TypeSafe API key for Jev.")
        }
        let keys = [sharedKey, separateKey].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !keys.contains(where: { !$0.isEmpty && (model.contains($0) || url.absoluteString.contains($0)) }),
              key.isEmpty || (VideoEndpoint.permitsKey(url.absoluteString) &&
                key.rangeOfCharacter(from: .controlCharacters) == nil) else {
            throw ObservationError("Check the decision URL and API key. Remote keys require HTTPS.")
        }
        let effectiveTimeout = timeout ?? (source == .laya ? 15 : 4)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: effectiveTimeout)
        request.httpShouldHandleCookies = false
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        self.request = request
        self.model = model
        self.source = source
        self.endpointURL = url
    }

    func route(_ evidence: RecoveryEvidence, session: URLSession) async throws -> RecoveryRoute {
        var request = request
        let state = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        let instructions = """
        Choose the next recovery strategy for a Mac assistant. For a blocked or retried action choose replan.
        For a missing window choose wait. For no menu items or unchanged controls choose inspect to gather evidence.
        """
        let body: [String: Any]
        if source.usesSystemOneProtocol {
            let criteria = ["wait": "Allow a new window time to appear.",
                            "inspect": "Look for more evidence on an unchanged screen or in a menu.",
                            "replan": "Try another approach after a blocked or retried action."]
            let question: [String: Any] = ["type": "choice", "instructions": instructions, "criteria": criteria]
            body = ["model": model, "state": state, "questions": ["next": question]]
        } else {
            let question: [String: Any] = ["name": "next", "type": "choice", "instructions": instructions,
                                           "choices": RecoveryRoute.allCases.map { ["value": $0.rawValue] }]
            body = ["model": model, "questions": [question],
                    "input": [["type": "message", "role": "user", "content": [["type": "input_text", "text": state]]]]]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: NoModelRedirects()) }
        catch {
            try Task.checkCancellation()
            let detail = (error as NSError).localizedDescription
            if (error as? URLError)?.code == .timedOut {
                if source == .laya {
                    throw ObservationError("Laya timed out while downloading or loading the model checkpoint (first request can take 1–2 minutes). Try Test decision again once it finishes loading.")
                }
                throw ObservationError("Decision server timed out.")
            }
            if source == .laya {
                throw ObservationError("Couldn’t reach Laya at \(endpointURL.absoluteString) (\(detail)). Start the Laya addon in Live tuning or run `laya-serve`.")
            }
            throw ObservationError("Couldn’t reach the decision server (\(detail)).")
        }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw ObservationError("No HTTP response.") }
        guard response.statusCode == 200 else {
            let bodySnippet = String(decoding: data.prefix(180), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = bodySnippet.isEmpty ? "" : " (\(bodySnippet))"
            throw ObservationError("Decision service returned HTTP \(response.statusCode)\(suffix). Check the endpoint, model and key.")
        }
        return try Self.decodeRoute(from: data, source: source)
    }

    static func decodeRoute(from data: Data, source: DecisionService) throws -> RecoveryRoute {
        struct Answer: Decodable {
            let choice: RecoveryRoute
            let abstain: Bool?
            let route: String?
        }
        struct Direct: Decodable { let answers: [String: Answer] }
        struct Gateway: Decodable { let answers: [Answer] }
        if source.usesSystemOneProtocol {
            if let result = try? JSONDecoder().decode(Direct.self, from: data),
               let answer = result.answers["next"] {
                // Respect Laya's calibrated abstention: gather more evidence rather than guessing.
                if answer.abstain == true { return .inspect }
                return answer.choice
            }
        } else if let answers = try? JSONDecoder().decode(Gateway.self, from: data).answers,
                  answers.count == 1 {
            return answers[0].choice
        }
        throw ObservationError("The service returned no usable decision.")
    }
}
