import Combine
import Foundation

@MainActor
final class ChatGPTAccounts: ObservableObject {
    struct Account: Codable, Identifiable {
        let id: UUID
        let client: String
        let subject: String
        let email: String?
        var model: String?
    }

    @Published private(set) var accounts = [Account]()
    @Published private(set) var selected: UUID?
    @Published private(set) var signedIn = false
    @Published private(set) var models = [ChatGPTModel]()
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @Published private(set) var busy = false
    @Published private(set) var signingOut = false
    @Published var showWelcome = false
    var onModel: ((String) -> Void)?
    var account: Account? { accounts.first { $0.id == selected } }
    private let defaults: UserDefaults?
    private let keys: EndpointKeys?
    private let service: ChatGPTService
    private var operation: Task<Void, Never>?
    private var refreshes = [UUID: Task<ChatGPTGrant, Error>]()
    private var generation = 0
    private let registrations = "ChatGPT accounts"
    private let selectionKey = "selectedChatGPTProfile"
    private let hostKey = "chatGPTHostID"
    private let welcomedKey = "chatGPTPlanWelcomeSeen"

    init(defaults: UserDefaults?, keys: EndpointKeys?, service: ChatGPTService = ChatGPTService()) {
        self.defaults = defaults
        self.keys = keys
        self.service = service
    }

    func label(_ account: Account) -> String {
        let number = (accounts.firstIndex { $0.id == account.id } ?? 0) + 1
        return "Account \(number)" + (account.email.map { " · " + $0 } ?? "")
    }

    func resume() {
        guard !signingOut else { return }
        pause()
        guard let keys else { return }
        do {
            let registry = try keys.read(registrations)
            accounts = registry.isEmpty ? [] : try JSONDecoder().decode([Account].self, from: Data(registry.utf8))
            let preferred = defaults?.string(forKey: selectionKey)
            if let preferred = accounts.first(where: { $0.id.uuidString == preferred }) ?? accounts.first {
                select(preferred.id)
            } else { onModel?("") }
        } catch { report("Couldn’t read your ChatGPT accounts from Keychain.") }
    }

    func pause() {
        guard !signingOut else { return }
        generation += 1
        operation?.cancel()
        operation = nil
        busy = false
        status = ""
        failed = false
        signedIn = false
        models = []
        showWelcome = false
    }

    private func report(_ text: String) {
        status = text
        failed = true
    }

    private func readGrant(_ id: UUID) throws -> ChatGPTGrant? {
        guard let keys else { throw ObservationError("Keychain unavailable.") }
        let stored = try keys.read(id.uuidString)
        guard !stored.isEmpty else { return nil }
        let grant = try JSONDecoder().decode(ChatGPTGrant.self, from: Data(stored.utf8))
        guard grant.authorized else { throw ObservationError("Sign in again to grant plan access.") }
        return grant
    }

    private func save<T: Encodable>(_ item: T, key: String) throws {
        guard let keys else { throw ObservationError("ChatGPT requires macOS Keychain.") }
        try keys.save(String(decoding: try JSONEncoder().encode(item), as: UTF8.self), for: key)
    }

    private func run(_ message: String, operation work: @escaping @MainActor () async throws -> Void) {
        pause()
        busy = true
        status = message
        onModel?("")
        let id = generation
        operation = Task { [weak self] in
            guard let self, self.generation == id else { return }
            defer {
                if generation == id { busy = false; operation = nil }
            }
            do {
                try await work()
                if generation == id { status = "" }
            } catch {
                guard !Task.isCancelled && generation == id else { return }
                report((error as? ObservationError)?.errorDescription ?? "Couldn’t verify your ChatGPT session.")
            }
        }
    }

    func select(_ id: UUID) {
        guard !signingOut, let account = accounts.first(where: { $0.id == id }) else { return }
        selected = id
        defaults?.set(id.uuidString, forKey: selectionKey)
        run("Loading ChatGPT models…") { [weak self] in
            guard let self, try self.readGrant(id) != nil else { return }
            self.signedIn = true
            try await self.loadModels(for: account)
        }
    }

