import AppKit
import XCTest

@testable import Kafes

final class ConnectWindowTests: XCTestCase {
    func testClipboardOptInIsLimitedToTheChosenHost() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ClipboardMode.saved(for: "Office", defaults: defaults), .text)
        ClipboardMode.full.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .full)
        XCTAssertEqual(ClipboardMode.saved(for: "Office:3390", defaults: defaults), .text)
        ClipboardMode.off.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .off)
    }

    /// Every control stays inside the window, even with a long error message.
    func testControlsFitInsideTheWindow() throws {
        let controller = ConnectWindowController()
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        controller.show(status: String(repeating: "The disconnection was initiated by the server. ", count: 3))
        content.layoutSubtreeIfNeeded()

        var controls: [NSView] = []
        func collect(_ view: NSView) {
            if view is NSControl { controls.append(view) }
            view.subviews.forEach(collect)
        }
        collect(content)
        XCTAssertGreaterThan(controls.count, 8)
        for control in controls where !control.isHiddenOrHasHiddenAncestor {
            // Alignment rects, not frames: a push button's frame includes bezel
            // padding whose size depends on the macOS version.
            let superview = try XCTUnwrap(control.superview)
            let frame = superview.convert(control.alignmentRect(forFrame: control.frame), to: content)
            XCTAssertTrue(
                content.bounds.insetBy(dx: 19, dy: 19).contains(frame),
                "\(type(of: control)) at \(frame) is outside \(content.bounds)"
            )
        }

        // KAFES_SNAPSHOT=/path/to.png saves a picture of the window for a look by eye.
        if let path = ProcessInfo.processInfo.environment["KAFES_SNAPSHOT"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
