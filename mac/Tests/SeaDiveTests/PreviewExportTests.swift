#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import SeaDive

final class PreviewExportTests: XCTestCase {
    @MainActor
    func testExportNativePreviews() async throws {
        guard let path = ProcessInfo.processInfo.environment["SEA_DIVE_PREVIEW_DIR"],
              !path.isEmpty else { throw XCTSkip("Set SEA_DIVE_PREVIEW_DIR to export UI previews.") }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        // Use empty, local state throughout. No windows, workspace tracking or live inputs.
        let session = LiveSession()
        session.baseURL = "https://models.example/v1"
        session.model = "Qwen/Qwen4-35B-A3B"
        session.shortcutAvailable = true
        let commands = CommandCenter(observeWorkspace: false)
        let voice = VoiceSession()
        let suite = "io.github.onlinegill.SeaDive.preview." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        commands.modelSession = session
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences.set(MemoryRetention.month.rawValue, forKey: "taskMemory.retention")
        let memory = TaskMemory(archive: TaskArchive(directory: directory.appendingPathComponent("Preview-only"),
            semantic: false, keyProvider: { _ in throw MemoryProblem.key }), defaults: preferences)
        commands.memory = memory
        commands.showMemory = {}
        let inputs = InputController(voice: voice, commands: commands, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                     listen: {})
        commands.mode = .guide
        let menu = MenuBar(
            session: session, voice: voice, commands: commands, inputs: inputs,
            launcherSettings: FloatingLauncherSettings(defaults: preferences), openLog: {},
            openTuning: {}, stop: {}, clearGuide: {}, resize: { _ in }
        )
        let tuning = Dashboard(session: session, check: VideoCheck(), commands: commands, inputs: inputs)
            .frame(width: 1060, height: 785)
        let hud = OverlayView(session: session, resize: { _ in })
            .frame(width: 500, height: OverlayView.expandedHeight)
            .clipShape(RoundedRectangle(cornerRadius: 18))
        try export(menu, to: directory.appendingPathComponent("Menu.png"))
        try export(hud, to: directory.appendingPathComponent("HUD.png"))
        try export(tuning, to: directory.appendingPathComponent("LocalMode.png"))
        commands.mode = .act
        try export(tuning, to: directory.appendingPathComponent("Tuning.png"))
        try export(menu, to: directory.appendingPathComponent("Act.png"))
        var progress = TaskProgress(steps: [
            "Read the temperature, conditions and wind speed", "Open Practice Notebook",
            "Write all three values in the blank note", "Circle the temperature"
        ], checks: ["read", "launch", "write", "highlight"])
        progress.begin(1)
        progress.checklist.confirm(1, with: .source)
        progress.begin(2)
        progress.checklist.confirm(2, with: .foreground)
        progress.begin(3)
        try export(ChecklistView(progress: progress), to: directory.appendingPathComponent("Checklist.png"))
        session.taskRunning = true
        session.activeStep = progress
        session.taskActivity = "Entering text in Practice Notebook…"
        try export(hud, to: directory.appendingPathComponent("TaskHUD.png"))
        session.activeStep = nil
        session.taskRunning = false
        session.taskActivity = ""
        let start = Date(timeIntervalSince1970: 1_782_958_320)
        let first = SpeechTimecode(sequence: 12, start: start, end: start + 5.52, estimated: false)
        let update = SpeechTimecode(sequence: 13, start: start + 8.24, end: start + 10.81, estimated: false)
        var record = TaskMemoryRecord(.init("Read the forecast, put it in a note, then circle the temperature.",
                                           voice: true, speech: first))
        record.inputs.append(.init("Actually, use one sentence in the same note.", voice: true, speech: update, steps: [3]))
        var checked = progress
        checked.checklist.confirm(3, with: .textReadBack)
        checked.begin(4)
        checked.checklist.confirm(4, with: .overlay)
        record.update(state: .verified, reply: "I wrote the forecast in Practice Notebook and circled 19°C.",
                      app: "Practice Notebook", progress: checked, keys: [], at: start + 22)
        var second = TaskMemoryRecord(.init("Which forecast did we use last time?", voice: false, time: start - 100))
        second.update(state: .answered, reply: "The harbor forecast.", app: nil, progress: nil, keys: [], at: start - 98)
        var third = TaskMemoryRecord(.init("Open the tide chart and find the next high tide.", voice: true, time: start - 5500))
        third.update(state: .blocked, reply: "The chart is offline.", app: "Forecast Reader", progress: nil,
                     keys: [], at: start - 5490)
        try export(TaskMemoryView(memory: memory, commands: commands, session: session, initialEntries: [record, second, third])
            .frame(width: 940, height: 650), to: directory.appendingPathComponent("Memory.png"))
        for provider in [ModelProvider.chatGPT, .anthropic, .openAI] {
            session.selectProvider(provider)
            try export(ProviderSettings(session: session, check: VideoCheck())
                .padding(24).frame(width: 1000).background(Color(white: 0.11))
                .tint(Color(red: 0.44, green: 0.95, blue: 0.78)),
                       to: directory.appendingPathComponent(provider.rawValue + ".png"))
        }
        session.selectProvider(.compatible)
        session.selectDecisionService(.typeSafe)
        session.decisions.enabled = true
        try export(DecisionModelSettings(session: session, commands: commands)
            .padding(24).frame(width: 1000).background(Color(white: 0.11))
            .tint(Color(red: 0.44, green: 0.95, blue: 0.78)),
            to: directory.appendingPathComponent("Jev.png"))
        #if DEBUG
        let screen = NSRect(x: 0, y: 0, width: 1496, height: 930)
        func exportVoice(_ file: String) throws {
            let size = VoicePanel.size(for: voice, inputs: inputs, in: screen)
            try export(ListeningView(voice: voice, inputs: inputs)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 21)),
                       to: directory.appendingPathComponent(file))
        }
        inputs.setMicrophone(true)
        let cycle = voice.beginSimulatedUtterance()
        voice.meter(0.46, id: cycle)
        voice.receive("Read today’s forecast for North Quay. Put the temperature, conditions and wind speed in one short note in Practice Notebook, then highlight the temperature so I can check it.", final: false, id: cycle)
        try exportVoice("Listening.png")
        inputs.setMicrophone(false)
        try exportVoice("Muted.png")
        #endif
        let log = LiveLog()
        let id = log.nextTrace()
        let goal = "Read the forecast and write the temperature, conditions and wind speed in a new note."
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        log.record(.voice, "Final transcript", goal, trace: id,
                   speech: .init(sequence: 1, start: t, end: t + 5.5, estimated: false))
        log.record(.input, "Voice command", goal, trace: id)
        log.record(.decision, "Task plan", "Read the forecast · Write a note · Check the result", trace: id)
        log.record(.model, "Reading Mac controls", "Forecast Reader · Today", trace: id)
        log.record(.decision, "Kept source text", "Forecast Reader · 1 source for this task", trace: id)
        log.record(.action, "Open Practice Notebook", "Blank note", trace: id)
        log.record(.action, "Entered text", "North Quay · 19°C, partly cloudy. Wind 27 km/h.", trace: id,
                   context: ["Step 2 of 3 · Write a note", "Practice Notebook · New note", "Confirmed the text in the editor."])
        log.record(.decision, "Checklist complete", "3 of 3 verified", trace: id,
                   context: ["✓ 1. Read the forecast · Source captured", "✓ 2. Write a note · Text read back",
                             "✓ 3. Check the result · Outcome checked"])
        let write = try XCTUnwrap(log.entries.last)
        log.record(.response, "Task reply", "I added the forecast to your new note.", trace: id)
        try export(LogEventDetail(log: log, entry: write, showTrace: { _ in }).frame(width: 720, height: 570),
                   to: directory.appendingPathComponent("LogDetail.png"))
        try export(LiveLogView(log: log).frame(width: 900, height: 800),
                   to: directory.appendingPathComponent("LiveLog.png"))
        log.record(.voice, "Final transcript", "No, use the other window.", trace: log.nextTrace(),
                   speech: .init(sequence: 2, start: t + 7.32, end: t + 9.15, estimated: false))
        log.record(.voice, "Final transcript", "Then write a full report about what you found.", trace: log.nextTrace(),
                   speech: .init(sequence: 3, start: t + 10.32, end: t + 13.45, estimated: false))
        log.record(.voice, "Partial transcript", "And add the wind speed", trace: log.nextTrace(),
                   speech: .init(sequence: 4, start: t + 15.4, end: t + 17.7, estimated: true))
        try export(LiveLogView(log: log, transcriptOnly: true).frame(width: 900, height: 550),
                   to: directory.appendingPathComponent("Transcript.png"))
        let sample = WallpaperFixture.image()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(sample.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("Twilight.png"))
        let review = WallpaperReviewView(image: sample, filename: "Twilight.png", display: "Main display",
                                         aspectRatio: 16 / 9, onCancel: {}, onConfirm: {})
        try export(review, to: directory.appendingPathComponent("Wallpaper.png"))
        // Render the note on our own artwork, with no live desktop pixels or window ordering.
        let note = Image(nsImage: sample).resizable().frame(width: 960, height: 540)
            .overlay(alignment: .top) {
                ScreenNoteView(text: "Check the build before you ship", color: .amber)
                    .padding(.top, 18)
            }
        try export(note, to: directory.appendingPathComponent("ScreenNote.png"))
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.observing)
        XCTAssertNil(session.frames.image)
    }

    @MainActor
    private func export<V: View>(_ view: V, to file: URL) throws {
        let content = view
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.displayScale, 2)
            .transaction { $0.disablesAnimations = true }
        // AppKit draws the hosted native fields and switches directly into our bitmap.
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: .darkAqua)
        let fit = host.fittingSize
        let size = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(host.window)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: file, options: .atomic)
    }
}
#endif
