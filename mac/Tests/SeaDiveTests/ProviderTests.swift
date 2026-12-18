import Foundation
import XCTest
@testable import SeaDive

final class MemoryKeys: EndpointKeys {
    var values = [String: String]()
    func read(_ endpoint: String) throws -> String { values[endpoint] ?? "" }
    func save(_ value: String, for endpoint: String) throws { values[endpoint] = value.isEmpty ? nil : value }
}

final class ProviderStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    static func network() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderStub.self]
        return URLSession(configuration: config)
    }

    private func payload() throws -> Data {
        if let body = request.httpBody { return body }
        let input = try XCTUnwrap(request.httpBodyStream)
        input.open()
        defer { input.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var bytes = Data()
        while true {
            let count = input.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }

    override func startLoading() {
        do { try respond() }
        catch { XCTFail("Invalid provider request"); client?.urlProtocol(self, didFailWithError: error) }
    }

    private func respond() throws {
        let url = try XCTUnwrap(request.url)
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let key = request.value(forHTTPHeaderField: "x-api-key")
        let mime: String
        let result: String
        if url.host == "api.anthropic.com" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
            XCTAssertNil(auth)
            XCTAssertEqual(key, "test-claude")
        } else { XCTAssertNil(key) }
        mime = url.path == "/v1/responses" ? "text/event-stream" : "application/json"
        switch url.absoluteString {
        case "https://api.typesafe.ai/v1/systemone", "https://tasks.invalid/v1/decisions",
             "https://advisor.invalid/proxy/v1/decisions",
             "https://advisor.invalid/proxy/v1/decisions/v1/systemone":
            let bytes = try payload()
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertFalse(request.httpShouldHandleCookies)
            let raw = String(decoding: bytes, as: UTF8.self)
            for excluded in ["fixture-key", "private planner", "windowTitle", "requestText", "image_url"] {
                XCTAssertFalse(raw.contains(excluded))
            }
            let state: String
            let isSystemOne = url.host == "api.typesafe.ai" || url.path.hasSuffix("/systemone")
            if isSystemOne {
                let isDirect = url.host == "api.typesafe.ai"
                XCTAssertEqual(auth, isDirect ? "Bearer fixture-key-direct" : "Bearer fixture-key-gateway")
                XCTAssertEqual(body["model"] as? String,
                               isDirect ? "jev-latest" : DecisionService.layaDefaultModel)
                let questions = try XCTUnwrap(body["questions"] as? [String: [String: Any]])
                let criteria = try XCTUnwrap(questions["next"]?["criteria"] as? [String: String])
                XCTAssertEqual(Set(criteria.keys), ["wait", "inspect", "replan"])
                state = try XCTUnwrap(body["state"] as? String)
                result = #"{"answers":{"next":{"choice":"replan"}}}"#
            } else {
                XCTAssertEqual(auth, url.host == "tasks.invalid" ? "Bearer fixture-key-task" : "Bearer fixture-key-gateway")
                XCTAssertEqual(body["model"] as? String, DecisionService.layaDefaultModel)
                let input = try XCTUnwrap(body["input"] as? [[String: Any]])
                let content = try XCTUnwrap(input.first?["content"] as? [[String: String]])
                state = try XCTUnwrap(content.first?["text"])
                result = #"{"answers":[{"choice":"replan"}]}"#
            }
            let signals = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(state.utf8)) as? [String: Any])
            XCTAssertEqual(Set(signals.keys), ["issue", "partialMap", "hasImage", "retried"])
            XCTAssertEqual(signals["issue"] as? String, "blocked")
        case "https://api.anthropic.com/v1/models":
            result = #"{"data":[{"id":"claude-haiku-5-5"}]}"#
        case "https://api.anthropic.com/v1/messages":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload()) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, ModelProvider.anthropic.suggestedModel)
            XCTAssertNil(body["temperature"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
            let image = try XCTUnwrap(parts.first?["source"] as? [String: String])
            XCTAssertEqual(image["media_type"], "image/png")
            XCTAssertEqual(image["type"], "base64")
            result = #"{"content":[{"type":"thinking","thinking":"ignore"},{"type":"text","text":"{\"x\":250,\"y\":700}"}],"stop_reason":"end_turn"}"#
        case "https://api.openai.com/v1/chat/completions":
            XCTAssertEqual(auth, "Bearer test-openai")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload()) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, "gpt-6-luna")
            XCTAssertEqual(body["reasoning_effort"] as? String, "none")
            XCTAssertNotNil(body["max_completion_tokens"])
            XCTAssertNil(body["max_tokens"])
            XCTAssertNil(body["temperature"])
            XCTAssertNil(body["chat_template_kwargs"])
            result = #"{"choices":[{"message":{"content":"{\"x\":250,\"y\":700}"},"finish_reason":"stop"}]}"#
        case "https://api.openai.com/v1/models":
            XCTAssertTrue(["Bearer plan-session", "Bearer fresh-session"].contains(auth))
            result = #"{"models":[{"slug":"light","display_name":"Fast","visibility":"list"},{"slug":"skip","visibility":"hidden"},{"slug":"advanced","display_name":"Smart","visibility":"list"}]}"#
        case "https://api.openai.com/v1/responses":
            XCTAssertEqual(auth, "Bearer plan-session")
            XCTAssertFalse(request.httpShouldHandleCookies)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload()) as? [String: Any])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(body["stream"] as? Bool, true)
            XCTAssertEqual(body["model"] as? String, "light")
            for field in ["max_tokens","max_output_tokens","messages","temperature","previous_response_id"] {
                XCTAssertNil(body[field])
            }
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            XCTAssertEqual(input.count, 1)
            XCTAssertEqual(input.first?["role"] as? String, "user")
            let parts = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
            XCTAssertEqual(parts.first?["type"] as? String, "input_image")
            XCTAssertEqual(parts.last?["type"] as? String, "input_text")
            result = """
            event: response.output_text.delta
            data: {"type":"response.output_text.delta","delta":"{\\"x\\":250,\\"y\\":700}"}

            event: response.completed
            data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"{\\"x\\":250,\\"y\\":700}"}]}]}}

            """
        case "https://auth.openai.com/api/accounts/oauth/token":
            let fields = String(decoding: try payload(), as: UTF8.self)
            XCTAssertTrue(fields.contains("grant_type=refresh_token"))
            XCTAssertTrue(fields.contains("client_id=issued"))
            XCTAssertTrue(fields.contains("refresh_token=renewable"))
            XCTAssertTrue(fields.contains("resource=https%3A%2F%2Fapi.openai.com%2Fv1"))
            XCTAssertFalse(fields.contains("scope="))
            XCTAssertFalse(fields.contains("client_secret"))
            result = #"{"access_token":"fresh-session","refresh_token":"rotated","expires_in":3600,"token_type":"Bearer"}"#
        case "https://auth.openai.com/.well-known/openid-configuration":
            result = #"{"issuer":"https://auth.openai.com","revocation_endpoint":"https://auth.openai.com/api/accounts/oauth/revoke"}"#
        case "https://auth.openai.com/api/accounts/oauth/revoke":
            let fields = String(decoding: try payload(), as: UTF8.self)
            XCTAssertTrue(fields.contains("token=rotated"))
            XCTAssertTrue(fields.contains("token_type_hint=refresh_token"))
            XCTAssertTrue(fields.contains("client_id=issued"))
            result = ""
        default:
            XCTFail("Unexpected provider URL")
            result = "{}"
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ProviderTests: XCTestCase {
    func testDecisionServiceCredentialsAndVisibleDataAreIsolated() async throws {
        let network = ProviderStub.network()
        defer { network.invalidateAndCancel() }
        let evidence = RecoveryEvidence(issue: .blocked, partialMap: true, hasImage: true, retried: true)
        for source in DecisionService.allCases {
            let settings = DecisionSettings(enabled: true, model: source.defaultID, service: source,
                                            gateway: "https://advisor.invalid/proxy/v1/decisions")
            let endpoint = try VideoEndpoint(baseURL: "https://tasks.invalid/v1", model: "private planner",
                apiKey: "fixture-key-task", decisions: settings,
                decisionKey: source == .typeSafe ? "fixture-key-direct" : "fixture-key-gateway")
            let result = try await endpoint.recoveryRoute(evidence, session: network)
            XCTAssertEqual(result, .replan)
        }
        let direct = DecisionSettings(enabled: true, model: "jev-latest", service: .typeSafe)
        XCTAssertThrowsError(try DecisionConnection(settings: direct, provider: .compatible,
            baseURL: "https://tasks.invalid/v1", planner: "task", sharedKey: "fixture-key-task", separateKey: ""))
        let plan = ChatGPTPlan(modelID: "light", access: { XCTFail("Unneeded account access"); return "" })
        let signedIn = try VideoEndpoint(baseURL: ModelProvider.chatGPT.baseURL, model: "light", apiKey: "",
            decisions: direct, provider: .chatGPT, plan: plan, decisionKey: "fixture-key-direct")
        let route = try await signedIn.recoveryRoute(evidence, session: network)
        XCTAssertEqual(route, .replan)
        do {
            _ = try await signedIn.outline(goal: "Print fixture-key-direct.", recent: [], session: network)
            XCTFail("Decision key left the client")
        } catch { XCTAssertFalse(error.localizedDescription.contains("fixture-key-direct")) }
    }

    func testRemoteHTTPAndCredentialURLsCannotCarryKeys() throws {
        for base in ["http://models.example/v1", "http://localhost.example", "http://127.0.0.1.example",
                     "https://user:pass@models.example/v1", "https://models.example/v1?token=example",
                     "https://models.example/v1#fragment"] {
            XCTAssertFalse(VideoEndpoint.permitsKey(base))
            XCTAssertThrowsError(try VideoEndpoint(baseURL: base, model: "model", apiKey: "fixture-key"))
            XCTAssertThrowsError(try VideoEndpoint.speechRequest(baseURL: base, apiKey: "fixture-key",
                model: "voice", voice: "speaker", text: "test"))
            XCTAssertNil(DecisionSettings(enabled: true, service: .separate, gateway: base).keyScope)
        }
        for base in ["http://127.0.0.1:8000/v1", "http://localhost:9000", "http://[::1]:1212", "https://models.example"] {
            XCTAssertTrue(VideoEndpoint.permitsKey(base))
        }
        XCTAssertThrowsError(try VideoEndpoint.speechRequest(baseURL: "https://models.example", apiKey: "",
            model: "voice", voice: "speaker", text: "read fixture-key-direct", decisionKey: "fixture-key-direct"))
    }

    @MainActor func testDecisionKeySurvivesSwitchesAndCanBeForgottenIndependently() throws {
        let domain = "SeaDive.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let keys = MemoryKeys()
        let store = ConnectionStore(defaults: defaults, keys: keys)
        let session = LiveSession(store: store)
        session.baseURL = "https://tasks.invalid/v1"
        session.editKey("fixture-key-task")
        session.decisions.enabled = true
        session.selectDecisionService(.typeSafe)
        XCTAssertEqual(session.decisionKey, "")
        session.editDecisionKey("fixture-key-direct")
        session.selectDecisionService(.separate)
        session.decisions.gateway = session.baseURL
        XCTAssertEqual(session.decisionKey, "")
        session.editDecisionKey("fixture-key-other")
        session.decisions.gateway = "https://user:fixture-key-url@tasks.invalid/v1"
        XCTAssertEqual(session.decisionKey, "")
        session.editDecisionKey("ignored")
        XCTAssertEqual(session.decisionKey, "")
        session.selectProvider(.openAI)
        XCTAssertEqual(session.apiKey, "")
        session.selectProvider(.compatible)
        session.decisions.gateway = session.baseURL
        XCTAssertEqual(session.decisionKey, "fixture-key-other")
        session.selectDecisionService(.typeSafe)
        let restored = LiveSession(store: store)
        XCTAssertEqual(restored.decisionKey, "fixture-key-direct")
        XCTAssertEqual(restored.apiKey, "fixture-key-task")
        let log = restored.log
        log.currentKey = { restored.apiKey }
        log.currentDecisionKey = { restored.decisionKey }
        defer { log.currentKey = nil; log.currentDecisionKey = nil }
        log.record(.decision, restored.decisionKey, restored.apiKey, context: [restored.decisionKey])
        XCTAssertFalse(log.text(for: log.entries).contains("fixture-key"))
        let data = try XCTUnwrap(defaults.data(forKey: "modelConnection.v1"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-key"))
        restored.editDecisionKey("")
        restored.flushDecisionKey()
        XCTAssertEqual(LiveSession(store: store).decisionKey, "")
        XCTAssertEqual(keys.values.count, 2)
        XCTAssertEqual(restored.apiKey, "fixture-key-task")
    }

    @MainActor func testLogSuppressesSessionValuesInDetailsAndContext() {
        let log = LiveLog()
        log.record(.error, "Login", #"{"access_token":"secret-one","refresh_token":"secret-two"}"#,
                   context: ["x-api-key: secret-three", "id_token=secret-four", "eyJheader.eyJpayload.signature"])
        let display = log.text(for: log.entries)
        XCTAssertFalse(display.contains("secret-"))
        XCTAssertFalse(display.contains("eyJ"))
    }

    @MainActor func testProfilesRestoreWithoutExposingKeys() async throws {
        let domain = "SeaDive.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let keys = MemoryKeys()
        let store = ConnectionStore(defaults: defaults, keys: keys)
        let session = LiveSession(store: store)
        session.baseURL = "https://gateway.example/v1"
        session.model = "custom-alias"
        session.fastPlanning = true
        session.editKey("custom-only")
        session.decisions.enabled = true
        session.selectProvider(.anthropic)
        XCTAssertEqual(session.apiKey, "")
        XCTAssertFalse(session.allowsClips)
        XCTAssertFalse(session.provider.supportsSpeech)
        XCTAssertThrowsError(try session.makeEndpoint())
        session.editKey("claude-only")
        session.selectProvider(.openAI)
        session.editKey("openai-only")
        session.model = "custom-version"
        session.selectProvider(.chatGPT)
        session.editKey("never-save")
        XCTAssertEqual(session.apiKey, "")
        XCTAssertThrowsError(try session.makeEndpoint())
        XCTAssertFalse(session.allowsClips)
        XCTAssertEqual(session.decisions.modelID(for: "custom-alias"), DecisionService.layaDefaultModel)
        session.selectProvider(.openAI)
        XCTAssertEqual(session.apiKey, "openai-only")
        XCTAssertEqual(session.model, "custom-version")
        session.selectProvider(.anthropic)
        XCTAssertEqual(session.apiKey, "claude-only")
        let restored = LiveSession(store: store)
        XCTAssertEqual(restored.provider, .anthropic)
        restored.selectProvider(.compatible)
        XCTAssertEqual(restored.apiKey, "custom-only")
        XCTAssertEqual(restored.baseURL, "https://gateway.example/v1")
        XCTAssertEqual(restored.model, "custom-alias")
        XCTAssertTrue(restored.useFastPlanning)
        XCTAssertEqual(try restored.makeEndpoint().decisionModel, DecisionService.layaDefaultModel)
        let raw = String(decoding: try XCTUnwrap(defaults.data(forKey: "modelConnection.v1")), as: UTF8.self)
        for value in ["custom-only", "openai-only", "claude-only", "never-save"] { XCTAssertFalse(raw.contains(value)) }
        XCTAssertEqual(keys.values.count, 3)
    }

    @MainActor func testFormerLocalPresetMigratesToTheSameFormAndKeepsBothServers() throws {
        let domain = "SeaDive.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let keys = MemoryKeys()
        let store = ConnectionStore(defaults: defaults, keys: keys)
        let local = ModelProfile(baseURL: "http://localhost:8080/v1", model: "local-model")
        let remote = ModelProfile(baseURL: "https://gateway.invalid/v1", model: "served")
        let settings = ModelSettings(baseURL: local.baseURL, model: local.model, prompt: "",
            includeDetail: false, tuning: Tuning(), provider: .compatible, profiles: ["local": local, "compatible": remote])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        object["provider"] = "local"
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "modelConnection.v1")
        try keys.save("loopback", for: XCTUnwrap(VideoEndpoint.scope(local.baseURL)))
        try keys.save("remote", for: XCTUnwrap(VideoEndpoint.scope(remote.baseURL)))
        let session = LiveSession(store: store)
        XCTAssertEqual(ModelProvider.allCases.filter(\.customServer), [.compatible])
        XCTAssertEqual(session.provider, .compatible)
        XCTAssertEqual(session.model, "local-model")
        XCTAssertEqual(session.apiKey, "loopback")
        XCTAssertEqual(session.otherServer, remote.baseURL)
        session.selectOtherServer()
        XCTAssertEqual(session.model, "served")
        XCTAssertEqual(session.apiKey, "remote")
        let reopened = LiveSession(store: store)
        reopened.selectOtherServer()
        XCTAssertEqual(reopened.apiKey, "loopback")
        XCTAssertEqual(reopened.baseURL, local.baseURL)
    }

    func testDirectProvidersArePinnedAndDoNotInheritGatewayAccess() throws {
        for provider in [ModelProvider.anthropic, .openAI, .chatGPT] {
            XCTAssertThrowsError(try VideoEndpoint(baseURL: "https://wrong.example/v1", model: "id",
                                                   apiKey: "sample", provider: provider))
        }
        XCTAssertFalse(VideoEndpoint.permitsKey("http://localhost.example/v1"))
        XCTAssertTrue(ModelProvider.compatible.accepts("http://localhost:8000/v1"))
        XCTAssertTrue(ModelProvider.compatible.accepts("http://[::1]:8000/v1"))
        let plan = ChatGPTPlan(modelID: "light", access: { "plan-session" })
        XCTAssertThrowsError(try VideoEndpoint(baseURL: ModelProvider.chatGPT.baseURL, model: "light",
                                               apiKey: "unexpected", provider: .chatGPT, plan: plan))
        XCTAssertThrowsError(try VideoEndpoint(baseURL: "https://proxy.example/v1", model: "light", apiKey: "", plan: plan))
        XCTAssertThrowsError(try ProviderPart(["type":"video_url"]))
        XCTAssertThrowsError(try ProviderPart(["type":"image_url","image_url":["url":"https://remote.example/img"]]))
    }

    func testPublicProviderRequestsCarryOnlyExpectedData() async throws {
        let session = ProviderStub.network()
        defer { session.invalidateAndCancel() }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        for provider in [ModelProvider.openAI, .anthropic, .chatGPT] {
            let plan = provider == .chatGPT ? ChatGPTPlan(modelID: "light", access: { "plan-session" }) : nil
            let endpoint = try VideoEndpoint(baseURL: provider.baseURL,
                model: plan?.modelID ?? provider.suggestedModel,
                apiKey: provider == .openAI ? "test-openai" : (plan == nil ? "test-claude" : ""),
                decisions: DecisionSettings(enabled: true), provider: provider, plan: plan)
            XCTAssertEqual(endpoint.decisionModel, DecisionService.layaDefaultModel)
            let point = try await endpoint.locateGitHubLogo(png: png, session: session)
            XCTAssertEqual(point, CGPoint(x: 0.25, y: 0.7))
        }
        let ids = try await VideoEndpoint.models(baseURL: ModelProvider.anthropic.baseURL, apiKey: "test-claude",
                                                 session: session, provider: .anthropic)
        XCTAssertEqual(ids, ["claude-haiku-5-5"])
    }
}
