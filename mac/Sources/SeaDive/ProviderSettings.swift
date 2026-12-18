import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ProviderSettings: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var check: VideoCheck
    @State private var importingKey = false
    @State private var importScope: String?
    @State private var importProblem = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Task model", systemImage: "cpu").font(.headline)
                Spacer()
                Picker("Provider", selection: Binding(get: { session.provider }, set: {
                    check.reset()
                    session.selectProvider($0)
                })) {
                    ForEach(ModelProvider.allCases, id: \.self) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("Model provider")
            }
            Text(session.provider.help).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if session.provider == .chatGPT {
                ChatGPTSettings(accounts: session.chatGPT, model: session.model)
            } else {
                HStack {
                    if session.provider.customServer {
                        TextField("OpenAI-compatible base URL", text: $session.baseURL)
                            .help("For example, http://localhost:8000/v1 or an HTTPS server URL")
                        if let other = session.otherServer {
                            Menu {
                                Button(other) { check.reset(); session.selectOtherServer() }
                            } label: { Image(systemName: "clock.arrow.circlepath") }
                            .fixedSize()
                            .accessibilityLabel("Saved server")
                        }
                    } else {
                        Text(session.baseURL).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    TextField("Model ID", text: $session.model)
                    modelPicker
                    SecureField(session.provider.customServer ? "API key (optional)" : "API key", text: Binding(get: { session.apiKey }, set: { session.editKey($0) }))
                        .frame(maxWidth: 200)
                        .disabled(!session.provider.accepts(session.baseURL) || !VideoEndpoint.permitsKey(session.baseURL))
                        .onSubmit { session.flushKey() }
                        .help("Saved in macOS Keychain for this endpoint only.")
                    Button { importScope = VideoEndpoint.scope(session.baseURL); importingKey = true } label: { Image(systemName: "key.horizontal") }
                        .accessibilityLabel("Import API key file")
                        .help("Import a plain text API key for the selected endpoint")
                        .disabled(!session.provider.accepts(session.baseURL) || !VideoEndpoint.permitsKey(session.baseURL))
                        .fileImporter(isPresented: $importingKey, allowedContentTypes: [.data]) { result in
                            guard case let .success(url) = result, let importScope, importScope == VideoEndpoint.scope(session.baseURL) else { return }
                            let scoped = url.startAccessingSecurityScopedResource()
                            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                            do {
                                let file = try FileHandle(forReadingFrom: url)
                                defer { try? file.close() }
                                let bytes = try file.read(upToCount: 4097) ?? Data()
                                guard let token = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                      bytes.count <= 4096, !token.isEmpty, !token.contains(where: { $0.isWhitespace }),
                                      token.rangeOfCharacter(from: .controlCharacters) == nil else { importProblem = true; return }
                                session.editKey(token)
                                session.flushKey()
                            } catch { importProblem = true }
                        }
                        .alert("Choose a plain text file containing one API key.", isPresented: $importProblem) {
                            Button("OK", role: .cancel) {}
                        }
                }
                HStack(spacing: 8) {
                    if session.provider.customServer {
                        Toggle("Qwen fast planning", isOn: Binding(get: { session.useFastPlanning }, set: { session.fastPlanning = $0 }))
                            .toggleStyle(.switch).controlSize(.small)
                            .help("Request structured steps and disable thinking on compatible Qwen servers, including custom model aliases.")
                    }
                    if !session.provider.accepts(session.baseURL) {
                        Text("Enter a valid API URL.")
                            .foregroundStyle(.orange)
                    } else if session.provider != .chatGPT && !VideoEndpoint.permitsKey(session.baseURL) {
                        Text("Remote HTTP is unencrypted. Use HTTPS to enable a key.").foregroundStyle(.orange)
                    } else if let report = check.feedback, !report.success {
                        Text(report.message).lineLimit(2).foregroundStyle(.orange)
                    }
                    Spacer()
                    if !session.keyStatus.isEmpty {
                        Label(session.keyStatus, systemImage: session.keyError ? "exclamationmark.triangle" : "key")
                            .foregroundStyle(session.keyError ? Color.orange : .secondary)
                        if !session.apiKey.isEmpty {
                            Button("Forget key") { session.editKey(""); session.flushKey() }
                                .buttonStyle(.borderless)
                        }
                    }
                }.font(.caption)
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder
    private var modelPicker: some View {
        if check.loadingModels {
            Button("Cancel list") { check.reset() }
        } else if check.models.isEmpty {
            Button("List models") {
                check.loadModels(baseURL: session.baseURL, key: session.apiKey, provider: session.provider)
            }
            .disabled(check.running || session.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Request model IDs from this server using the optional API key")
        } else {
            Menu("Models (\(check.models.count))") {
                Button("Refresh list") { check.loadModels(baseURL: session.baseURL, key: session.apiKey, provider: session.provider) }
                Divider()
                ForEach(check.models, id: \.self) { name in
                    Button { session.model = name } label: {
                        if name == session.model { Label(name, systemImage: "checkmark") }
                        else { Text(verbatim: name) }
                    }
                }
            }
            .fixedSize()
            .disabled(check.running)
            .help("Choose a vision model that can read window images.")
        }
    }

}

@MainActor
private struct ChatGPTSettings: View {
    @ObservedObject var accounts: ChatGPTAccounts
    let model: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let account = accounts.account {
                    Menu(accounts.label(account)) {
                        ForEach(accounts.accounts) { item in
                            Button(accounts.label(item)) { accounts.select(item.id) }
                        }
                        Divider()
                        Button("Add another account…") { accounts.signIn(adding: true) }
                    }
                    .disabled(accounts.busy)
                    .frame(maxWidth: 270)
                }
                if accounts.busy {
                    ProgressView().controlSize(.small)
                    if !accounts.signingOut { Button("Cancel") { accounts.resume() } }
                } else if accounts.signedIn {
                    if !accounts.models.isEmpty {
                        Picker("Model", selection: Binding(get: { model }, set: { accounts.choose($0) })) {
                            ForEach(accounts.models) { item in Text(item.name).tag(item.slug) }
                        }.frame(maxWidth: 200)
                        Label("Using ChatGPT plan", systemImage: "checkmark.circle.fill")
                            .font(.callout).foregroundStyle(.mint)
                    }
                    Menu("Account") {
                        Button("Refresh models") { accounts.resume() }
                        Button("Sign in again") { accounts.signIn() }
                        Button("Sign out") { accounts.signOut() }
                    }.fixedSize()
                } else {
                    Button("Continue with ChatGPT") { accounts.signIn() }
                        .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                }
                Spacer()
                Link("Manage usage", destination: URL(string: "https://chatgpt.com/settings/usage")!)
                    .fixedSize()
            }
            if !accounts.status.isEmpty {
                Text(accounts.status).font(.callout).foregroundStyle(accounts.failed ? Color.orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert("You’re using your ChatGPT plan", isPresented: $accounts.showWelcome) {
            Button("Got it") { accounts.dismissWelcome() }
        } message: {
            Text("Eligible tasks in SeaDive count toward your ChatGPT plan or credits. Choose Manage usage to review this in ChatGPT settings.")
        }
    }
}
