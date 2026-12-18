import Foundation
import Security

struct ModelSettings: Codable {
    var baseURL: String
    var model: String
    var prompt: String
    var includeDetail: Bool
    var tuning: Tuning
    var decisions: DecisionSettings?
    var provider: ModelProvider?
    var profiles: [String: ModelProfile]?
    var fastPlanning: Bool?
}

/// Advisory recovery is optional and belongs to a single server profile.
struct DecisionSettings: Codable, Equatable, Sendable {
    var enabled: Bool? = true
    var model = DecisionService.layaDefaultModel
    var service: DecisionService? = .laya
    var gateway: String? = DecisionService.layaDefaultBaseURL

    enum CodingKeys: String, CodingKey { case enabled, model, service, gateway }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encodeIfPresent(enabled, forKey: .enabled)
        try box.encode(model, forKey: .model)
        try box.encodeIfPresent(service, forKey: .service)
        if let gateway, VideoEndpoint.scope(gateway) != nil && VideoEndpoint.permitsKey(gateway) {
            try box.encode(gateway, forKey: .gateway)
        }
    }

    func isEnabled(for planner: String) -> Bool {
        enabled == true && !planner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func modelID(for planner: String) -> String? {
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isEnabled(for: planner), !value.isEmpty, value.count <= 160,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }
}

protocol EndpointKeys {
    func read(_ endpoint: String) throws -> String
    func save(_ value: String, for endpoint: String) throws
}

struct KeychainKeys: EndpointKeys {
    static let namespace = Bundle.main.bundleIdentifier ?? "org.seadive.mac"
    var service = KeychainKeys.namespace + ".model"
    private func query(_ endpoint: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: endpoint]
    }

    func read(_ endpoint: String) throws -> String {
        var attributes = query(endpoint)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw ObservationError("Couldn’t read the API key from Keychain.")
        }
        return value
    }

    func save(_ value: String, for endpoint: String) throws {
        let match = query(endpoint)
        if value.isEmpty {
            let status = SecItemDelete(match as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw ObservationError("Couldn’t delete the saved key. Check Keychain access.")
            }
            return
        }
        let update: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(match as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = match
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            attributes[kSecAttrLabel as String] = "SeaDive · " + endpoint
            attributes[kSecValueData as String] = Data(value.utf8)
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ObservationError("Keychain couldn’t save the API key.") }
    }
}

struct ConnectionStore {
    let defaults: UserDefaults
    let keys: EndpointKeys
    private let preference = "modelConnection.v1"

    init(defaults: UserDefaults = .standard, keys: EndpointKeys = KeychainKeys()) {
        self.defaults = defaults
        self.keys = keys
    }

    func load() -> ModelSettings? {
        guard let data = defaults.data(forKey: preference),
              let saved = try? JSONDecoder().decode(ModelSettings.self, from: data),
              (saved.provider ?? .compatible).accepts(saved.baseURL),
              (5...60).contains(saved.tuning.captureFPS), (1...12).contains(saved.tuning.modelFPS),
              (1...8).contains(saved.tuning.window), (0.25...4).contains(saved.tuning.interval)
        else { return nil }
        return saved
    }

    func save(_ settings: ModelSettings) {
        guard (settings.provider ?? .compatible).accepts(settings.baseURL),
              let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: preference)
    }
}
