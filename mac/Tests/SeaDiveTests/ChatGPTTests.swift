import CryptoKit
import Foundation
import Security
import XCTest
@testable import SeaDive

final class ChatGPTTests: XCTestCase {
    private let host = "urn:uuid:" + UUID().uuidString.lowercased()
    private let redirect = "http://127.0.0.1:12345/auth/callback"

    private func fields(_ url: URL) throws -> [String: String] {
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testRegistrationPKCEAndStrictCallback() throws {
        let first = try ChatGPTAuthorization(hostID: host)
        let url = try first.authorizeURL(redirect: redirect)
        XCTAssertEqual(url.host, "auth.openai.com")
        XCTAssertEqual(url.path, "/api/accounts/authorize")
        let params = try fields(url)
        XCTAssertEqual(params["client_id"], "dynamic_agent_client")
        XCTAssertEqual(params["agent_name_hint"], "SeaDive")
        XCTAssertEqual(params["ext_agent_host_id"], host)
        XCTAssertEqual(params["code_challenge"], Data(SHA256.hash(data: Data(first.verifier.utf8))).base64URL)
        XCTAssertEqual(params["code_challenge_method"], "S256")
        XCTAssertEqual(params["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(params["redirect_uri"], redirect)
        XCTAssertFalse(url.absoluteString.contains(first.verifier))
        XCTAssertTrue(params["scope"]?.contains("chatgpt.tokens.use.direct") == true)
        let visit = "GET /auth/callback?code=test&state=\(first.state)&client_id=issued HTTP/1.1\r\nHost: 127.0.0.1:12345"
        let code = try XCTUnwrap(first.callback(visit, port: 12345))
        XCTAssertEqual(code.clientID, "issued")
        XCTAssertEqual(code.redirect, redirect)
        XCTAssertNil(try first.callback(visit, port: 54321))
        for (old, new) in [(first.state, "bad"), ("/auth/", "/"), ("Host: 127.0.0.1", "Host: example.com"),
                           ("state=", "state=duplicate&state="), ("GET ", "POST ")] {
            XCTAssertNil(try first.callback(visit.replacingOccurrences(of: old, with: new), port: 12345))
        }
        for (old, new) in [("&client_id=issued", ""), ("issued", "dynamic_agent_client"),
                           ("code=test","error=access_denied"), ("code=test", "iss=bad&code=test")] {
            XCTAssertThrowsError(try first.callback(visit.replacingOccurrences(of: old, with: new), port: 12345))
        }
        let next = try ChatGPTAuthorization(hostID: host, existingID: "issued", hint: "retained")
        let again = try fields(next.authorizeURL(redirect: redirect))
        XCTAssertNil(again["agent_name_hint"])
        XCTAssertEqual(again["id_token_hint"], "retained")
        XCTAssertEqual(again["client_id"], "issued")
        XCTAssertNotEqual(first.state, next.state)
        XCTAssertNotEqual(first.nonce, next.nonce)
        XCTAssertNotEqual(first.verifier, next.verifier)
        let valid = visit.replacingOccurrences(of: first.state, with: next.state)
        XCTAssertEqual(try next.callback(valid.replacingOccurrences(of: "&client_id=issued", with: ""), port: 12345)?.clientID, "issued")
        XCTAssertThrowsError(try next.callback(valid.replacingOccurrences(of: "issued", with: "unrelated"), port: 12345))
    }

    @MainActor func testLocalCallbackSurvivesUnrelatedRequestsAndCloses() async throws {
        let attempt = try ChatGPTAuthorization(hostID: host)
        let callback = ChatGPTCallback(attempt)
        let task = Task {
            try await callback.receive { url in
                guard let redirect = try? self.fields(url)["redirect_uri"], redirect.hasPrefix("http://127.0.0.1:") else {
                    return false
                }
                Task {
                    let network = URLSession(configuration: .ephemeral)
                    defer { network.invalidateAndCancel() }
                    do {
                        for (state, expected) in [("unrelated", 400), (attempt.state, 200)] {
                            let target = try XCTUnwrap(URL(string: redirect + "?code=only-a-test&client_id=test&state=" + state))
                            let (body, reply) = try await network.data(from: target)
                            XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, expected)
                            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("only-a-test"))
                        }
                    } catch { XCTFail("Local callback failed: \(error.localizedDescription)") }
                }
                return true
            }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            task.cancel()
        }
        defer { deadline.cancel() }
        let result = try await task.value
        XCTAssertEqual(result.clientID, "test")
        XCTAssertEqual(result.value, "only-a-test")
        XCTAssertTrue(result.redirect.hasSuffix("/auth/callback"))
    }

    func testInMemorySignatureIssuerAudienceExpiryAndNonce() throws {
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey(attrs, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        let bytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        // A Security.framework 2048-bit RSA key has a 256-byte positive
        // modulus followed by the DER encoded public exponent 65537.
        XCTAssertEqual(Array(bytes.suffix(5)), [2, 3, 1, 0, 1])
        let modulus = Data(bytes.dropLast(5).suffix(256)).base64URL
        let keys = ChatGPTIdentity.Keys(keys: [.init(kid: "test", alg: "RS256", use: "sig", kty: "RSA", n: modulus, e: "AQAB")])
        let header = Data(#"{"alg":"RS256","kid":"test"}"#.utf8).base64URL
        let now = Date()
        func signed(_ changes: [String: Any] = [:]) throws -> String {
            var payload: [String: Any] = ["iss": "https://auth.openai.com", "aud": "issued",
                                          "nonce": "random", "sub": "account", "exp": now.timeIntervalSince1970 + 3600]
            payload.merge(changes) { _, new in new }
            let value = header + "." + (try JSONSerialization.data(withJSONObject: payload)).base64URL
            let signature = try XCTUnwrap(SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256,
                                                               Data(value.utf8) as CFData, nil)) as Data
            return value + "." + signature.base64URL
        }
        func verify(_ value: String) throws -> ChatGPTIdentity {
            try ChatGPTIdentity.verify(value, client: "issued", nonce: "random", keys: keys, now: now)
        }
        let valid = try signed()
        XCTAssertEqual(try verify(valid).sub, "account")
        XCTAssertThrowsError(try verify(valid + "a"))
        for change: [String: Any] in [["iss":"https://other.example"], ["nonce":"mismatch"], ["aud":"wrong"],
                                     ["exp": 0], ["sub":""], ["aud":["issued","second"]], ["azp":"second"]] {
            XCTAssertThrowsError(try verify(signed(change)))
        }
    }

    func testNeverExecuteTruncatedOrContradictoryStream() throws {
        var partial = ChatGPTStream()
        XCTAssertNil(try partial.read(#"data: {"type":"response.output_text.delta","delta":"a"}"#))
        XCTAssertThrowsError(try partial.read(#"data: {"type":"response.incomplete"}"#))
        for line in [#"data: {"type":"error"}"#, #"data: {"type":"response.failed"}"#, "data: [DONE]",
                     #"data: {"type":"response.refusal.delta"}"#,
                     #"data: {"type":"response.completed","response":{"status":"incomplete"}}"#] {
            var stream = ChatGPTStream()
            XCTAssertThrowsError(try stream.read(line))
        }
        var conflict = ChatGPTStream()
        XCTAssertNil(try conflict.read(#"data: {"type":"response.output_text.delta","delta":"a"}"#))
        XCTAssertNil(try conflict.read(#"data: {"type":"response.output_text.done","text":"b"}"#))
        XCTAssertThrowsError(try conflict.read(#"data: {"type":"response.completed","response":{"status":"completed"}}"#))
    }
}

extension ChatGPTTests {
    @MainActor
    private func settle(_ accounts: ChatGPTAccounts) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while accounts.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(accounts.busy)
        XCTAssertFalse(accounts.failed, accounts.status)
    }

    @MainActor
    func testSeparateAccountsRotationSignOutAndReuse() async throws {
        let suite = "SeaDive.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = ProviderStub.network()
        defer { network.invalidateAndCancel() }
        let service = ChatGPTService(network: network)
        let keys = MemoryKeys()
        let ids = [UUID(), UUID()]
        let saved = ids.enumerated().map { index, id in
            ChatGPTAccounts.Account(id: id, client: index == 0 ? "issued" : "second",
                                    subject: "subject-\(index)", email: "sample@example.org",
                                    model: index == 0 ? "light" : "advanced")
        }
        func save<T: Encodable>(_ item: T, _ id: String) throws {
            try keys.save(String(decoding: try JSONEncoder().encode(item), as: UTF8.self), for: id)
        }
        try save(saved, "ChatGPT accounts")
        for index in ids.indices {
            let grant = try ChatGPTGrant(.init(access_token: "plan-session", refresh_token: "renewable",
               id_token: "retained", expires_in: index == 0 ? 10 : 3600, token_type: "Bearer",
               scope: "resource.invoke chatgpt.tokens.use.direct"))
            try save(grant, ids[index].uuidString)
        }
        let accounts = ChatGPTAccounts(defaults: defaults, keys: keys, service: service)
        var selected = ""
        accounts.onModel = { selected = $0 }
        accounts.resume()
        try await settle(accounts)
        XCTAssertNotEqual(accounts.label(saved[0]), accounts.label(saved[1]))
        XCTAssertTrue(accounts.signedIn)
        XCTAssertEqual(accounts.models.map(\.slug), ["light", "advanced"])
        XCTAssertEqual(selected, "light")
        let prior = try accounts.inference(model: selected)
        let first = try await prior.access()
        XCTAssertEqual(first, "fresh-session")
        XCTAssertTrue(try keys.read(ids[0].uuidString).contains("rotated"))
        accounts.select(ids[1])
        try await settle(accounts)
        XCTAssertEqual(selected, "advanced")
        do { _ = try await prior.access(); XCTFail("Account changes must invalidate old tasks") }
        catch { XCTAssertTrue(error is ObservationError) }
        let second = try await accounts.inference(model: selected).access()
        XCTAssertEqual(second, "plan-session")
        accounts.select(ids[0])
        try await settle(accounts)
        accounts.signOut()
        XCTAssertThrowsError(try accounts.inference(model: "light"))
        try await settle(accounts)
        XCTAssertFalse(accounts.signedIn)
        XCTAssertTrue(try keys.read(ids[0].uuidString).isEmpty)
        XCTAssertFalse(try keys.read(ids[1].uuidString).isEmpty)
        XCTAssertEqual(accounts.account?.client, "issued")
        let prefs = String(describing: defaults.persistentDomain(forName: suite))
        for item in ["plan-session","sample@example.org","rotated","issued","renewable"] {
            XCTAssertFalse(prefs.contains(item))
        }
        let reopened = ChatGPTAccounts(defaults: defaults, keys: keys, service: service)
        reopened.resume()
        try await settle(reopened)
        XCTAssertEqual(reopened.account?.client, "issued")
        XCTAssertFalse(reopened.signedIn)
    }

    func testScopeIsRequiredAndRefreshCannotEscalate() throws {
        for scope in [nil, "openid email profile", "resource.invoke", "chatgpt.tokens.use.direct"] as [String?] {
            XCTAssertThrowsError(try ChatGPTGrant(.init(access_token: "example", refresh_token: "renewable",
                                                        id_token: "retained", expires_in: 120, token_type: "Bearer",
                                                        scope: scope)))
        }
    }
}