    func signIn(adding: Bool = false) {
        guard !busy, let defaults, let keys else { return }
        let previous = adding ? nil : account
        let savedID = defaults.string(forKey: hostKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(savedID.uuidString, forKey: hostKey)
        run("Finish signing in with your browser…") { [weak self] in
            guard let self else { return }
            let hint = try previous.flatMap { try self.readGrant($0.id)?.idToken }
            let attempt = try ChatGPTAuthorization(hostID: "urn:uuid:" + savedID.uuidString.lowercased(),
                                                   existingID: previous?.client, hint: hint)
            let callback = ChatGPTCallback(attempt)
            let code = try await callback.receive()
            let (identity, grant) = try await self.service.exchange(code, for: attempt)
            try Task.checkCancellation()
            guard previous?.subject == nil || previous?.subject == identity.sub,
                  !self.accounts.contains(where: { $0.client == code.clientID && $0.id != previous?.id }) else {
                throw ObservationError("The ChatGPT registration doesn’t match. Select the correct account.")
            }
            let account = Account(id: previous?.id ?? UUID(), client: code.clientID, subject: identity.sub,
                                  email: identity.email, model: previous?.model)
            var all = self.accounts
            if let index = all.firstIndex(where: { $0.id == account.id }) { all[index] = account }
            else { all.append(account) }
            try self.save(grant, key: account.id.uuidString)
            do { try self.save(all, key: self.registrations) }
            catch {
                if previous == nil { try? keys.save("", for: account.id.uuidString) }
                throw error
            }
            self.accounts = all
            self.selected = account.id
            defaults.set(account.id.uuidString, forKey: self.selectionKey)
            self.signedIn = true
            self.showWelcome = !defaults.bool(forKey: self.welcomedKey)
            self.status = "Loading ChatGPT models…"
            try await self.loadModels(for: account)
        }
    }

    func dismissWelcome() {
        defaults?.set(true, forKey: welcomedKey)
        showWelcome = false
    }

    func choose(_ model: String) {
        guard models.contains(where: { $0.slug == model }), let index = accounts.firstIndex(where: { $0.id == selected })
        else { return }
        if accounts[index].model != model {
            var all = accounts
            all[index].model = model
            do { try save(all, key: registrations); accounts = all }
            catch { report("Couldn’t save the selected ChatGPT model."); return }
        }
        onModel?(model)
    }

    private func loadModels(for account: Account) async throws {
        let current = generation
        let token = try await access(account, generation: current)
        let results = try await service.catalog(access: token)
        try Task.checkCancellation()
        guard generation == current, selected == account.id else { throw CancellationError() }
        models = results
        choose(results.first(where: { $0.slug == account.model })?.slug ?? results[0].slug)
    }

    func inference(model: String) throws -> ChatGPTPlan {
        guard !busy, let account, signedIn, models.contains(where: { $0.slug == model }),
              account.model == model else {
            throw ObservationError("Connect ChatGPT and select a model in Live tuning.")
        }
        let id = generation
        return ChatGPTPlan(modelID: model) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.access(account, generation: id)
        }
    }

    /// A rotating refresh belongs to the registration, even if the original
    /// caller stops waiting. Write the replacement to Keychain before reuse.
    private func access(_ account: Account, generation id: Int) async throws -> String {
        guard id == generation, signedIn, selected == account.id, let current = try readGrant(account.id)
        else { throw ObservationError("The ChatGPT session changed. Start a new task.") }
        if current.expires.timeIntervalSinceNow > 90 { return current.access }
        let task: Task<ChatGPTGrant, Error>
        if let pending = refreshes[account.id] { task = pending }
        else {
            task = Task {
                defer { self.refreshes[account.id] = nil }
                let next = try await service.refresh(current, client: account.client, subject: account.subject)
                try save(next, key: account.id.uuidString)
                return next
            }
            refreshes[account.id] = task
        }
        let updated = try await task.value
        try Task.checkCancellation()
        guard id == generation, selected == account.id, signedIn else { throw CancellationError() }
        return updated.access
    }

    func signOut() {
        guard let account, let keys, !signingOut else { return }
        pause()
        signingOut = true
        busy = true
        status = "Signing out…"
        onModel?("")
        operation = Task {
            defer { signingOut = false; busy = false; operation = nil }
            _ = try? await refreshes[account.id]?.value
            let grant = try? readGrant(account.id)
            let revoked: Bool
            if let grant { revoked = await service.revoke(grant, client: account.client) }
            else { revoked = false }
            do {
                try keys.save("", for: account.id.uuidString)
                if revoked { status = "Signed out of ChatGPT." }
                else { report("Signed out locally. Couldn’t confirm remote revocation. Disconnect SeaDive in ChatGPT settings.") }
            } catch { report("Couldn’t remove this session from Keychain. Disconnect SeaDive in ChatGPT settings.") }
        }
    }
}
