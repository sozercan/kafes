import CKafes
import CoreGraphics

/// Windows left a move or resize to the Mac: the user pressed the mouse button on a
/// window's title bar or edge. See `move_size` in `kafes.h`.
struct MoveSizeRequest: Codable, Equatable {
    /// A KAFES_MOVE_SIZE_* value.
    var kind: UInt32
    /// The whole window's size limits, in desktop pixels.
    var minWidth: UInt32
    var minHeight: UInt32
    var maxWidth: UInt32
    var maxHeight: UInt32
}

/// A move or resize in progress: the Mac window follows the pointer, and the server
/// learns the window's new frame when the button comes up.
struct LocalMoveSize {
    private struct Edges {
        var left = false
        var top = false
        var right = false
        var bottom = false
    }

    /// The window's shown part and the whole window, in desktop pixels.
    struct Frames: Equatable {
        /// The whole window, for the server.
        var frame: KafesRect
        /// The part the Mac window shows; `nil` once the window is off the desktop.
        var visible: KafesRect?
    }

    private let edges: Edges
    private let request: MoveSizeRequest
    /// Where the button went down, in screen points.
    private let startPointer: CGPoint
    /// The whole window when the button went down.
    private let startFrame: KafesRect
    /// How far the shown part sat inside the whole window on each side: the invisible
    /// resize borders. A side cut off by the desktop edge counts as having none.
    private let insets: (left: Int64, top: Int64, right: Int64, bottom: Int64)
    private let desktop: KafesRect
    private let scale: CGFloat
    /// Whether the button came up and the server is yet to end the move.
    var released = false

    /// `nil` for a kind the Mac does not track. Rectangles are in desktop pixels; `visible`
    /// is the shown part of `startFrame`, clipped to `desktop`.
    init?(
        _ request: MoveSizeRequest,
        startPointer: CGPoint,
        startFrame: KafesRect,
        visible: KafesRect,
        desktop: KafesRect,
        scale: CGFloat
    ) {
        var edges = Edges()
        switch Int(request.kind) {
        case KAFES_MOVE_SIZE_MOVE:
            edges = Edges(left: true, top: true, right: true, bottom: true)
        case KAFES_MOVE_SIZE_LEFT: edges.left = true
        case KAFES_MOVE_SIZE_RIGHT: edges.right = true
        case KAFES_MOVE_SIZE_TOP: edges.top = true
        case KAFES_MOVE_SIZE_BOTTOM: edges.bottom = true
        case KAFES_MOVE_SIZE_TOP_LEFT: edges = Edges(left: true, top: true)
        case KAFES_MOVE_SIZE_TOP_RIGHT: edges = Edges(top: true, right: true)
        case KAFES_MOVE_SIZE_BOTTOM_LEFT: edges = Edges(left: true, bottom: true)
        case KAFES_MOVE_SIZE_BOTTOM_RIGHT: edges = Edges(right: true, bottom: true)
        default: return nil
        }
        guard scale > 0 else { return nil }
        self.edges = edges
        self.request = request
        self.startPointer = startPointer
        self.startFrame = startFrame
        self.desktop = desktop
        self.scale = scale

        let frame = Self.sides(startFrame)
        let shown = Self.sides(visible)
        let screen = Self.sides(desktop)
        // On a side the desktop cuts off, the shown part ends at the desktop edge, which
        // says nothing about the border.
        let inset = { (frameSide: Int64, shownSide: Int64, desktopSide: Int64, inward: Int64) in
            shownSide == desktopSide && (frameSide - desktopSide) * inward < 0 ? 0 : (shownSide - frameSide) * inward
        }
        insets = (
            left: max(inset(frame.left, shown.left, screen.left, 1), 0),
            top: max(inset(frame.top, shown.top, screen.top, 1), 0),
            right: max(inset(frame.right, shown.right, screen.right, -1), 0),
            bottom: max(inset(frame.bottom, shown.bottom, screen.bottom, -1), 0)
        )
    }

    /// The window with the pointer at `pointer`. A resize keeps it within its size limits.
    func frames(pointer: CGPoint) -> Frames {
        let dx = Int64(((pointer.x - startPointer.x) * scale).rounded())
        // Desktop pixels grow downward; screen points grow upward.
        let dy = Int64(((startPointer.y - pointer.y) * scale).rounded())
        let start = Self.sides(startFrame)
        var (left, top, right, bottom) = start

        let isMove = edges.left && edges.right
        if isMove {
            (left, right, top, bottom) = (left + dx, right + dx, top + dy, bottom + dy)
        } else {
            let (minWidth, maxWidth) = Self.limits(request.minWidth, request.maxWidth)
            let (minHeight, maxHeight) = Self.limits(request.minHeight, request.maxHeight)
            if edges.left {
                left = min(max(left + dx, right - maxWidth), right - minWidth)
            }
            if edges.right {
                right = max(min(right + dx, left + maxWidth), left + minWidth)
            }
            if edges.top {
                top = min(max(top + dy, bottom - maxHeight), bottom - minHeight)
            }
            if edges.bottom {
                bottom = max(min(bottom + dy, top + maxHeight), top + minHeight)
            }
        }

        let frame = Self.rect(left: left, top: top, right: right, bottom: bottom)
        let screen = Self.sides(desktop)
        let visibleLeft = max(left + insets.left, screen.left)
        let visibleTop = max(top + insets.top, screen.top)
        let visibleRight = min(right - insets.right, screen.right)
        let visibleBottom = min(bottom - insets.bottom, screen.bottom)
        let visible = visibleLeft < visibleRight && visibleTop < visibleBottom
            ? Self.rect(left: visibleLeft, top: visibleTop, right: visibleRight, bottom: visibleBottom)
            : nil
        return Frames(frame: frame, visible: visible)
    }

    private static func sides(_ rect: KafesRect) -> (left: Int64, top: Int64, right: Int64, bottom: Int64) {
        let (left, top) = (Int64(rect.x), Int64(rect.y))
        return (left, top, left + Int64(rect.width), top + Int64(rect.height))
    }

    private static func rect(left: Int64, top: Int64, right: Int64, bottom: Int64) -> KafesRect {
        KafesRect(
            x: Int32(clamping: left),
            y: Int32(clamping: top),
            width: UInt32(clamping: max(right - left, 1)),
            height: UInt32(clamping: max(bottom - top, 1))
        )
    }

    /// The size range a window takes along one axis, never below one pixel.
    private static func limits(_ minimum: UInt32, _ maximum: UInt32) -> (Int64, Int64) {
        let low = max(Int64(minimum), 1)
        return (low, max(Int64(maximum), low))
    }
}
