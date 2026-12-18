import SwiftUI

struct SelectedMemory: View {
    @ObservedObject var memory: TaskMemory

    var body: some View {
        if let selected = memory.selected {
            HStack {
                Label("Next request · " + selected.title, systemImage: "clock.arrow.circlepath")
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Remove") { memory.select(nil) }.buttonStyle(.borderless)
            }.font(.callout)
        } else if memory.problem != nil {
            Label("Task memory unavailable. Open Memory for details.", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}

struct TaskMemoryView: View {
    @ObservedObject var memory: TaskMemory
    @ObservedObject var commands: CommandCenter
    @ObservedObject var session: LiveSession
    var returnToTask: () -> Void = {}
    @State private var search = ""
    @State private var mode = MemoryMatch.smart
    @State private var results = MemorySearchResults(entries: [], total: 0)
    @State private var selectedID: UUID?
    @State private var page = 80
    @State private var loading = false
    @State private var change: Change?
    @State private var changing = false

    init(memory: TaskMemory, commands: CommandCenter, session: LiveSession,
         initialEntries: [TaskMemoryRecord] = [], returnToTask: @escaping () -> Void = {}) {
        self.memory = memory
        self.commands = commands
        self.session = session
        self.returnToTask = returnToTask
        _results = State(initialValue: MemorySearchResults(entries: initialEntries, total: initialEntries.count))
        _selectedID = State(initialValue: initialEntries.first?.id)
    }

    private enum Change: Identifiable {
        case erase, retain(MemoryRetention)
        var id: String { message }
        var message: String {
            switch self {
            case .erase: "Erase task memories for all connections on this Mac?"
            case .retain(.session): "Erase saved tasks and keep future tasks only until you quit?"
            case .retain(let next): "Erase saved tasks older than \(next.title) across all connections?"
            }
        }
    }
    private struct Refresh: Equatable {
        let scope: MemoryScope?
        let text: String
        let mode: MemoryMatch
        let page: Int
        let revision: Int
    }
    private var refresh: Refresh {
        Refresh(scope: session.memoryScope, text: search, mode: mode, page: page, revision: memory.revision)
    }
    private var selected: TaskMemoryRecord? {
        results.entries.first { $0.id == selectedID } ?? results.entries.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(18)
            Divider()
            HSplitView {
                sidebar.frame(minWidth: 250, idealWidth: 292, maxWidth: 380)
                if let item = selected {
                    detail(item).id(item.id).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    empty.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .background(Color(white: 0.07)).preferredColorScheme(.dark).tint(.mint)
        .task(id: refresh) {
            let key = refresh
            guard let scope = key.scope else { results = .init(entries: [], total: 0); loading = false; return }
            loading = true
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
            guard !Task.isCancelled else { return }
            let found = await memory.search(key.text, mode: key.mode, scope: scope, limit: key.page)
            guard !Task.isCancelled, key == refresh else { return }
            results = found
            if !found.entries.contains(where: { $0.id == selectedID }) { selectedID = found.entries.first?.id }
            loading = false
        }
        .onChange(of: search) { page = 80 }
        .onChange(of: session.memoryScope) {
            selectedID = nil
            results = .init(entries: [], total: 0)
            search = ""
        }
        .alert(item: $change) { request in
            Alert(title: Text(request.message),
                  message: Text("This removes saved task text and checklists. Live log is separate."),
                  primaryButton: .destructive(Text("Erase")) { apply(request) },
                  secondaryButton: .cancel())
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Task memory", systemImage: "clock.arrow.circlepath")
                    .font(.title2.bold()).foregroundStyle(.mint)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Picker("Keep tasks", selection: Binding(get: { memory.retention }, set: choose)) {
                    ForEach(MemoryRetention.allCases) { choice in Text(choice.title).tag(choice) }
                }
                .fixedSize().disabled(commands.busy || changing)
            }
            HStack(spacing: 14) {
                TextField("Search requests, corrections and results", text: $search)
                    .textFieldStyle(.roundedBorder)
                Picker("Search style", selection: $mode) {
                    ForEach(MemoryMatch.allCases, id: \.self) { style in Text(style.rawValue).tag(style) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let error = memory.problem {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            } else {
                Text(memory.retention == .session ?
                     "Tasks stay in memory until quit. Choose a longer period to save new tasks on this Mac." :
                     "Encrypted on this Mac. Includes accepted speech, even partial phrases. No audio or screenshots are saved here.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(results.total) \(results.total == 1 ? "task" : "tasks")").font(.headline)
                Spacer()
                Text("This connection").font(.caption).foregroundStyle(.secondary)
            }.padding(14)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(results.entries) { item in
                        Button { selectedID = item.id } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.title).fontWeight(.medium).lineLimit(2).multilineTextAlignment(.leading)
                                HStack {
                                    Text(item.state.title).foregroundStyle(color(item))
                                    Spacer()
                                    Text(item.updated.formatted(date: .abbreviated, time: .shortened))
                                        .foregroundStyle(.secondary)
                                }.font(.caption)
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(selected?.id == item.id ? Color.mint.opacity(0.13) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if page < results.total { Button("Show more") { page += 80 }.padding() }
                }.padding(.horizontal, 8)
            }
        }.background(Color.white.opacity(0.025))
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(search.isEmpty ? "No tasks here yet" : "No matching tasks", systemImage: "text.bubble")
        } description: {
            if session.memoryScope == nil { Text("Choose a valid task connection in Live tuning.") }
            else {
                Text(search.isEmpty ? "Submit a request in Act to see its progress here." :
                     "Try a shorter phrase, an app name, yesterday or a date like 2026-04-12.")
            }
        }
    }

    private func color(_ item: TaskMemoryRecord) -> Color {
        switch item.state {
        case .verified, .answered: .mint
        case .blocked, .clarification, .unverified: .orange
        default: .secondary
        }
    }

    private func detail(_ item: TaskMemoryRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(item.state.title).font(.headline).foregroundStyle(color(item))
                if let app = item.app { Text(app).lineLimit(1) }
                Spacer()
                Text(item.updated.formatted(date: .abbreviated, time: .standard))
                    .foregroundStyle(.secondary).font(.caption)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(item.inputs) { input in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                Image(systemName: input.voice ? "mic" : "keyboard")
                                Text(input.steps.isEmpty ? input.kind.rawValue :
                                     "Correction · Step " + input.steps.map(String.init).joined(separator: ", "))
                                Text(input.speech?.label ?? input.time.formatted(date: .omitted, time: .standard))
                                    .monospacedDigit().textSelection(.enabled)
                                if input.partial { Text("Partial") }
                            }.font(.caption.bold()).foregroundStyle(.secondary)
                            Text(input.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !item.previousOutcomes.isEmpty {
                        DisclosureGroup("Earlier attempts · \(item.previousOutcomes.count)") {
                            ForEach(Array(item.previousOutcomes.enumerated()), id: \.offset) { _, attempt in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(attempt.state.title + " · " + attempt.time.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption.bold()).foregroundStyle(.secondary)
                                    Text(attempt.reply).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                            }
                        }
                    }
                    if let checks = item.checklist {
                        Divider()
                        Text(checks.summary).font(.headline)
                        ForEach(checks.items, id: \.step) { step in
                            if item.steps.indices.contains(step.step - 1) {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: step.symbol)
                                        .foregroundStyle(step.state == .verified ? Color.mint : .secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.steps[step.step - 1])
                                        Text(step.description).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if !item.reply.isEmpty {
                        Divider()
                        Text("Last response").font(.headline)
                        Text(item.reply).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }
            Divider()
            HStack {
                Button("Forget task", role: .destructive) {
                    guard let scope = session.memoryScope else { return }
                    commands.forgetConversation()
                    results = .init(entries: results.entries.filter { $0.id != item.id }, total: max(0, results.total - 1))
                    selectedID = nil
                    memory.forget([item.id], scope: scope)
                }
                Spacer()
                Button("Use for next request") {
                    guard let scope = session.memoryScope else { return }
                    memory.select(item, scope: scope)
                    returnToTask()
                }
                .disabled(!commands.modelTasksEnabled)
                .buttonStyle(.borderedProminent)
            }.disabled(commands.busy || changing)
            Text("Selecting a memory adds context to your next request. It cannot run an action on its own.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Toggle("Recall related tasks", isOn: $memory.automatic).toggleStyle(.switch).controlSize(.small)
            Text("Relevant excerpts can go to your selected model. Search runs on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Erase all…", role: .destructive) { change = .erase }
        }.disabled(commands.busy || changing)
    }

    private func choose(_ next: MemoryRetention) {
        guard memory.retention != next else { return }
        if reducesHistory(next) {
            change = .retain(next)
        } else { apply(.retain(next)) }
    }

    private func reducesHistory(_ next: MemoryRetention) -> Bool {
        let old = memory.retention
        return next == .session || (old != .session && next != .indefinite &&
                                   (old == .indefinite || next.rawValue < old.rawValue))
    }

    private func apply(_ choice: Change) {
        guard !commands.busy else { return }
        changing = true
        Task {
            defer { changing = false }
            switch choice {
            case .erase:
                commands.forgetConversation()
                results = .init(entries: [], total: 0)
                selectedID = nil
                await memory.eraseAll()
            case .retain(let next):
                if reducesHistory(next) {
                    commands.forgetConversation()
                    results = .init(entries: [], total: 0)
                    selectedID = nil
                }
                await memory.setRetention(next)
            }
        }
    }
}
