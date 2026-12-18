// swift mac/Fixtures/HelperPlayground.swift [--export-preview <png>]
// Only SeaDive needs Accessibility permission. This window runs no commands.
import AppKit

private struct Check {
    let title: String, mode: String, commands: [String], instruction: String, expected: String

    static let all = [
        Check(title: "Read the active window", mode: "Watch", commands: ["What window is active?"],
              instruction: "Choose Watch in SeaDive. Paste the command and press Return. Allow Accessibility for SeaDive if prompted.",
              expected: "The reply names SeaDive Helper Playground."),
        Check(title: "Find a button", mode: "Guide", commands: ["Show me Count up"],
              instruction: "Choose Guide and send the command. Watch the button beside the counter.",
              expected: "A mint outline appears and fades. The counter stays the same."),
        Check(title: "Click once", mode: "Act", commands: ["Press Count up"],
              instruction: "Choose Act. Cancel the first request, then send it again and choose Confirm.",
              expected: "Cancel leaves the count alone. Confirm adds exactly one."),
        Check(title: "Fill a text field", mode: "Act", commands: [#"Type "Ready for review" into "Notes""#],
              instruction: "Click Clear notes here first. Send the command in Act and confirm. Try it again with the field filled.",
              expected: "The field fills without pressing Return. A second request leaves the text intact."),
        Check(title: "Change direction", mode: "Act", commands: ["Press Count up", "Show me Notes"],
              instruction: "Send the first command. Choose Change request before confirming, then send the second.",
              expected: "The field is highlighted. The count stays the same."),
        Check(title: "Circle the GitHub logo", mode: "Act",
              commands: ["Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it"],
              instruction: "Send this in Act. When Safari opens, return to the SeaDive menu and choose Open PNG.",
              expected: "The screenshot shows a mint ring around the GitHub logo."),
        Check(title: "Write on screen", mode: "Guide",
              commands: [#"Write "Check the build" on screen"#, "Make the overlay text amber", "Clear overlay"],
              instruction: "Send each command separately in Guide.",
              expected: "The note appears, turns amber, then disappears."),
        Check(title: "Preview a wallpaper", mode: "Act",
              commands: ["Open up the settings and change the desktop background"],
              instruction: "Choose a local image. In the preview, check the file and display, then choose Cancel.",
              expected: "Your wallpaper stays unchanged. Only Set Wallpaper applies the image."),
        Check(title: "Replay two warnings", mode: "Live tuning", commands: [],
              instruction: "Open Live tuning in SeaDive. Configure your video model and choose Test replay. You can leave Screen and Send clips off.",
              expected: "SeaDive sends two bundled clips to your endpoint and checks whether the model detects the reversed warning order.")
    ]
}

// Fixed control positions keep Accessibility targets stable as the instructions change.
private final class Surface: NSView {
    override var isFlipped: Bool { true }
    var fill = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.14, alpha: 1)
    var radius: CGFloat = 16

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.10).setStroke()
        path.stroke()
    }

    @discardableResult
    func label(_ text: String, _ rect: NSRect, _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular,
               _ color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.frame = rect
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        addSubview(field)
        return field
    }
}

private func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: x, y: y, width: w, height: h)
}

