// Two standalone sample apps for exercising the full desktop loop.
// The forecast is deliberately drawn, with no static text nodes. Both
// forecast windows share their bounds, but have different titles and data.
// Practice Notebook is an in-memory AppKit text editor. It never saves to disk.
import AppKit

@MainActor
private func label(
  _ value: String, x: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: NSColor,
  tracking: CGFloat = 0
) {
  (value as NSString).draw(
    at: CGPoint(x: x, y: y),
    withAttributes: [
      .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink,
      .kern: tracking,
    ])
}
private func paint(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
  NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
}
final class WeatherCard: NSView {
  let activeCard: Bool
  init(_ current: Bool) {
    activeCard = current
    super.init(frame: .init(x: 0, y: 0, width: 604, height: 326))
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    let sky = NSGradient(starting: paint(0.13, 0.29, 0.43), ending: paint(0.20, 0.47, 0.62))!
    sky.draw(in: bounds, angle: 33)
    label(
      activeCard ? "North Quay" : "Valley", x: 34, y: 246, size: 35, weight: .semibold, ink: .white)
    label(
      activeCard ? "TODAY" : "YESTERDAY", x: 36, y: 217, size: 14, weight: .bold,
      ink: paint(0.75, 0.92, 1.0), tracking: 2.2)
    let sun = NSBezierPath(ovalIn: CGRect(x: 473, y: 191, width: 93, height: 93))
    paint(1, 0.85, 0.47).setFill()
    sun.fill()
    if activeCard {
      paint(0.91, 0.97, 1).setFill()
      NSBezierPath(
        roundedRect: NSRect(x: 404, y: 157, width: 151, height: 54), xRadius: 27, yRadius: 27
      ).fill()
      NSBezierPath(ovalIn: CGRect(x: 432, y: 167, width: 82, height: 82)).fill()
      NSBezierPath(ovalIn: CGRect(x: 487, y: 165, width: 65, height: 65)).fill()
    }
    label(
      activeCard ? "19°C" : "31°C", x: 31, y: 108, size: 80, weight: .light, ink: .white,
      tracking: -2)
    label(
      activeCard ? "Partly cloudy" : "Sunny", x: 221, y: 121, size: 27, weight: .regular,
      ink: .white)
    NSColor.white.withAlphaComponent(0.28).setFill()
    CGRect(x: 35, y: 92, width: 535, height: 1).fill()
    label("Wind speed", x: 36, y: 35, size: 22, weight: .regular, ink: paint(0.85, 0.92, 0.98))
    label(
      activeCard ? "27 km/h" : "8 km/h", x: 462, y: 34, size: 24, weight: .semibold, ink: .white)
  }
}

final class Notebook: NSView {
  let text = NSTextView(frame: .init(x: 26, y: 20, width: 552, height: 214))
  override init(frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(false)
    text.isEditable = true
    text.isRichText = false
    text.drawsBackground = false
    text.textColor = paint(0.93, 0.96, 0.98)
    text.insertionPointColor = paint(0.49, 0.99, 0.79)
    text.font = NSFont.systemFont(ofSize: 24)
    text.textContainerInset = NSSize(width: 5, height: 8)
    text.setAccessibilityLabel("Note body")
    addSubview(text)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    paint(0.105, 0.141, 0.168).setFill()
    bounds.fill()
    label("Notebook", x: 34, y: 255, size: 30, weight: .semibold, ink: .white)
    label(
      "LOCAL", x: 497, y: 263, size: 14, weight: .bold, ink: paint(0.49, 0.99, 0.79), tracking: 2)
    NSColor.white.withAlphaComponent(0.17).setFill()
    CGRect(x: 35, y: 236, width: 535, height: 1).fill()
  }
}
@MainActor final class TestApp: NSObject, NSApplicationDelegate {
  var windows = [NSWindow]()
  let reader = Bundle.main.bundleIdentifier?.hasSuffix("Reader") == true
  var appName: String { reader ? "Forecast Reader" : "Practice Notebook" }
  func applicationDidFinishLaunching(_ note: Notification) {
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let menu = NSMenu()
    let app = NSMenu(title: appName)
    app.addItem(
      withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let m = NSMenuItem()
    menu.addItem(m)
    m.submenu = app
    if !reader {
      let file = NSMenu(title: "File")
      file.addItem(withTitle: "New", action: #selector(newNote), keyEquivalent: "n").target = self
      let entry = NSMenuItem()
      menu.addItem(entry)
      entry.submenu = file
    }
    NSApp.mainMenu = menu
    if reader {
      makeWindow(title: "Archive", view: WeatherCard(false))
      makeWindow(title: "Today", view: WeatherCard(true))
    } else {
      newNote()
    }
    NSApp.activate()
  }
  @objc func newNote() {
    let note = Notebook(frame: NSRect(x: 0, y: 0, width: 604, height: 326))
    makeWindow(title: "Note \(windows.count+1)", view: note)
    windows.last?.makeFirstResponder(note.text)
  }
  func makeWindow(title: String, view: NSView) {
    let area = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1320, height: 800)
    let x = reader ? max(area.minX + 8, area.midX - 626) : min(area.maxX - 612, area.midX + 22)
    let frame = NSRect(x: x, y: max(area.minY + 8, area.midY - 190), width: 604, height: 326)
    let window = NSWindow(
      contentRect: frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered,
      defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    window.contentView = view
    windows.append(window)
    window.makeKeyAndOrderFront(nil)
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
@main
enum Demo {
  @MainActor static func main() {
    let app = NSApplication.shared
    let delegate = TestApp()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
