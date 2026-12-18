import Foundation
import SwiftUI

struct DecisionModelSettings: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var commands: CommandCenter
    @ObservedObject var layaAddon: LayaAddonManager
    @State var expanded = false
    @State private var result = ""
    @State private var failed = false
    @State private var check: Task<Void, Never>?

    init(session: LiveSession, commands: CommandCenter) {
        self.session = session
        self.commands = commands
        self.layaAddon = session.layaAddon
    }

    private var enabled: Bool { session.decisions.enabled == true }
    private var source: DecisionService { session.decisions.source }
    private var model: String? { session.decisions.modelID(for: session.model) }
    private var layaBaseURL: String {
        let raw = (session.decisions.gateway ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? DecisionService.layaDefaultBaseURL : raw
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                DisclosureGroup(isExpanded: $expanded) {
                    configuration.padding(.top, 10)
                } label: {
                    Label("Decision model · \(source.shortName)", systemImage: "arrow.triangle.branch").font(.headline)
                    Text(enabled ? model ?? "Enter a model ID" : "Off")
                        .foregroundStyle(.secondary).lineLimit(1)
                    if source == .laya && enabled {
                        layaStatusBadge
                    }
                }
                Spacer()
                Toggle("Use decision model", isOn: Binding(get: { enabled }, set: {
                    session.decisions.enabled = $0
                    if $0 { expanded = true }
                }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .accessibilityLabel("Use decision model")
                Button(check == nil ? "Test decision" : "Testing…") { test() }
                    .disabled(model == nil || check != nil || commands.busy)
                    .help("Send a simulated blocked step with no screen or conversation content")
            }
            .disabled(commands.busy)
            if !result.isEmpty {
                Label(result, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(failed ? Color.orange : Color.mint)
                    .font(.callout).textSelection(.enabled)
            }
        }
        .onAppear {
            if source == .laya { layaAddon.refreshStatus(baseURL: layaBaseURL) }
        }
        .onChange(of: session.decisions) {
            reset()
            if source == .laya { layaAddon.refreshStatus(baseURL: layaBaseURL) }
        }
        .onChange(of: session.decisionKey) { reset() }
        .onChange(of: session.baseURL) { reset() }
        .onChange(of: session.model) { reset() }
        .onChange(of: session.apiKey) { reset() }
        .onDisappear { reset() }
    }

    private var layaStatusBadge: some View {
        let color: Color
        switch layaAddon.status {
        case .running: color = Color(red: 0.40, green: 0.92, blue: 0.70)
        case .starting, .installing, .unknown: color = .cyan
        case .stopped, .notInstalled: color = .secondary
        case .error: color = .orange
        }
        return Text(layaAddon.status.rawValue)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Decision connection", selection: Binding(get: { source }, set: session.selectDecisionService)) {
                ForEach(DecisionService.allCases.filter { $0 != .shared || session.provider.customServer }, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)

            if source == .laya {
                HStack {
                    TextField("Laya server URL", text: Binding(
                        get: { session.decisions.gateway ?? DecisionService.layaDefaultBaseURL },
                        set: { session.decisions.gateway = $0 }
                    ))
                    .help("Local laya-serve URL (default http://127.0.0.1:8000) or HTTPS remote server. SeaDive calls /v1/systemone.")
                    Button("Local default") {
                        session.decisions.gateway = DecisionService.layaDefaultBaseURL
                    }
                }
                layaAddonControls
            } else if source == .separate {
                TextField("Decision server base URL", text: Binding(get: { session.decisions.gateway ?? "" },
                                                                    set: { session.decisions.gateway = $0 }))
                    .help("HTTPS base URL including the version path. SeaDive calls /decisions.")
            }

            HStack {
                TextField("Decision model ID", text: $session.decisions.model)
                    .accessibilityLabel("Decision model ID")
                if source == .laya {
                    Menu("Presets") {
                        ForEach(DecisionService.layaModelPresets, id: \.id) { preset in
                            Button("\(preset.label) (\(preset.id))") {
                                session.decisions.model = preset.id
                            }
                        }
                    }
                    .fixedSize()
                } else {
                    Button("Use default ID") { session.decisions.model = source.defaultID }
                }
                if source != .shared {
                    SecureField(source == .laya ? "Laya API key (optional)" : "Decision API key",
                                text: Binding(get: { session.decisionKey }, set: session.editDecisionKey))
                        .accessibilityLabel(source == .laya ? "Laya API key" : "Decision API key")
                        .onSubmit { session.flushDecisionKey() }
                        .disabled(session.decisions.keyScope == nil)
                        .help("Optional bearer token if LAYA_API_KEY is enabled. Saved in Keychain.")
                    if !session.decisionKey.isEmpty {
                        Button("Forget key") { session.editDecisionKey(""); session.flushDecisionKey() }
                    }
                }
            }

            if source != .shared, !session.decisionKeyStatus.isEmpty {
                Label(session.decisionKeyStatus, systemImage: session.decisionKeyError ? "exclamationmark.triangle" : "key")
                    .font(.caption).foregroundStyle(session.decisionKeyError ? Color.orange : .secondary)
            }

            Group {
                if source == .laya {
                    Text("Uses NandhaKishorM/laya (/v1/systemone) as the default System 1 decision engine — self-hosted, calibrated, and free with no API key required locally.")
                } else if source == .shared {
                    Text("Uses /decisions on your task server with its saved API key.")
                } else if source == .typeSafe {
                    Text("Uses api.typesafe.ai/v1/systemone with a separate TypeSafe API key. Provider charges may apply.")
                } else {
                    Text("Uses /decisions on a separate gateway. Enter its own key if required. Remote connections require HTTPS.")
                }
                Text("\(source.shortName) receives only the problem type and status flags (never screenshots or task text). It suggests waiting, inspecting or replanning; your task model chooses the next action.")
            }
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }.textFieldStyle(.roundedBorder)
    }

    private var layaAddonControls: some View {
        HStack(spacing: 10) {
            if layaAddon.status == .installing || layaAddon.status == .starting {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: layaAddon.status == .running ? "checkmark.circle.fill" : "cpu")
                    .foregroundStyle(layaAddon.status == .running ? Color(red: 0.40, green: 0.92, blue: 0.70) : .secondary)
            }
            Text(layaAddon.detail.isEmpty ? "Laya addon: \(layaAddon.status.rawValue)" : layaAddon.detail)
                .font(.caption)
                .foregroundStyle(layaAddon.status == .error ? Color.orange : .secondary)
                .lineLimit(2)
            Spacer()
            if layaAddon.status == .notInstalled || (layaAddon.status == .error && LayaAddonManager.locateBinary() == nil) {
                Button("Install Laya addon") {
                    layaAddon.installAddon(baseURL: layaBaseURL)
                }
                .controlSize(.small)
            } else if layaAddon.status == .running {
                if layaAddon.isManagedProcess {
                    Button("Stop Laya") { layaAddon.stopServer() }
                        .controlSize(.small)
                }
            } else if layaAddon.status == .stopped || layaAddon.status == .error {
                Button("Start Laya") { layaAddon.startServer(baseURL: layaBaseURL) }
                    .controlSize(.small)
            }
            Button("Refresh") { layaAddon.refreshStatus(baseURL: layaBaseURL) }
                .controlSize(.small)
                .disabled(layaAddon.status == .installing || layaAddon.status == .starting)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func reset() {
        check?.cancel()
        check = nil
        result = ""
    }

    private func test() {
        reset()
        check = Task { @MainActor in
            let config = URLSessionConfiguration.ephemeral
            if source == .laya {
                config.timeoutIntervalForRequest = 180
                config.timeoutIntervalForResource = 180
            }
            let network = URLSession(configuration: config)
            defer { network.invalidateAndCancel() }
            let start = ProcessInfo.processInfo.systemUptime
            if source == .laya {
                failed = false
                if LayaAddonManager.isLocalURL(layaBaseURL), LayaAddonManager.locateBinary() != nil {
                    result = "Ensuring local Laya server is running…"
                    let running = await layaAddon.ensureRunningIfLocal(baseURL: layaBaseURL)
                    guard !Task.isCancelled else { return }
                    if !running {
                        failed = true
                        let logTail = layaAddon.latestLogSummary()
                        result = logTail.isEmpty
                            ? "Laya server did not start at \(layaBaseURL). Check Live tuning or run `laya-serve`."
                            : "Laya server did not start: \(logTail)"
                        session.log.record(.error, "Decision model test", (model ?? "") + " · " + result)
                        check = nil
                        return
                    }
                }
                result = "Testing Laya… (first request may download & load the checkpoint)"
            }
            do {
                let connection = try session.decisionConnection(timeout: source == .laya ? 180 : nil)
                let signal = RecoveryEvidence(issue: .blocked, partialMap: false, hasImage: false, retried: false)
                let route = try await connection.route(signal, session: network)
                guard !Task.isCancelled else { return }
                let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                failed = false
                result = "Connected (\(source.shortName)) · \(ms) ms · Simulated blocked step → \(route.rawValue)"
                if source == .laya { layaAddon.refreshStatus(baseURL: layaBaseURL) }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                var message = error.localizedDescription
                if source == .laya {
                    let logTail = layaAddon.latestLogSummary()
                    if !logTail.isEmpty && !message.contains(logTail) {
                        message += " · Server log: \(logTail)"
                    }
                }
                result = message
            }
            session.log.record(failed ? .error : .decision, "Decision model test", (model ?? "") + " · " + result)
            check = nil
        }
    }
}
