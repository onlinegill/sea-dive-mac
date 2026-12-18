import Foundation

/// Messages sent to the direct providers are text and individual stills.
enum ProviderPart: Sendable {
    case text(String)
    case image(type: String, base64: String)

    init(_ part: [String: Any]) throws {
        if part["type"] as? String == "text", let text = part["text"] as? String {
            self = .text(text)
            return
        }
        guard part["type"] as? String == "image_url", let image = part["image_url"] as? [String: String],
              let url = image["url"], let type = ["image/png", "image/jpeg"].first(where: {
                  url.hasPrefix("data:" + $0 + ";base64,")
              }), let value = url.split(separator: ",", maxSplits: 1).last, !value.isEmpty else {
            throw ObservationError("Only text and window images are supported by this connection.")
        }
        self = .image(type: type, base64: String(value))
    }

    var responseContent: [String: Any] {
        switch self {
        case .text(let value): return ["type": "input_text", "text": value]
        case .image(let type, let value):
            return ["type": "input_image", "image_url": "data:" + type + ";base64," + value]
        }
    }

    var claudeContent: [String: Any] {
        switch self {
        case .text(let value): return ["type": "text", "text": value]
        case .image(let type, let value):
            return ["type": "image", "source": ["type": "base64", "media_type": type, "data": value]]
        }
    }
}

struct ClaudeMessage: Decodable {
    struct Block: Decodable {
        let type: String
        let text: String?
    }
    let content: [Block]
    let stop_reason: String?

    var text: String? {
        guard stop_reason == "end_turn" else { return nil }
        return content.filter { $0.type == "text" }.compactMap(\.text).joined()
    }

    static func authenticate(_ request: inout URLRequest, key: String) {
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    }
}
