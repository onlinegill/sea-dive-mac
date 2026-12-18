import Foundation

/// Tools the app answers locally on this Mac. The model requests one with
/// {"action":"tool","id":null,"value":"..."} and reads the outcome on its next
/// turn. A tool call never touches the desktop and never needs Accessibility.
enum LocalTool: String, CaseIterable {
    case clock
    case recall
    case retain

    /// Prompt text shared by every planning request.
    static let instructions = """
    For live facts that you cannot know, use {"action":"tool","id":null,"value":"clock"} and read the
    TOOL result on your next turn. Add an IANA time zone when the user names a place, for example
    "clock America/Chicago". Never guess the current time or date. Available tools:
    clock [IANA time zone] → current local date and time
    recall <question> → Long-term memory search (use before personal/context answers)
    retain <fact> → save to long-term memory, only when the user said remember or approved saving
    """

    /// Checks the tool name without running anything, so an invalid request
    /// becomes a corrected plan instead of a dead end.
    static func validate(_ value: String) throws {
        let name = value.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard LocalTool(rawValue: name) != nil else {
            throw CommandProblem("Unknown local tool. Available: " + allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
    }

    static func run(_ value: String) throws -> String {
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first, let tool = LocalTool(rawValue: name) else {
            throw CommandProblem("Unknown local tool. Available: " + allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch tool {
        case .clock: return try clock(argument)
        case .recall, .retain:
            throw CommandProblem("Memory tools run asynchronously.")
        }
    }

    private static func clock(_ zone: String) throws -> String {
        let timeZone: TimeZone
        if zone.isEmpty {
            timeZone = .current
        } else if let named = TimeZone(identifier: zone) ?? TimeZone(abbreviation: zone.uppercased()) {
            timeZone = named
        } else {
            throw CommandProblem("Unknown time zone “\(zone)”. Use an IANA name such as America/Chicago.")
        }
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm:ss a zzzz (Z)"
        let minutes = timeZone.secondsFromGMT(for: now) / 60
        let utc = String(format: "UTC%@%02d:%02d", minutes < 0 ? "-" : "+", abs(minutes) / 60, abs(minutes) % 60)
        return formatter.string(from: now) + " · " + timeZone.identifier + " · " + utc
    }
}

extension LocalTool {
    /// Async entry: clock stays local, recall/retain call a user-configured
    /// memory MCP endpoint. Allowlist only: recall, retain, list_banks.
    /// Delete/clear/update tools are never exposed to the model.
    static func runAsync(_ value: String) async throws -> String {
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first, let tool = LocalTool(rawValue: name) else {
            throw CommandProblem("Unknown local tool.")
        }
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch tool {
        case .clock: return try clock(argument)
        case .recall:
            guard !argument.isEmpty else { throw CommandProblem("recall needs a question.") }
            return try await hindsight(tool: "recall", arguments: ["query": argument])
        case .retain:
            guard !argument.isEmpty else { throw CommandProblem("retain needs a fact.") }
            let lowered = argument.lowercased()
            guard !["password", "api key", "secret", "token"].contains(where: lowered.contains) else {
                throw CommandProblem("Refusing to store secrets in memory.")
            }
            return try await hindsight(tool: "retain", arguments: ["content": argument])
        }
    }

    private static func hindsight(tool: String, arguments: [String: String]) async throws -> String {
        guard ["recall", "retain", "list_banks"].contains(tool) else {
            throw CommandProblem("Memory tool not allowed.")
        }
        guard let endpoint = ProcessInfo.processInfo.environment["SEADIVE_HINDSIGHT_MCP"],
              !endpoint.isEmpty else {
            throw CommandProblem("Memory is not configured. Answer without it and say so.")
        }
        guard let url = URL(string: endpoint) else { throw CommandProblem("Bad Hindsight endpoint.") }
        var sessionID: String?
        func rpc(_ method: String, _ params: [String: Any], id: Int) async throws -> [String: Any] {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            request.httpBody = try JSONSerialization.data(withJSONObject:
                ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            let (data, response) = try await URLSession.shared.data(for: request)
            if let sid = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id") {
                sessionID = sid
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CommandProblem("Memory unreachable. Answer without it and say so.")
            }
            var text = String(decoding: data, as: UTF8.self)
            if text.contains("data:") { // SSE framing
                text = text.components(separatedBy: "\n")
                    .filter { $0.hasPrefix("data:") }
                    .map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
                    .joined()
            }
            guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw CommandProblem("Memory returned an unreadable reply.")
            }
            return object
        }
        _ = try await rpc("initialize", ["protocolVersion": "2024-11-05",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "SeaDive", "version": "0.2.0"]], id: 1)
        _ = try? await rpc("notifications/initialized", [:], id: 0)
        let result = try await rpc("tools/call", ["name": tool, "arguments": arguments], id: 2)
        if let error = result["error"] as? [String: Any] {
            throw CommandProblem("Memory: " + ((error["message"] as? String) ?? "tool failed"))
        }
        let payload = result["result"] as? [String: Any] ?? [:]
        let blocks = payload["content"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return text.isEmpty ? "Memory returned nothing." : String(text.prefix(4000))
    }
}
