import Foundation

/// Keeps plan credentials out of ordinary API key, speech and video paths.
/// The selected registration and model are fixed for one task.
struct ChatGPTPlan: Sendable {
    let modelID: String
    let access: @Sendable () async throws -> String

    static func problem(_ code: Int) -> ObservationError {
        switch code {
        case 401: ObservationError("The ChatGPT session expired. Sign in again in Live tuning.")
        case 403: ObservationError("This ChatGPT account doesn’t have access to that model or plan feature.")
        case 429: ObservationError("ChatGPT usage limit reached. Open Manage usage in Live tuning or try again later.")
        default: ObservationError("ChatGPT couldn’t complete the request (HTTP \(code)).")
        }
    }

    func complete(model: String, instructions: String, parts: [ProviderPart], session: URLSession) async throws -> String {
        try Task.checkCancellation()
        guard model == modelID else { throw ObservationError("Select a current ChatGPT model.") }
        let token = try await access()
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: ChatGPTAuthorization.resource + "/responses")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
        request.httpShouldHandleCookies = false
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let user: [String: Any] = ["role": "user", "content": parts.map(\.responseContent)]
        var body: [String: Any] = ["input": [user], "model": model, "store": false, "stream": true]
        if !instructions.isEmpty { body["instructions"] = instructions }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: NoModelRedirects())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard http.statusCode == 200 else { throw Self.problem(http.statusCode) }
            var stream = ChatGPTStream()
            for try await line in bytes.lines {
                try Task.checkCancellation()
                if let text = try stream.read(line) {
                    guard !text.contains(token), !text.contains("base64,") else {
                        throw ObservationError("Private content excluded from the ChatGPT reply.")
                    }
                    return text
                }
            }
        } catch let error as ObservationError { throw error }
        catch { try Task.checkCancellation() }
        throw ObservationError("The ChatGPT stream ended early. No action was taken.")
    }
}

/// Never expose a partial action to the desktop executor. A completed event
/// carries the authoritative message. Some streams also include the text deltas.
struct ChatGPTStream {
    private var deltas = ""
    private var final = ""
    private var bytes = 0
    private var complete = false

    mutating func read(_ line: String) throws -> String? {
        let invalid = ObservationError("ChatGPT didn’t return a complete text reply. No action was taken.")
        bytes += line.utf8.count
        guard !complete, bytes <= 8_388_608 else { throw invalid }
        guard line.hasPrefix("data:") else { return nil }
        let raw = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let event = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              let type = event["type"] as? String else { throw invalid }
        switch type {
        case "response.output_text.delta":
            guard let piece = event["delta"] as? String else { throw invalid }
            deltas += piece
        case "response.output_text.done":
            guard let text = event["text"] as? String, final.isEmpty else { throw invalid }
            final = text
        case "response.failed", "response.incomplete", "error", "response.cancelled",
             "response.refusal.delta", "response.refusal.done":
            throw invalid
        case "response.completed":
            complete = true
            guard let response = event["response"] as? [String: Any],
                  response["status"] as? String == "completed" else { throw invalid }
            var answer = final.isEmpty ? deltas : final
            if let output = response["output"] as? [[String: Any]] {
                let messages = output.filter { $0["type"] as? String == "message" }
                guard messages.count == 1, messages[0]["role"] as? String == "assistant",
                      let content = messages[0]["content"] as? [[String: Any]], !content.isEmpty,
                      content.allSatisfy({ $0["type"] as? String == "output_text" && $0["text"] is String }) else {
                    throw invalid
                }
                answer = content.compactMap { $0["text"] as? String }.joined()
            }
            guard (deltas.isEmpty || answer == deltas), (final.isEmpty || answer == final),
                  answer.utf8.count <= 131072 else { throw invalid }
            let result = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty else { throw invalid }
            return result
        default: break
        }
        return nil
    }
}
