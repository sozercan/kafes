import CKafes
import CoreGraphics

extension KafesRect {
    func offset(dx: Int32, dy: Int32) -> KafesRect {
        KafesRect(x: x &+ dx, y: y &+ dy, width: width, height: height)
    }
}

/// Keeps the desktop Windows has apart from the one that fits the Mac's displays. Windows
/// may answer a request late, or keep the size it has and answer nothing.
struct DesktopRequest {
    /// The size Windows last reported.
    var size: KafesRect
    private(set) var wanted: DesktopGeometry
    /// The size the connection was made for. Asking again would only make another.
    private var attempted: KafesRect?

    init(_ geometry: DesktopGeometry) {
        size = geometry.pixelBounds
        wanted = geometry
        attempted = geometry.pixelBounds
    }

    /// Whether Windows has to be asked for this desktop.
    mutating func want(_ geometry: DesktopGeometry) -> Bool {
        // An answer to an earlier request can still come.
        let bounds = geometry.pixelBounds
        let changed = bounds != wanted.pixelBounds
        wanted = geometry
        if changed { attempted = nil }
        return changed || (bounds != size && bounds != attempted)
    }

    /// The connection is made again, because Windows did not resize the one it had.
    mutating func reconnectingToResize() { attempted = wanted.pixelBounds }

    /// The desktop to follow, once Windows has it. When Windows chose another size for a new
    /// connection, that covers the `main` display and what fits next to it.
    func granted(main: CGRect) -> DesktopGeometry? {
        if wanted.pixelBounds == size { return wanted }
        guard attempted == wanted.pixelBounds else { return nil }
        let height = CGFloat(size.height) / wanted.scale
        return DesktopGeometry(screenFrame: CGRect(x: main.minX, y: main.maxY - height,
                                                   width: CGFloat(size.width) / wanted.scale, height: height),
                               scale: wanted.scale)
    }
}

/// Maps between the session desktop, in pixels from its top-left corner, and the Mac
/// displays, in AppKit screen points from the bottom-left corner of the primary display.
struct DesktopGeometry: Codable, Equatable {
    /// RDP limits a desktop to this many pixels each way.
    static let maxPixels = 8192

    /// The frame around the displays in screen points.
    let screenFrame: CGRect
    /// Pixels per point.
    let scale: CGFloat

    /// One desktop around `displays`, the main one first. A display that would make it too
    /// large for RDP is left out. `scale` is the session's, which stays the same while its
    /// displays change; a new session is as sharp as the sharpest display, if that fits.
    static func covering(_ displays: [(frame: CGRect, scale: CGFloat)], scale: CGFloat? = nil) -> DesktopGeometry? {
        guard let main = displays.first else { return nil }
        let fits = { (frame: CGRect, scale: CGFloat) in
            max(frame.width, frame.height) * scale <= CGFloat(maxPixels)
        }
        let all = displays.reduce(main.frame) { $0.union($1.frame) }
        let sharpest = displays.map(\.scale).max() ?? main.scale
        let scale = scale ?? (fits(all, sharpest) ? sharpest : main.scale)
        // Even the main display can be too large. Windows then gets what fits from its top left.
        let limit = CGFloat(maxPixels) / scale
        let size = CGSize(width: min(main.frame.width, limit), height: min(main.frame.height, limit))
        let fitting = CGRect(x: main.frame.minX, y: main.frame.maxY - size.height, width: size.width, height: size.height)
        let frame = displays.dropFirst().reduce(fitting) {
            let larger = $0.union($1.frame)
            return fits(larger, scale) ? larger : $0
        }
        return DesktopGeometry(screenFrame: frame, scale: scale)
    }

    /// The session desktop size: the displays at the session's scale.
    var pixelSize: (width: UInt16, height: UInt16) {
        // RDP requires an even width.
        let width = min(Int((screenFrame.width * scale).rounded(.down)), Self.maxPixels) & ~1
        let height = min(Int((screenFrame.height * scale).rounded(.down)), Self.maxPixels)
        return (UInt16(max(width, 0)), UInt16(max(height, 0)))
    }

    /// How far a place on the Mac's displays is from where it was on the `old` desktop, in pixels.
    func offset(from old: DesktopGeometry) -> (dx: Int32, dy: Int32) {
        (Int32(clamping: Int64(((old.screenFrame.minX - screenFrame.minX) * scale).rounded())),
         Int32(clamping: Int64(((screenFrame.maxY - old.screenFrame.maxY) * scale).rounded())))
    }

    var pixelBounds: KafesRect {
        let size = pixelSize
        return KafesRect(x: 0, y: 0, width: UInt32(size.width), height: UInt32(size.height))
    }

    /// Windows display scaling in percent.
    var scalePercent: UInt32 {
        UInt32((scale * 100).rounded())
    }

    /// The screen rectangle of a desktop rectangle.
    func screenRect(for rect: KafesRect) -> CGRect {
        let width = CGFloat(rect.width) / scale
        let height = CGFloat(rect.height) / scale
        return CGRect(
            x: screenFrame.minX + CGFloat(rect.x) / scale,
            y: screenFrame.maxY - CGFloat(rect.y) / scale - height,
            width: width,
            height: height
        )
    }

    /// The desktop pixel under a screen point, clamped to the desktop.
    func desktopPoint(for point: CGPoint) -> (x: UInt16, y: UInt16) {
        let size = pixelSize
        let x = ((point.x - screenFrame.minX) * scale).rounded(.down)
        let y = ((screenFrame.maxY - point.y) * scale).rounded(.down)
        return (
            UInt16(min(max(x, 0), CGFloat(max(Int(size.width) - 1, 0)))),
            UInt16(min(max(y, 0), CGFloat(max(Int(size.height) - 1, 0))))
        )
    }

    /// The desktop rectangle of a screen rectangle, clipped to the desktop.
    func desktopRect(for rect: CGRect) -> KafesRect {
        let clipped = rect.intersection(screenFrame)
        guard !clipped.isNull, !clipped.isEmpty else {
            return KafesRect(x: 0, y: 0, width: 0, height: 0)
        }
        return KafesRect(
            x: Int32(((clipped.minX - screenFrame.minX) * scale).rounded()),
            y: Int32(((screenFrame.maxY - clipped.maxY) * scale).rounded()),
            width: UInt32((clipped.width * scale).rounded()),
            height: UInt32((clipped.height * scale).rounded())
        )
    }
}
