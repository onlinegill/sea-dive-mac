import AppKit
import SwiftUI

private let logMint = Color(red: 0.40, green: 0.92, blue: 0.70)
private let logGraphite = Color(red: 0.054, green: 0.067, blue: 0.078)

@MainActor
struct LiveLogView: View {
    @ObservedObject var log: LiveLog
    @State private var kind: LiveLog.Kind?
    @State var transcriptOnly = false
    @State private var query = ""
    @State private var follow = true
    @State private var confirmingClear = false
    @State private var copied = false
    @State private var selected: LiveLog.Entry?
    @FocusState private var searching: Bool

    private var matches: [LiveLog.Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let events = transcriptOnly ? log.transcript : log.entries
        guard kind != nil || !term.isEmpty else { return events }
        return events.filter { entry in
            if let kind, entry.kind != kind { return false }
            if term.isEmpty { return true }
            if term.first == "#", let trace = Int(term.dropFirst()) {
                return entry.trace == trace
            }
            return entry.title.localizedCaseInsensitiveContains(term)
                || entry.detail.localizedCaseInsensitiveContains(term)
                || entry.kind.rawValue.localizedCaseInsensitiveContains(term)
                || entry.context.contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        let entries = matches
        VStack(spacing: 0) {
            header(entries)
            Divider()
            filters
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(transcriptOnly ? "Sequence" : "Time").frame(width: 90, alignment: .leading)
                    Text("Event").frame(width: 102, alignment: .leading)
                    Text(transcriptOnly ? "Speech time and words" : "Details")
                    Spacer()
                    Text("Trace")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(.white.opacity(0.04))
                Divider()
                if entries.isEmpty { emptyState } else { stream(entries) }
            }
            .background(.white.opacity(0.035))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.1)))
            .padding(.horizontal, 18)
            HStack {
                Label("In memory only. Check for private speech and screen text before sharing.",
                      systemImage: "lock")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(entries.count) of \(log.entries.count) events")
                    .monospacedDigit().foregroundStyle(logMint)
            }
            .font(.caption)
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .background(logGraphite)
        .tint(logMint)
        .preferredColorScheme(.dark)
        .sheet(item: $selected) { entry in
            LogEventDetail(log: log, entry: entry) { trace in
                transcriptOnly = false
                kind = nil
                query = "#\(trace)"
                selected = nil
            }
        }
    }

    private func header(_ entries: [LiveLog.Entry]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.down.2")
                .font(.system(size: 18, weight: .black))
                .frame(width: 34, height: 34)
                .foregroundStyle(logGraphite)
                .background(logMint, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text("SeaDive").font(.title2.bold())
            Divider().frame(height: 19)
            Text("Live log").font(.title3).foregroundStyle(.secondary)
            Spacer()
            Toggle("Follow latest", isOn: $follow)
                .toggleStyle(.switch).controlSize(.small)
                .help("Turn off to read earlier events while logging continues.")
            Button {
                let board = NSPasteboard.general
                board.clearContents()
                copied = board.setString(log.text(for: entries), forType: .string)
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(minWidth: 66)
            }
            .disabled(entries.isEmpty)
            .help("Copy all events matching the current filters")
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copied = false
            }
            Button { confirmingClear = true } label: {
                Label("Clear…", systemImage: "trash")
            }
            .disabled(log.entries.isEmpty)
            .alert("Clear all events?", isPresented: $confirmingClear) {
                Button("Clear all", role: .destructive) {
                    log.clear()
                    resetFilters()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This also removes events hidden by filters. New activity will keep appearing.")
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private var filters: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Focus log search")
                    .keyboardShortcut("f", modifiers: .command)
                TextField("Search messages or enter a trace like #3", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onExitCommand { query = "" }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear search")
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? logMint : .white.opacity(0.12)))
            Toggle("Transcript", isOn: $transcriptOnly)
                .toggleStyle(.button)
                .help("See each phrase once, in the order it was heard")
                .onChange(of: transcriptOnly) { _, active in if active { kind = nil } }
            Picker("Event type", selection: $kind) {
                Text("All events").tag(nil as LiveLog.Kind?)
                ForEach(LiveLog.Kind.allCases, id: \.self) { event in
                    Text(event.rawValue.capitalized).tag(Optional(event))
                }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 140)
            .disabled(transcriptOnly)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func resetFilters() {
        query = ""
        kind = nil
        transcriptOnly = false
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: log.entries.isEmpty ? "waveform" : "magnifyingglass")
                .font(.system(size: 30)).foregroundStyle(logMint)
                .shadow(color: logMint.opacity(0.35), radius: 8)
                .padding(.bottom, 4)
            if log.entries.isEmpty {
                Text("Waiting for activity").font(.headline)
                Text("Type or speak a command to see how SeaDive handles it.").foregroundStyle(.secondary)
            } else {
                Text("No matching events").font(.headline)
                Button("Reset filters", action: resetFilters)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stream(_ entries: [LiveLog.Entry]) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(entries, id: \.id) { entry in
                        row(entry)
                            .background(follow && entry.id == entries.last?.id ? logMint.opacity(0.05) : .clear)
                            .id(entry.id)
                    }
                }
            }
            .defaultScrollAnchor(follow ? .bottom : .top)
            // Filtering, reopening and resuming should also jump to the latest match.
            .task(id: follow ? entries.last?.id : nil) {
                // A reopened window may already contain hundreds of rows.
                // Wait for the first lazy layout before targeting the last one.
                guard follow, let id = entries.last?.id else { return }
                await Task.yield()
                guard !Task.isCancelled, follow else { return }
                reader.scrollTo(id, anchor: .bottom)
            }
        }
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private func row(_ entry: LiveLog.Entry) -> some View {
        let (icon, tint) = style(entry.kind)
        let phrase = transcriptOnly ? entry.speech : nil
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(phrase?.sequenceLabel ?? Self.clock.string(from: entry.timestamp))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
                .help(entry.timestamp.formatted(date: .complete, time: .standard))
            HStack(spacing: 6) {
                Image(systemName: icon).frame(width: 16)
                Text(entry.kind.rawValue.capitalized)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            .frame(width: 102, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                if let phrase {
                    Text(verbatim: phrase.span)
                        .font(.system(.callout, design: .monospaced)).foregroundStyle(logMint)
                    if entry.title != "Final transcript" {
                        Text(verbatim: entry.title).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(verbatim: entry.title).fontWeight(.semibold)
                }
                if !entry.detail.isEmpty {
                    Text(verbatim: entry.detail).foregroundStyle(.white.opacity(0.76))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let trace = entry.trace {
                Button("#\(trace)") {
                    transcriptOnly = false
                    kind = nil
                    query = "#\(trace)"
                }
                .font(.system(.callout, design: .monospaced))
                .buttonStyle(.borderless)
                .help("Show all events for trace #\(trace)")
            }
            Button { selected = entry } label: {
                Image(systemName: "chevron.right").foregroundStyle(.secondary).frame(width: 18)
            }
            .accessibilityLabel("Inspect " + entry.title)
            .buttonStyle(.borderless)
            .help("Open event details")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { selected = entry }
        .overlay(alignment: .bottom) { Divider() }
    }

    private func style(_ kind: LiveLog.Kind) -> (String, Color) {
        switch kind {
        case .session: return ("display", .secondary)
        case .voice: return ("waveform", .cyan)
        case .input: return ("text.bubble", .cyan)
        case .decision: return ("arrow.triangle.branch", .orange)
        case .action: return ("bolt.fill", logMint)
        case .response: return ("bubble.left", logMint)
        case .model: return ("sparkles", Color(red: 0.77, green: 0.69, blue: 1))
        case .error: return ("exclamationmark.triangle", Color(red: 1, green: 0.52, blue: 0.50))
        }
    }
}

@MainActor
struct LogEventDetail: View {
    @ObservedObject var log: LiveLog
    @State var entry: LiveLog.Entry
    let showTrace: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        let related = log.related(to: entry)
        let start = related.first?.timestamp ?? entry.timestamp
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Event details", systemImage: "list.bullet.rectangle").font(.headline)
                Spacer()
                if let trace = entry.trace { Button("Show trace #\(trace)") { showTrace(trace) } }
                Button(copied ? "Copied" : "Copy event") {
                    let board = NSPasteboard.general
                    board.clearContents()
                    copied = board.setString(log.text(for: [entry]), forType: .string)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(entry.kind.rawValue + "  ·  " + entry.timestamp.formatted(date: .abbreviated, time: .standard))
                        .font(.callout).foregroundStyle(logMint)
                    Text(verbatim: entry.title).font(.title2.bold())
                    if !entry.detail.isEmpty { Text(verbatim: entry.detail) }
                    ForEach(entry.context.indices, id: \.self) { i in
                        Text(verbatim: entry.context[i]).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            }
            .id(entry.id)
            if related.count > 1 {
                Divider()
                Text("Timeline · \(related.count) events").font(.headline)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(related) { event in
                                Button {
                                    entry = event
                                    copied = false
                                } label: {
                                    HStack {
                                        Text(String(format: "+%.3f s", event.timestamp.timeIntervalSince(start)))
                                            .monospacedDigit().frame(width: 84, alignment: .trailing)
                                        Text(event.kind.rawValue).foregroundStyle(logMint).frame(width: 68, alignment: .leading)
                                        Text(verbatim: event.title).lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(7).contentShape(Rectangle())
                                    .background(event.id == entry.id ? logMint.opacity(0.16) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .onChange(of: entry.id, initial: true) { _, id in reader.scrollTo(id, anchor: .center) }
                }
                .frame(height: 192)
            }
        }
        .padding(20)
        .frame(width: 650, height: 550)
        .background(logGraphite).preferredColorScheme(.dark)
        .onChange(of: log.entries.first?.id) { _, _ in
            if !log.entries.contains(where: { $0.id == entry.id }) { dismiss() }
        }
    }
}
