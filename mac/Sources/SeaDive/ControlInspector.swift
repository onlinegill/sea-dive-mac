import SwiftUI
import AppKit

/// Local preview only. Opening the map does not make a network request.
struct ControlInspector: View {
    let inspect: @MainActor () async throws -> ControlMap
    let highlight: (CGRect, String) -> Void
    @State private var snapshot: ControlMap?
    @State private var problem = ""
    @State private var filter = ""
    @State private var refresh = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mac controls").font(.title2.bold())
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let snapshot {
                Text("\(snapshot.name) · \(snapshot.nodes.count) controls" + (snapshot.limited ? " · partial list" : ""))
                    .font(.headline)
                TextField("Filter by label, role or action", text: $filter).textFieldStyle(.roundedBorder)
                List(snapshot.nodes.filter { node in
                    filter.isEmpty || ([node.info.role, node.info.label] + node.info.actions)
                        .contains { $0.localizedCaseInsensitiveContains(filter) }
                }, id: \.info.id) { node in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: node.info.label.isEmpty ? node.info.role : node.info.label)
                                .fontWeight(.medium).lineLimit(1)
                            Text(verbatim: ([node.info.role] + node.info.actions).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text("\(node.info.rect[0]), \(node.info.rect[1])   \(node.info.rect[2]) × \(node.info.rect[3])")
                            .monospacedDigit().font(.caption)
                        Button("Locate") { highlight(node.frame, node.info.label) }.buttonStyle(.borderless)
                    }.padding(.vertical, 4)
                }
            } else if !problem.isEmpty {
                Text(problem).foregroundStyle(.orange)
                Spacer()
            } else {
                ProgressView("Reading Accessibility controls…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("Local snapshot of the last active app. Positions and sizes are in screen points. Switch apps and refresh to inspect another window.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18).frame(width: 660, height: 500)
        .task(id: refresh) {
            problem = ""
            snapshot = nil
            do {
                let map = try await inspect()
                try Task.checkCancellation()
                snapshot = map
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
