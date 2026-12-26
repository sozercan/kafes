import UIKit
import XCTest
@testable import Kafes

/// With a pasteboard of its own, which iOS lets an app read without a question.
@MainActor
final class SharedPasteboardTests: XCTestCase {
    private final class Session: ClipboardSession {
        var offers: [[Bool]] = []
        var answers: [Data?] = []
        var events: [ClipboardEvent] = []

        func offerClipboard(text: Bool, image: Bool) { offers.append([text, image]) }
        func answerClipboard(_ data: Data?) { answers.append(data) }
        func nextClipboardEvent() -> ClipboardEvent? { events.isEmpty ? nil : events.removeFirst() }
    }

    private func withPasteboard(images: Bool = true, _ body: (Session, UIPasteboard, SharedPasteboard) throws -> Void) rethrows {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let session = Session()
        try body(session, pasteboard, SharedPasteboard(session: session, sharesImages: images, pasteboard: pasteboard))
    }

    private var picture: UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { $0.fill(CGRect(x: 0, y: 0, width: 2, height: 2)) }
    }

    func testWindowsHearsOfEachCopyOnce() {
        withPasteboard { session, pasteboard, shared in
            XCTAssertEqual(session.offers, [[false, false]])
            pasteboard.string = "a"
            shared.offer()
            shared.offer()
            XCTAssertEqual(session.offers, [[false, false], [true, false]])
            pasteboard.image = picture
            shared.offer()
            XCTAssertEqual(session.offers.last, [false, true])
        }
        withPasteboard(images: false) { session, pasteboard, shared in
            pasteboard.image = picture
            shared.offer()
            XCTAssertEqual(session.offers.last, [false, false])
        }
    }

    func testWindowsPastesWhatItWasTold() throws {
        try withPasteboard { session, pasteboard, shared in
            pasteboard.string = "a"
            session.events = [.textWanted]
            shared.update()
            XCTAssertEqual(session.answers, [Data("a".utf8)])
            pasteboard.image = picture
            session.events = [.imageWanted]
            shared.update()
            let png = try XCTUnwrap(session.answers.last ?? nil)
            XCTAssertNotNil(UIImage(data: png))
        }
    }

    func testAPhotoArrivesUpright() throws {
        try withPasteboard { session, pasteboard, shared in
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let wide = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20)) }
            let photo = UIImage(cgImage: try XCTUnwrap(wide.cgImage), scale: 1, orientation: .right)
            pasteboard.setData(try XCTUnwrap(photo.jpegData(compressionQuality: 1)), forPasteboardType: "public.jpeg")
            session.events = [.imageWanted]
            shared.update()
            let sent = try XCTUnwrap(UIImage(data: try XCTUnwrap(session.answers.last ?? nil))?.cgImage)
            XCTAssertEqual([sent.width, sent.height], [20, 40])
        }
    }

    func testACopyInWindowsWaitsWhileTheAppIsAway() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let session = Session()
        var isAway = false
        let shared = SharedPasteboard(session: session, sharesImages: true, pasteboard: pasteboard, isAway: { isAway })
        for copiesHere in [false, true] {
            pasteboard.string = "before"
            shared.look()
            isAway = true
            session.events = [.text(Data("first".utf8)), .textWanted, .text(Data("from Windows".utf8))]
            shared.update()
            XCTAssertEqual(session.answers, [nil], "iOS would not let it read")
            XCTAssertEqual(pasteboard.string, "before")
            if copiesHere { pasteboard.string = "newer" }
            isAway = false
            // Either can come first.
            if copiesHere { shared.update() }
            shared.look()
            XCTAssertEqual(pasteboard.string, copiesHere ? "newer" : "from Windows")
            session.answers = []
        }
    }

    func testACopyInWindowsDoesNotComeBack() {
        withPasteboard { session, pasteboard, shared in
            session.events = [.text(Data("b".utf8))]
            shared.update()
            XCTAssertEqual(pasteboard.string, "b")
            session.events = [.image(picture.pngData()!)]
            shared.update()
            XCTAssertTrue(pasteboard.hasImages)
            shared.offer()
            XCTAssertEqual(session.offers, [[false, false]])
        }
    }
}
