import Foundation

/// Manages the optional local Laya (https://github.com/NandhaKishorM/laya)
/// System 1 decision engine addon (`laya-serve` on /v1/systemone).
/// Connects seamlessly to an already-running local or remote Laya server,
/// or installs and runs a managed local copy in Application Support.
@MainActor
final class LayaAddonManager: ObservableObject {
    enum Status: String, Equatable {
        case unknown = "Checking…"
        case notInstalled = "Not installed"
        case installing = "Installing…"
        case stopped = "Stopped"
        case starting = "Starting…"
        case running = "Running"
        case error = "Error"
    }

    @Published private(set) var status: Status = .unknown
    @Published private(set) var detail = ""
    @Published private(set) var isManagedProcess = false

    private var serverProcess: Process?
    private var serverPipe: Pipe?
    private var installProcess: Process?
    private var healthTask: Task<Void, Never>?
    private let logBuffer = LayaLogBuffer()

    static var addonDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("SeaDive/laya", isDirectory: true)
    }

    static var managedBinaryURL: URL {
        addonDirectory.appendingPathComponent(".venv/bin/laya-serve")
    }

    /// The installer and launcher ship inside SeaDive.app so an installed copy
    /// never depends on the source checkout. Debug/test builds fall back to the
    /// repository scripts.
    nonisolated static func scriptURL(_ name: String) -> URL? {
        let fm = FileManager.default
        if let resources = Bundle.main.resourceURL {
            let candidate = resources.appendingPathComponent("Laya", isDirectory: true)
                .appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        #if DEBUG
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidate = repo.appendingPathComponent("addons/laya", isDirectory: true)
            .appendingPathComponent(name)
        if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        #endif
        return nil
    }

    static func locateBinary() -> URL? {
        let fm = FileManager.default
        let candidates = [
            managedBinaryURL.path,
            NSHomeDirectory() + "/.local/bin/laya-serve",
            "/opt/homebrew/bin/laya-serve",
            "/usr/local/bin/laya-serve"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func isLocalURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? DecisionService.layaDefaultBaseURL : trimmed
        guard let host = URL(string: target)?.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1"].contains(host)
    }

    func latestLogSummary() -> String {
        logBuffer.summary()
    }

    func refreshStatus(baseURL: String = DecisionService.layaDefaultBaseURL) {
        guard status != .installing && status != .starting else { return }
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            guard let self else { return }
            let reachable = await Self.probeServer(baseURL: baseURL)
            guard !Task.isCancelled else { return }
            if reachable {
                self.status = .running
                self.detail = self.isManagedProcess ? "Managed local Laya server active" : "Connected to Laya server"
            } else if Self.locateBinary() != nil {
                self.status = .stopped
                self.detail = "Laya addon installed locally. Click Start Laya to launch."
            } else {
                self.status = .notInstalled
                self.detail = "Install laya[serve] locally or point to an existing Laya server."
            }
        }
    }

    /// Ensures the local Laya server is running when installed and pointing at loopback.
    @discardableResult
    func ensureRunningIfLocal(baseURL: String = DecisionService.layaDefaultBaseURL) async -> Bool {
        if await Self.probeServer(baseURL: baseURL) {
            status = .running
            detail = isManagedProcess ? "Managed local Laya server active" : "Connected to Laya server"
            return true
        }
        guard Self.isLocalURL(baseURL), Self.locateBinary() != nil else {
            refreshStatus(baseURL: baseURL)
            return false
        }
        if status != .starting {
            startServer(baseURL: baseURL)
        }
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return false }
            if await Self.probeServer(baseURL: baseURL) {
                status = .running
                return true
            }
            if status == .error || (serverProcess != nil && serverProcess?.isRunning == false) {
                return false
            }
        }
        return await Self.probeServer(baseURL: baseURL)
    }

    func installAddon(baseURL: String = DecisionService.layaDefaultBaseURL) {
        guard status != .installing else { return }
        status = .installing
        detail = "Creating Python virtual environment and installing laya[serve]…"

        guard let script = Self.scriptURL("setup-laya.sh") else {
            status = .error
            detail = "The bundled Laya installer is missing. Reinstall SeaDive."
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["LAYA_ADDON_DIR"] = Self.addonDirectory.path
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin"
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        installProcess = process

        // Drain pipe continuously so pip/uv output never blocks the child process.
        let buffer = logBuffer
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            buffer.append(String(decoding: data, as: UTF8.self))
        }

        process.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.installProcess = nil
                if proc.terminationStatus == 0 && Self.locateBinary() != nil {
                    self.status = .stopped
                    self.detail = "Laya addon installed. Starting server…"
                    self.startServer(baseURL: baseURL)
                } else {
                    self.status = .error
                    let summary = self.latestLogSummary()
                    self.detail = summary.isEmpty
                        ? "Couldn’t install Laya addon (exit \(proc.terminationStatus))."
                        : summary
                }
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            installProcess = nil
            status = .error
            detail = "Couldn’t launch installer: \(error.localizedDescription)"
        }
    }

    func startServer(baseURL: String = DecisionService.layaDefaultBaseURL) {
        guard status != .starting && status != .installing else { return }
        guard let binary = Self.locateBinary() else {
            status = .notInstalled
            detail = "Laya addon is not installed yet. Click Install Laya addon."
            return
        }
        stopServer(updateStatus: false)

        let parsed = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let host = parsed?.host ?? "127.0.0.1"
        let port = parsed?.port ?? 8000
        let localHosts = ["127.0.0.1", "localhost", "::1"]
        guard localHosts.contains(host.lowercased()) else {
            status = .error
            detail = "Only local Laya URLs (127.0.0.1 / localhost) can be started from SeaDive."
            return
        }

        logBuffer.clear()

        let process = Process()
        if let runner = Self.scriptURL("run-laya.sh") {
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [runner.path]
        } else {
            process.executableURL = binary
        }
        var env = ProcessInfo.processInfo.environment
        env["LAYA_ADDON_DIR"] = Self.addonDirectory.path
        env["LAYA_SERVE_BIN"] = binary.path
        env["LAYA_HOST"] = host
        env["LAYA_PORT"] = String(port)
        env["LAYA_DEFAULT_MODEL"] = env["LAYA_DEFAULT_MODEL"] ?? "english"
        env["LAYA_PRELOAD"] = env["LAYA_PRELOAD"] ?? "0"
        // Disable tqdm ANSI progress spam and ensure unbuffered Python logs.
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        serverPipe = pipe

        // Continuously drain stdout/stderr so uvicorn / Hugging Face downloads never deadlock on a full pipe.
        let buffer = logBuffer
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            buffer.append(String(decoding: data, as: UTF8.self))
        }

        process.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, self.serverProcess === proc else { return }
                self.serverProcess = nil
                self.serverPipe = nil
                self.isManagedProcess = false
                if self.status == .running || self.status == .starting {
                    self.status = .stopped
                    let summary = self.latestLogSummary()
                    self.detail = summary.isEmpty
                        ? "Laya server exited (status \(proc.terminationStatus))."
                        : "Laya exited (\(proc.terminationStatus)): \(summary)"
                }
            }
        }

        do {
            try process.run()
            serverProcess = process
            isManagedProcess = true
            status = .starting
            detail = "Starting laya-serve on \(host):\(port)…"
            healthTask?.cancel()
            healthTask = Task { [weak self] in
                for _ in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard let self, !Task.isCancelled else { return }
                    if self.serverProcess?.isRunning != true { return }
                    if await Self.probeServer(baseURL: baseURL) {
                        self.status = .running
                        self.detail = "Laya running on http://\(host):\(port)/v1/systemone"
                        return
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if self.serverProcess?.isRunning == true {
                    self.status = .running
                    self.detail = "Laya process running on \(host):\(port) (warming up)"
                }
            }
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            serverPipe = nil
            status = .error
            detail = "Couldn’t start laya-serve: \(error.localizedDescription)"
        }
    }

    func stopServer(updateStatus: Bool = true) {
        healthTask?.cancel()
        healthTask = nil
        serverPipe?.fileHandleForReading.readabilityHandler = nil
        serverPipe = nil
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
        serverProcess = nil
        isManagedProcess = false
        if updateStatus {
            status = Self.locateBinary() != nil ? .stopped : .notInstalled
            detail = "Laya server stopped."
        }
    }

    static func probeServer(baseURL: String) async -> Bool {
        guard let root = normalizedRootURL(from: baseURL) else { return false }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for path in ["health", "models"] {
            var req = URLRequest(url: root.appendingPathComponent(path), timeoutInterval: 1.5)
            req.httpMethod = "GET"
            req.httpShouldHandleCookies = false
            if let (_, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                return true
            }
        }
        return false
    }

    static func normalizedRootURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URL(string: trimmed.isEmpty ? DecisionService.layaDefaultBaseURL : trimmed),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        if url.path.hasSuffix("/v1/systemone") {
            url.deleteLastPathComponent()
            url.deleteLastPathComponent()
        } else if url.path.hasSuffix("/systemone") || url.path.hasSuffix("/v1") {
            url.deleteLastPathComponent()
        }
        return url
    }
}

private final class LayaLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    func append(_ text: String) {
        let chunks = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !chunks.isEmpty else { return }
        lock.lock()
        lines.append(contentsOf: chunks)
        if lines.count > 12 {
            lines.removeFirst(lines.count - 12)
        }
        lock.unlock()
    }

    func summary() -> String {
        lock.lock()
        let tail = lines.suffix(3).joined(separator: " · ")
        lock.unlock()
        return String(tail.prefix(240))
    }
}