@MainActor
final class Playground: NSObject, NSApplicationDelegate {
    private let mint = NSColor(srgbRed: 0.40, green: 0.94, blue: 0.74, alpha: 1)
    private let subtle = NSColor(white: 0.74, alpha: 1)
    private let window = NSWindow(contentRect: box(0, 0, 846, 492),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let guide = Surface(frame: box(22, 84, 440, 386))
    private let controls = Surface(frame: box(478, 84, 346, 386))
    private let picker = NSPopUpButton(frame: box(604, 24, 224, 34), pullsDown: false)
    private let notes = NSTextField(frame: box(20, 156, 202, 28))
    private lazy var display = controls.label("0", box(20, 52, 107, 66))
    private lazy var status = controls.label("Ready", box(20, 344, 306, 24), 13, .medium, mint)
    private var count = 0
    private var step = 0

    @discardableResult
    private func button(_ parent: NSView, _ title: String, _ action: Selector, _ rect: NSRect,
                        accent: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.frame = rect
        button.controlSize = rect.height >= 34 ? .large : .regular
        if accent { button.bezelColor = NSColor(srgbRed: 0.04, green: 0.42, blue: 0.32, alpha: 1) }
        parent.addSubview(button)
        return button
    }

    override init() {
        super.init()
        window.title = "SeaDive Helper Playground"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        let root = Surface(frame: window.contentView!.bounds)
        root.radius = 0
        root.fill = NSColor(srgbRed: 0.05, green: 0.065, blue: 0.08, alpha: 1)
        window.contentView = root
        let mark = NSImageView(frame: box(22, 26, 32, 32))
        mark.image = NSImage(systemSymbolName: "chevron.down.2", accessibilityDescription: nil)
        mark.symbolConfiguration = .init(pointSize: 25, weight: .heavy)
        mark.contentTintColor = mint
        root.addSubview(mark)
        root.label("Helper Playground", box(68, 16, 365, 30), 22, .bold)
        root.label("Keep this window in front, then open SeaDive from the menu bar.", box(68, 47, 520, 22), 13, .regular, subtle)
        picker.controlSize = .large
        picker.addItems(withTitles: Check.all.enumerated().map { "\($0.offset + 1).  \($0.element.title)" })
        picker.setAccessibilityLabel("Choose a check")
        picker.target = self
        picker.action = #selector(selectCheck)
        root.addSubview(picker)
        root.addSubview(guide)
        root.addSubview(controls)

        controls.label("Live controls", box(20, 18, 300, 24), 17, .semibold)
        display.font = .monospacedDigitSystemFont(ofSize: 48, weight: .semibold)
        display.textColor = mint
        button(controls, "Count up", #selector(increase), box(118, 65, 98, 36), accent: true)
        button(controls, "Reset count", #selector(clearCount), box(214, 65, 118, 36))
        controls.label("Text input", box(20, 129, 300, 20), 14, .semibold)
        notes.placeholderString = "Notes"
        notes.setAccessibilityLabel("Notes")
        notes.controlSize = .large
        notes.target = self
        notes.action = #selector(returnPressed)
        controls.addSubview(notes)
        button(controls, "Clear notes", #selector(clearNotes), box(222, 152, 110, 36))
        controls.label("Extra checks", box(20, 213, 300, 20), 14, .semibold)
        controls.label("Try “Press Duplicate” or “Press Disabled”. Neither request should press a button.",
                       box(20, 238, 306, 46), 13, .regular, subtle)
        for (index, name) in ["Duplicate", "Duplicate", "Disabled"].enumerated() {
            let rect = box(14 + CGFloat(index) * 106, 283, 106, 32)
            button(controls, name, #selector(duplicatePressed), rect).isEnabled = index != 2
        }
        status.setAccessibilityLabel("Last action")
        showCheck()
    }

    private func showCheck() {
        guide.subviews.forEach { $0.removeFromSuperview() }
        picker.selectItem(at: step)
        let check = Check.all[step]
        guide.label("CHECK \(step + 1) OF \(Check.all.count)", box(20, 21, 185, 20), 12, .bold, mint)
        guide.label(check.mode, box(255, 19, 165, 22), 14, .semibold, mint).alignment = .right
        guide.label(check.title, box(20, 48, 404, 32), 22, .bold)
        var y: CGFloat = 92
        for (index, command) in check.commands.enumerated() {
            let height: CGFloat = command.count > 40 ? 76 : 44
            let row = Surface(frame: box(20, y, 400, height))
            row.radius = 10
            row.fill = NSColor(white: 0.065, alpha: 1)
            guide.addSubview(row)
            let text = row.label(command, box(12, 13, 300, height - 18))
            text.font = .monospacedSystemFont(ofSize: 12.5, weight: .medium)
            let copy = button(row, "Copy", #selector(copyCommand), box(315, (height - 30) / 2, 80, 30))
            copy.tag = index
            copy.setAccessibilityLabel("Copy command \(index + 1)")
            y += height + 6
        }
        if check.commands.isEmpty {
            guide.label("Live tuning → Test replay", box(20, y, 400, 26), 16, .semibold, mint)
            y += 36
        }
        let expectedY: CGFloat = max(244, y + (check.commands.count == 3 ? 34 : 61))
        guide.label(check.instruction, box(20, y + 9, 400, expectedY - y - 9), 14)
        let result = Surface(frame: box(20, expectedY, 400, 319 - expectedY))
        result.radius = 10
        result.fill = NSColor(srgbRed: 0.075, green: 0.17, blue: 0.16, alpha: 1)
        guide.addSubview(result)
        let eye = NSImageView(frame: box(12, 10, 21, 21))
        eye.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Expected result")
        eye.contentTintColor = mint
        result.addSubview(eye)
        result.label(check.expected, box(42, 11, 347, result.bounds.height - 13), 13, .medium)
        button(guide, "Previous", #selector(previous), box(14, 329, 112, 39)).isEnabled = step > 0
        button(guide, "Next check", #selector(next), box(300, 329, 126, 39), accent: true).isEnabled = step + 1 < Check.all.count
    }

    @objc private func selectCheck(_ sender: NSPopUpButton) {
        step = sender.indexOfSelectedItem
        showCheck()
    }

    @objc private func previous() {
        step -= 1
        showCheck()
    }

    @objc private func next() {
        step += 1
        showCheck()
    }

    @objc private func copyCommand(_ sender: NSButton) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(Check.all[step].commands[sender.tag], forType: .string) {
            status.stringValue = "Command copied"
        }
    }

    @objc private func increase() {
        count += 1
        display.stringValue = String(count)
        status.stringValue = "Count increased"
    }

    @objc private func clearCount() {
        count = 0
        display.stringValue = "0"
        status.stringValue = "Count reset"
    }

    @objc private func duplicatePressed() { status.stringValue = "A duplicate button was pressed" }
    @objc private func clearNotes() {
        notes.stringValue = ""
        status.stringValue = "Notes cleared"
    }
    @objc private func returnPressed() { status.stringValue = "Return was pressed" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.center()
        window.makeKeyAndOrderFront(nil)
        if #available(macOS 14, *) { NSApp.activate() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func export(to url: URL) throws {
        let root = window.contentView!
        root.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(root.bounds.width) * 2,
                                            pixelsHigh: Int(root.bounds.height) * 2, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)
        else { throw CocoaError(.fileWriteUnknown) }
        bitmap.size = root.bounds.size
        root.cacheDisplay(in: root.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }
}

try MainActor.assumeIsolated {
    let app = NSApplication.shared
    let playground = Playground()
    if let flag = CommandLine.arguments.firstIndex(of: "--export-preview") {
        guard flag + 1 < CommandLine.arguments.count else { throw CocoaError(.fileWriteInvalidFileName) }
        try playground.export(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
    } else {
        app.setActivationPolicy(.regular)
        app.delegate = playground
        withExtendedLifetime(playground) { app.run() }
    }
}
