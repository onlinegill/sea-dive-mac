import AppKit
import CryptoKit
import Foundation
import Network
import Security

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL value: String) {
        let raw = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard !raw.isEmpty, let data = Data(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4)),
              data.base64URL == value else { return nil }
        self = data
    }
}

struct ChatGPTAuthorization: Sendable {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let registration = "dynamic_agent_client"
    static let permission = "chatgpt.tokens.use.direct"
    let hostID: String
    let existingID: String?
    let hint: String?
    let verifier: String
    let state: String
    let nonce: String

    init(hostID: String, existingID: String? = nil, hint: String? = nil) throws {
        func random() throws -> String {
            var secret = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, secret.count, &secret) == errSecSuccess else {
                throw ObservationError("Couldn’t prepare a secure sign-in.")
            }
            return Data(secret).base64URL
        }
        self.hostID = hostID
        self.existingID = existingID
        self.hint = hint
        verifier = try random()
        state = try random()
        nonce = try random()
    }

    static func form(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return fields.keys.sorted().map { encode($0) + "=" + encode(fields[$0]!) }.joined(separator: "&")
    }

    func authorizeURL(redirect: String) throws -> URL {
        var parameters = [
            "client_id": existingID ?? Self.registration, "ext_agent_host_id": hostID,
            "redirect_uri": redirect, "response_type": "code", "state": state, "nonce": nonce,
            "resource": Self.resource,
            "scope": "openid profile email offline_access resource.invoke " + Self.permission,
            "code_challenge_method": "S256",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        ]
        if existingID == nil { parameters["agent_name_hint"] = "SeaDive" }
        else if let hint { parameters["id_token_hint"] = hint }
        guard let url = URL(string: Self.issuer + "/api/accounts/authorize?" + Self.form(parameters)) else {
            throw ObservationError("Couldn’t prepare a sign-in URL.")
        }
        return url
    }

    struct Code: Sendable {
        let value: String
        let clientID: String
        let redirect: String
    }

    /// Ignore unrelated visits such as favicon fetches. Only a callback bound
    /// to our secret state can complete or terminate this pending registration.
    func callback(_ headers: String, port: UInt16) throws -> Code? {
        let lines = headers.components(separatedBy: "\r\n")
        let authority = "127.0.0.1:\(port)"
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard hosts.count == 1, hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == authority,
              let path = lines.first?.split(separator: " "), path.count == 3, path[0] == "GET",
              path[2] == "HTTP/1.1" || path[2] == "HTTP/1.0",
              path[1].hasPrefix("/auth/callback?"),
              let query = URLComponents(string: String(path[1])), query.fragment == nil,
              let items = query.queryItems else { return nil }
        var fields = [String: String]()
        for item in items {
            guard fields[item.name] == nil else { return nil }
            fields[item.name] = item.value ?? ""
        }
        guard fields["state"] == state else { return nil }
        guard fields["iss"] == nil || fields["iss"] == Self.issuer else {
            throw ObservationError("The sign-in issuer did not match.")
        }
        if fields["error"] != nil {
            throw ObservationError("ChatGPT access wasn’t granted. Check account eligibility or use an API key.")
        }
        guard let code = fields["code"], !code.isEmpty,
              let id = fields["client_id"] ?? existingID, !id.isEmpty, id.count < 512,
              id != Self.registration, existingID == nil || id == existingID,
              id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw ObservationError("ChatGPT returned an incomplete or mismatched registration.")
        }
        return Code(value: code, clientID: id, redirect: "http://\(authority)/auth/callback")
    }
}

/// One loopback-only listener per sign-in. All callbacks are dispatched on the
/// main queue so cancellation, timeout and the browser response cannot race.
@MainActor
final class ChatGPTCallback {
    private let attempt: ChatGPTAuthorization
    private var listener: NWListener?
    private var receivers = [ObjectIdentifier: NWConnection]()
    private var completion: CheckedContinuation<ChatGPTAuthorization.Code, Error>?
    private var timeout: Task<Void, Never>?
    private var port: UInt16 = 0

    init(_ attempt: ChatGPTAuthorization) { self.attempt = attempt }

    func receive(open: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws
        -> ChatGPTAuthorization.Code {
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    self?.finish(.failure(ObservationError("Sign-in expired. Start again.")))
                }
                server.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated {
                        guard let self, self.completion != nil else { return }
                        switch state {
                        case .ready:
                            guard self.port == 0, let port = self.listener?.port?.rawValue else { return }
                            self.port = port
                            do {
                                let url = try self.attempt.authorizeURL(redirect: "http://127.0.0.1:\(port)/auth/callback")
                                if !open(url) { throw ObservationError("Couldn’t open the default browser.") }
                            } catch { self.finish(.failure(error)) }
                        case .failed, .waiting: self.finish(.failure(ObservationError("Couldn’t listen on the local callback port.")))
                        default: break
                        }
                    }
                }
                server.newConnectionHandler = { [weak self] socket in
                    MainActor.assumeIsolated {
                        guard let self, self.completion != nil, self.receivers.count < 8,
                              case let .hostPort(host, _) = socket.endpoint,
                              case let .ipv4(address) = host, address == .loopback else { socket.cancel(); return }
                        let id = ObjectIdentifier(socket)
                        self.receivers[id] = socket
                        socket.start(queue: .main)
                        self.read(socket, Data())
                        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                            self?.receivers.removeValue(forKey: id)?.cancel()
                        }
                    }
                }
                server.start(queue: .main)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func read(_ socket: NWConnection, _ collected: Data) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] bytes, _, closed, error in
            MainActor.assumeIsolated {
                guard let self, self.completion != nil else { socket.cancel(); return }
                let data = collected + (bytes ?? Data())
                let end = data.range(of: Data("\r\n\r\n".utf8))
                if end == nil && !closed && error == nil && data.count < 16384 {
                    self.read(socket, data)
                    return
                }
                self.receivers.removeValue(forKey: ObjectIdentifier(socket))
                var result: Result<ChatGPTAuthorization.Code, Error>?
                if let end, data.count <= 16384, let headers = String(data: data[..<end.lowerBound], encoding: .utf8) {
                    do {
                        if let code = try self.attempt.callback(headers, port: self.port) { result = .success(code) }
                    } catch { result = .failure(error) }
                }
                let status = result == nil ? "400 Bad Request" : "200 OK"
                let body = result == nil ? "Invalid callback." : "Return to SeaDive to check your connection. You can close this tab."
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n" +
                    "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\n" +
                    "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                socket.send(content: Data(response.utf8), completion: .contentProcessed { _ in socket.cancel() })
                if let result { self.finish(result) }
            }
        }
    }

    private func finish(_ result: Result<ChatGPTAuthorization.Code, Error>) {
        guard let continuation = completion else { return }
        completion = nil
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        receivers.values.forEach { $0.cancel() }
        receivers.removeAll()
        continuation.resume(with: result)
    }
}
