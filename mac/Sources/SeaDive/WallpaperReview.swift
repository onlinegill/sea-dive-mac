import AppKit
import SwiftUI

@MainActor
final class WallpaperReview: NSObject, NSWindowDelegate {
    private var pending: (id: UUID, panel: NSPanel, reply: CheckedContinuation<Bool, Never>)?
    var present: (NSPanel) -> Void = { panel in
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func confirm(image: NSImage, filename: String, display: String, aspectRatio: CGFloat) async -> Bool {
        guard !Task.isCancelled, pending == nil else { return false }
        let id = UUID()
        let approved = await withTaskCancellationHandler {
            await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
                let host = NSHostingView(rootView: WallpaperReviewView(
                    image: image, filename: filename, display: display, aspectRatio: aspectRatio,
                    onCancel: { [weak self] in self?.finish(id, approved: false) },
                    onConfirm: { [weak self] in self?.finish(id, approved: true) }
                ))
                let panel = WallpaperPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
                panel.title = "SeaDive"
                panel.appearance = NSAppearance(named: .darkAqua)
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.level = .floating
                panel.contentView = host
                panel.delegate = self
                pending = (id, panel, reply)
                if Task.isCancelled { finish(id, approved: false) }
                else { present(panel) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(id, approved: false) }
        }
        return approved && !Task.isCancelled
    }

    func windowWillClose(_ notification: Notification) {
        guard let pending, notification.object as? NSPanel === pending.panel else { return }
        finish(pending.id, approved: false, closing: true)
    }

    private func finish(_ id: UUID, approved: Bool, closing: Bool = false) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        request.panel.delegate = nil
        if !closing { request.panel.close() }
        request.panel.contentView = nil
        request.reply.resume(returning: approved)
    }
}

private final class WallpaperPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            switch event.keyCode {
            case 36, 76: return // Ignore Return and keypad Enter from the command field.
            case 53:
                close()
                return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

struct WallpaperReviewView: View {
    let image: NSImage
    let filename: String
    let display: String
    let aspectRatio: CGFloat
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private let mint = Color(red: 0.40, green: 0.92, blue: 0.70)
    var previewSize: CGSize {
        let ratio = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 16 / 9
        return CGSize(width: min(480, 280 * ratio), height: min(280, 480 / ratio))
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title2).foregroundStyle(mint)
                    .frame(width: 40, height: 40)
                    .background(mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Wallpaper preview").font(.title3.bold())
                    Text(verbatim: filename).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(filename)
                }
                Spacer()
                Label("Fill screen", systemImage: "crop").font(.callout)
                    .foregroundStyle(mint).fixedSize()
            }
            VStack(spacing: 0) {
                Image(nsImage: image).resizable().scaledToFill()
                    .frame(width: previewSize.width, height: previewSize.height)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(5)
                    .background(.black, in: RoundedRectangle(cornerRadius: 13))
                    .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.23)))
                    .shadow(color: mint.opacity(0.13), radius: 18, y: 4)
                    .accessibilityLabel("Wallpaper cropped to fit \(display)")
                Rectangle().fill(.gray.gradient).frame(width: 46, height: 13)
                Capsule().fill(.gray).frame(width: 90, height: 3)
            }
            Divider()
            HStack(spacing: 10) {
                Image(systemName: "display").foregroundStyle(mint)
                Text(verbatim: display).fontWeight(.medium)
                    .lineLimit(1).truncationMode(.middle).help(display)
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(action: onConfirm) {
                    Text("Set Wallpaper").fontWeight(.semibold)
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 17).frame(height: 32)
                        .background(mint, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .controlSize(.large)
        }
        .frame(width: 500)
        .padding(22)
        .background(Color(red: 0.054, green: 0.067, blue: 0.078))
        .environment(\.colorScheme, .dark)
    }
}
