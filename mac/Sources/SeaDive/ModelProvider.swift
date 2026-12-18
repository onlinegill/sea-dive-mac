import Foundation

enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case compatible, chatGPT, openAI, anthropic

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let saved = try container.decode(String.self)
        // The former local-server preset used the same transport and key scope.
        if saved == "local" { self = .compatible; return }
        guard let value = Self(rawValue: saved) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown model provider")
        }
        self = value
    }

    var title: String {
        switch self {
        case .compatible: "OpenAI-compatible"
        case .chatGPT: "ChatGPT plan"
        case .openAI: "OpenAI API key"
        case .anthropic: "Anthropic API key"
        }
    }

    var baseURL: String {
        switch self {
        case .compatible: "http://127.0.0.1:8000/v1"
        case .chatGPT, .openAI: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        }
    }

    var suggestedModel: String {
        switch self {
        case .compatible: "Qwen/Qwen4-35B-A3B"
        case .chatGPT: ""
        case .openAI: "gpt-6-luna"
        case .anthropic: "claude-haiku-5-5"
        }
    }

    var help: String {
        switch self {
        case .compatible: "Enter a localhost or trusted HTTPS base URL and the model ID your server provides. Choose a vision model for screenshots."
        case .chatGPT: "Connect an eligible account. Task requests can use your ChatGPT plan and credits."
        case .openAI: "Try GPT-6 Luna for small, frequent steps. The OpenAI API is billed separately from ChatGPT."
        case .anthropic: "Try Claude Haiku 5.5 for fast visual tasks. Use an Anthropic Console API key. API charges apply."
        }
    }

    var customServer: Bool { self == .compatible }
    var supportsSpeech: Bool { customServer || self == .openAI }

    func accepts(_ address: String) -> Bool {
        switch self {
        case .compatible: return VideoEndpoint.scope(address) != nil
        default: return address == baseURL
        }
    }
}

struct ModelProfile: Codable {
    var baseURL: String
    var model: String
    var decisions: DecisionSettings?
    var fastPlanning: Bool?
}

/// Never redirect a request that may carry API keys, tokens, task content or images.
final class NoModelRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
