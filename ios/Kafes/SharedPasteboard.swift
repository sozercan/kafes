import CKafes
import UIKit
import UniformTypeIdentifiers

/// The clipboard of a connection.
@MainActor
protocol ClipboardSession: AnyObject {
    func offerClipboard(text: Bool, image: Bool)
    /// nil if there is nothing to paste.
    func answerClipboard(_ data: Data?)
    func nextClipboardEvent() -> ClipboardEvent?
}

/// Shares what is copied with Windows. iOS asks the user before an app may read what another
/// one copied, so this reads it only when a program in Windows pastes it.
@MainActor
final class SharedPasteboard {
    private let session: any ClipboardSession
    private let pasteboard: UIPasteboard
    private let sharesImages: Bool
    /// The pasteboard as Windows last heard of it, or as it was filled from there.
    private var seen = -1
    private var isFilling = false
    /// iOS lets an app in the background neither read nor change the pasteboard.
    private let isAway: () -> Bool
    /// What was copied in Windows meanwhile.
    private var held: ClipboardEvent?
    private var observers: [NSObjectProtocol] = []

    init(session: any ClipboardSession, sharesImages: Bool, pasteboard: UIPasteboard = .general,
         isAway: @escaping () -> Bool = { UIApplication.shared.applicationState == .background }) {
        self.isAway = isAway
        self.session = session
        self.sharesImages = sharesImages
        self.pasteboard = pasteboard
        // iOS reports changes only while the app is in front, so also look when it comes back.
        for name in [UIPasteboard.changedNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.look() }
            })
        }
        offer()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Also after the app was away.
    func look() {
        if let held, !isFilling, !isAway() {
            self.held = nil
            // Not over something that the user copied here since.
            if pasteboard.changeCount == seen { put(held) }
        }
        offer()
    }

    /// Tells Windows what kind of thing there is. This does not read it, so iOS does not ask.
    func offer() {
        guard !isFilling, !isAway(), pasteboard.changeCount != seen else { return }
        seen = pasteboard.changeCount
        session.offerClipboard(text: pasteboard.hasStrings || pasteboard.hasURLs, image: sharesImages && pasteboard.hasImages)
    }

    /// Does what the core asks for.
    func update() {
        // The core drops what is older than the last copy, so it has to know of that one.
        offer()
        while let event = session.nextClipboardEvent() {
            switch event {
            case .textWanted where isAway(), .imageWanted where isAway(): session.answerClipboard(nil)
            case .textWanted: session.answerClipboard(current { pasteboard.string ?? pasteboard.url?.absoluteString }.map { Data($0.utf8) })
            case .imageWanted: session.answerClipboard(current { pasteboard.image.flatMap { Self.upright($0).pngData() } })
            case .text, .image:
                held = isAway() ? event : nil
                if held == nil { put(event) }
            }
        }
    }

    private func put(_ copied: ClipboardEvent) {
        switch copied {
        case let .text(data):
            guard let text = String(data: data, encoding: .utf8) else { break }
            fill { pasteboard.string = text }
        case let .image(png): fill { pasteboard.setData(png, forPasteboardType: UTType.png.identifier) }
        case .textWanted, .imageWanted: break
        }
    }

    /// A photo can be stored on its side, with a note to turn it. That note is lost on the way.
    private static func upright(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    }

    /// iOS tells of the change before this returns, which would offer it to Windows again.
    private func fill(_ write: () -> Void) {
        isFilling = true
        write()
        isFilling = false
        seen = pasteboard.changeCount
    }

    /// Windows must not get something newer than it was told about.
    private func current<Value>(_ read: () -> Value?) -> Value? {
        pasteboard.changeCount == seen ? read() : nil
    }
}

enum ClipboardEvent: Equatable {
    case textWanted, imageWanted
    case text(Data), image(Data)
}

extension CoreSession: ClipboardSession {
    func nextClipboardEvent() -> ClipboardEvent? {
        var body = Data()
        let kind = withUnsafeMutablePointer(to: &body) { body in
            nextClipboardEvent(into: body) { context, bytes, count in
                guard let context, let bytes else { return }
                context.assumingMemoryBound(to: Data.self).pointee = Data(bytes: bytes, count: count)
            }
        }
        switch Int(kind) {
        case KAFES_CLIPBOARD_TEXT_WANTED: return .textWanted
        case KAFES_CLIPBOARD_IMAGE_WANTED: return .imageWanted
        case KAFES_CLIPBOARD_TEXT_COPIED: return .text(body)
        case KAFES_CLIPBOARD_IMAGE_COPIED: return .image(body)
        default: return nil
        }
    }
}
