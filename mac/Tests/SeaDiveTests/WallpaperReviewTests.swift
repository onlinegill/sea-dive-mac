#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import SeaDive

final class WallpaperReviewTests: XCTestCase {
    @MainActor
    func testPreviewFitsTheDisplayShapeOffscreen() async {
        _ = NSApplication.shared
        let image = WallpaperFixture.image()
        for ratio: CGFloat in [16 / 9, 9 / 16, 21 / 9, .nan] {
            let view = WallpaperReviewView(
                image: image, filename: "Lagoon.png", display: "Studio Display", aspectRatio: ratio,
                onCancel: { XCTFail("Unexpected cancel") }, onConfirm: { XCTFail("Unexpected approval") }
            )
            let size = view.previewSize
            XCTAssertEqual(size.width / size.height, ratio.isNaN ? 16 / 9 : ratio, accuracy: 0.001)
            let host = NSHostingView(rootView: view)
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
            XCTAssertGreaterThan(host.bounds.width, size.width)
            XCTAssertGreaterThan(host.bounds.height, size.height)
        }
    }

    @MainActor
    func testOnlyExplicitApprovalSucceedsAndReleasesThePreview() async {
        _ = NSApplication.shared
        enum Action { case approve, cancel, close, stop }
        let image = WallpaperFixture.image()
        let review = WallpaperReview()
        for action in [Action.approve, .cancel, .close, .stop] {
            var window: NSPanel?
            review.present = { [weak review] panel in
                window = panel
                XCTAssertFalse(panel.isVisible)
                guard let host = panel.contentView as? NSHostingView<WallpaperReviewView> else {
                    XCTFail("Missing preview")
                    withUnsafeCurrentTask { $0?.cancel() }
                    return
                }
                let view = host.rootView
                // Dispatch only to this invisible panel. No events enter the system queue.
                if let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: 0, windowNumber: 0, context: nil,
                                                characters: "\r", charactersIgnoringModifiers: "\r",
                                                isARepeat: true, keyCode: 36) {
                    panel.sendEvent(enter)
                    XCTAssertNotNil(panel.contentView)
                }
                switch action {
                case .approve: view.onConfirm()
                case .cancel: view.onCancel()
                case .close:
                    review?.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: panel))
                case .stop: withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let accepted = await Task { @MainActor in
                await review.confirm(image: image, filename: "Lagoon.png",
                                     display: "Studio Display", aspectRatio: 1.6)
            }.value
            XCTAssertEqual(accepted, action == .approve)
            XCTAssertNotNil(window)
            XCTAssertNil(window?.contentView)
            XCTAssertNil(window?.delegate)
        }
    }
}
#endif
