#if os(macOS)
import XCTest
@testable import SeaDive

final class ConnectionStoreTests: XCTestCase {
    private final class Keys: EndpointKeys {
        var values = [String: String]()
        func read(_ endpoint: String) throws -> String { values[endpoint] ?? "" }
        func save(_ value: String, for endpoint: String) throws { values[endpoint] = value.isEmpty ? nil : value }
    }

    @MainActor func testDecisionSettingsKeepOlderConnectionsAndAllowCustomIDs() throws {
        let domain = "SeaDive.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConnectionStore(defaults: defaults, keys: Keys())
        store.save(ModelSettings(baseURL: "https://models.invalid/v1", model: "example-planner", prompt: "",
                                 includeDetail: false, tuning: Tuning()))
        let session = LiveSession(store: store)
        XCTAssertEqual(session.decisions.modelID(for: session.model), DecisionService.layaDefaultModel)
        XCTAssertEqual(session.decisions.model, DecisionService.layaDefaultModel)
        XCTAssertEqual(session.decisions.source, .laya)
        XCTAssertEqual(session.decisions.modelID(for: "unrelated"), DecisionService.layaDefaultModel)
        session.decisions.enabled = true
        session.decisions.model = "  my-decision  "
        session.model = "other"
        let restored = LiveSession(store: store)
        XCTAssertEqual(restored.decisions.modelID(for: restored.model), "my-decision")
        restored.decisions.enabled = false
        XCTAssertNil(LiveSession(store: store).decisions.modelID(for: "example-planner"))
    }

    @MainActor func testRelaunchScopeAndForget() async throws {
        let domain = "SeaDive.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let keys = Keys()
        let store = ConnectionStore(defaults: defaults, keys: keys)
        let first = LiveSession(store: store)
        first.baseURL = "https://llm.invalid/v1"
        first.model = "example-planner"
        first.includeDetail = true
        first.tuning.modelFPS = 5
        first.prompt = "Check progress"
        first.editKey("unit-test-secret")
        first.flushKey()
        let second = LiveSession(store: store)
        XCTAssertEqual(second.apiKey, "unit-test-secret")
        XCTAssertEqual(second.model, first.model)
        XCTAssertEqual(second.baseURL, first.baseURL)
        XCTAssertEqual(second.tuning.modelFPS, 5)
        XCTAssertTrue(second.includeDetail)
        XCTAssertFalse(second.observing)
        XCTAssertEqual(second.prompt, first.prompt)
        XCTAssertFalse(String(decoding: defaults.data(forKey: "modelConnection.v1")!, as: UTF8.self).contains("unit-test-secret"))
        second.editKey("replacement")
        second.baseURL = "http://llm.invalid/v1"
        XCTAssertEqual(second.apiKey, "")
        second.baseURL = "https://other.invalid/v1"
        XCTAssertEqual(second.apiKey, "")
        second.baseURL = "https://llm.invalid/proxy/v1"
        XCTAssertEqual(second.apiKey, "")
        second.baseURL = first.baseURL
        XCTAssertEqual(second.apiKey, "replacement")
        second.editKey("")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(LiveSession(store: store).apiKey, "")
        XCTAssertTrue(keys.values.isEmpty)
        second.baseURL = "https://name:password@invalid.test/v1"
        XCTAssertEqual(store.load()?.baseURL, first.baseURL)
    }

    func testRealKeychainRoundTrip() throws {
        guard ProcessInfo.processInfo.environment["SEA_DIVE_TEST_KEYCHAIN"] == "1" else {
            throw XCTSkip("Opt in to a disposable Keychain item.")
        }
        let service = "SeaDive.tests." + UUID().uuidString
        let keys = KeychainKeys(service: service)
        let scope = "https://fixture.invalid/v1/chat/completions"
        defer { try? keys.save("", for: scope) }
        let advisor = try XCTUnwrap(DecisionSettings(enabled: true, service: .separate,
                                                    gateway: "https://fixture.invalid/v1").keyScope)
        defer { try? keys.save("", for: advisor) }
        let decision = UUID().uuidString
        try keys.save(decision, for: advisor)
        let value = UUID().uuidString
        try keys.save(value, for: scope)
        XCTAssertTrue(try KeychainKeys(service: service).read(scope) == value)
        try keys.save("changed", for: scope)
        XCTAssertTrue(try keys.read(scope) == "changed")
        try keys.save("", for: scope)
        XCTAssertTrue(try keys.read(scope).isEmpty)
        XCTAssertTrue(try KeychainKeys(service: service).read(advisor) == decision)
        try keys.save("", for: advisor)
        XCTAssertTrue(try keys.read(advisor).isEmpty)
    }
}
#endif
