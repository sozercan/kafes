import CKafes
import CoreGraphics

/// Maps between the session desktop, in pixels from its top-left corner, and one Mac
/// display, in AppKit screen points from the bottom-left corner of the primary display.
struct DesktopGeometry: Codable, Equatable {
    /// The display's frame in screen points.
    let screenFrame: CGRect
    /// Pixels per point.
    let scale: CGFloat

    /// The session desktop size: the display at its backing resolution.
    var pixelSize: (width: UInt16, height: UInt16) {
        // RDP limits a desktop to 8192 pixels and requires an even width.
        let width = min(Int((screenFrame.width * scale).rounded(.down)), 8192) & ~1
        let height = min(Int((screenFrame.height * scale).rounded(.down)), 8192)
        return (UInt16(max(width, 0)), UInt16(max(height, 0)))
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
