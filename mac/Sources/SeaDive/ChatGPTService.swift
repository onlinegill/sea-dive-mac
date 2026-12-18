import Foundation

struct ChatGPTGrant: Codable, Sendable {
    let access: String
    let refresh: String
    let idToken: String
    let expires: Date
    let scopes: [String]

    var authorized: Bool {
        scopes.contains(ChatGPTAuthorization.permission) && scopes.contains("resource.invoke") &&
        !access.isEmpty && !refresh.isEmpty && !idToken.isEmpty
    }

    struct Response: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: Double
        let token_type: String
        let scope: String?
    }

    init(_ new: Response, previous: ChatGPTGrant? = nil, now: Date = Date()) throws {
        guard new.token_type.lowercased() == "bearer", new.expires_in > 0,
              new.access_token.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw ObservationError("ChatGPT returned an unusable session.")
        }
        access = new.access_token
        refresh = new.refresh_token ?? previous?.refresh ?? ""
        idToken = new.id_token ?? previous?.idToken ?? ""
        expires = now.addingTimeInterval(new.expires_in)
        scopes = new.scope?.split(separator: " ").map(String.init) ?? previous?.scopes ?? []
        guard authorized else { throw ObservationError("This account hasn’t granted ChatGPT plan access.") }
    }
}

struct ChatGPTModel: Decodable, Identifiable, Sendable {
    let slug: String
    let display_name: String?
    let visibility: String
    var id: String { slug }
    var name: String { display_name ?? slug }
}

struct ChatGPTService: Sendable {
    private static let origin = ChatGPTAuthorization.issuer
    private static let resource = ChatGPTAuthorization.resource
    let network: URLSession

    init(network: URLSession = URLSession(configuration: .ephemeral)) { self.network = network }

    private static func request(_ url: String, form: [String: String]? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(ChatGPTAuthorization.form(form).utf8)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        try Task.checkCancellation()
        do {
            let (data, response) = try await network.data(for: request, delegate: NoModelRedirects())
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http.statusCode)
        } catch {
            try Task.checkCancellation()
            throw ObservationError("Couldn’t reach OpenAI. Check your connection and try again.")
        }
    }

    private func token(_ form: [String: String]) async throws -> ChatGPTGrant.Response {
        let request = Self.request(Self.origin + "/api/accounts/oauth/token", form: form)
        let (data, status) = try await send(request)
        guard status == 200, let response = try? JSONDecoder().decode(ChatGPTGrant.Response.self, from: data) else {
            throw ObservationError("ChatGPT couldn’t start a session. Sign in again (HTTP \(status)).")
        }
        return response
    }

    private func identity(_ token: String, client: String, nonce: String?) async throws -> ChatGPTIdentity {
        let (data, status) = try await send(Self.request(Self.origin + "/.well-known/jwks.json"))
        guard status == 200, let keys = try? JSONDecoder().decode(ChatGPTIdentity.Keys.self, from: data) else {
            throw ObservationError("Couldn’t get OpenAI’s signing keys.")
        }
        return try ChatGPTIdentity.verify(token, client: client, nonce: nonce, keys: keys)
    }

    func exchange(_ code: ChatGPTAuthorization.Code, for attempt: ChatGPTAuthorization) async throws
        -> (ChatGPTIdentity, ChatGPTGrant) {
        let fields = ["grant_type": "authorization_code", "client_id": code.clientID, "code": code.value,
                      "redirect_uri": code.redirect, "code_verifier": attempt.verifier, "resource": Self.resource]
        let grant = try ChatGPTGrant(await token(fields))
        let signed = try await identity(grant.idToken, client: code.clientID, nonce: attempt.nonce)
        return (signed, grant)
    }

    func refresh(_ current: ChatGPTGrant, client: String, subject: String) async throws -> ChatGPTGrant {
        let result = try await token(["grant_type": "refresh_token", "client_id": client,
                                      "refresh_token": current.refresh, "resource": Self.resource])
        let grant = try ChatGPTGrant(result, previous: current)
        if result.id_token != nil {
            let signed = try await identity(grant.idToken, client: client, nonce: nil)
            guard signed.sub == subject else { throw ObservationError("ChatGPT account changed. Sign in again.") }
        }
        return grant
    }

    func revoke(_ grant: ChatGPTGrant, client: String) async -> Bool {
        struct Discovery: Decodable { let issuer: String; let revocation_endpoint: String }
        for attempt in 0..<3 {
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(350 * attempt)) } catch { return false }
            }
            do {
                let (data, status) = try await send(Self.request(Self.origin + "/.well-known/openid-configuration"))
                if status >= 500 { continue }
                guard status == 200, let config = try? JSONDecoder().decode(Discovery.self, from: data),
                      config.issuer == Self.origin, config.revocation_endpoint == Self.origin + "/api/accounts/oauth/revoke"
                else { return false }
                let form = ["token": grant.refresh, "client_id": client, "token_type_hint": "refresh_token"]
                let (_, revoked) = try await send(Self.request(config.revocation_endpoint, form: form))
                if revoked < 500 { return revoked == 200 }
            } catch { if Task.isCancelled { break } }
        }
        return false
    }

    func catalog(access: String) async throws -> [ChatGPTModel] {
        struct Catalog: Decodable { let models: [ChatGPTModel] }
        var request = Self.request(Self.resource + "/models")
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        let (data, status) = try await send(request)
        guard status == 200 else { throw ChatGPTPlan.problem(status) }
        var seen = Set<String>()
        let models = (try? JSONDecoder().decode(Catalog.self, from: data))?.models.filter {
            $0.visibility == "list" && !$0.slug.isEmpty && !$0.name.isEmpty && !$0.slug.contains(access) &&
            !$0.name.contains(access) && $0.slug.utf8.count <= 256 && $0.name.count < 256 &&
            $0.slug.rangeOfCharacter(from: .controlCharacters) == nil && seen.insert($0.slug).inserted
        }
        guard let models, !models.isEmpty else { throw ObservationError("No ChatGPT plan models are available for this account.") }
        return models
    }
}
