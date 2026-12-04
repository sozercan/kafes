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

    private let edges: Edges
    private let request: MoveSizeRequest
    /// Where the button went down, in screen points.
    private let startPointer: CGPoint
    /// The Mac window's frame when the button went down.
    private let startScreenFrame: CGRect
    /// The whole remote window's frame when the button went down, in desktop pixels.
    private let startFrame: KafesRect
    private let scale: CGFloat
    /// Whether the button came up and the server is yet to end the move.
    var released = false

    /// `nil` for a kind the Mac does not track.
    init?(
        _ request: MoveSizeRequest,
        startPointer: CGPoint,
        startScreenFrame: CGRect,
        startFrame: KafesRect,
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
        self.startScreenFrame = startScreenFrame
        self.startFrame = startFrame
        self.scale = scale
    }

    /// The Mac window's frame and the whole remote window's frame with the pointer at
    /// `pointer`. A resize keeps the window within the size limits; the Mac window keeps
    /// whatever it does not show of the remote window, such as parts off the desktop.
    func frames(pointer: CGPoint) -> (screen: CGRect, remote: KafesRect) {
        let dx = Int64(((pointer.x - startPointer.x) * scale).rounded())
        // Desktop pixels grow downward; screen points grow upward.
        let dy = Int64(((startPointer.y - pointer.y) * scale).rounded())
        let (left, top) = (Int64(startFrame.x), Int64(startFrame.y))
        let (right, bottom) = (left + Int64(startFrame.width), top + Int64(startFrame.height))

        var (newLeft, newTop, newRight, newBottom) = (left, top, right, bottom)
        let isMove = edges.left && edges.right
        if isMove {
            (newLeft, newRight, newTop, newBottom) = (left + dx, right + dx, top + dy, bottom + dy)
        } else {
            let (minWidth, maxWidth) = Self.limits(request.minWidth, request.maxWidth)
            let (minHeight, maxHeight) = Self.limits(request.minHeight, request.maxHeight)
            if edges.left {
                newLeft = min(max(left + dx, right - maxWidth), right - minWidth)
            }
            if edges.right {
                newRight = max(min(right + dx, left + maxWidth), left + minWidth)
            }
            if edges.top {
                newTop = min(max(top + dy, bottom - maxHeight), bottom - minHeight)
            }
            if edges.bottom {
                newBottom = max(min(bottom + dy, top + maxHeight), top + minHeight)
            }
        }

        let points = { (pixels: Int64) in CGFloat(pixels) / scale }
        var screen = startScreenFrame
        screen.origin.x += points(newLeft - left)
        screen.size.width += points((newRight - right) - (newLeft - left))
        screen.origin.y -= points(newBottom - bottom)
        screen.size.height += points((newBottom - bottom) - (newTop - top))
        let remote = KafesRect(
            x: Int32(clamping: newLeft),
            y: Int32(clamping: newTop),
            width: UInt32(clamping: max(newRight - newLeft, 1)),
            height: UInt32(clamping: max(newBottom - newTop, 1))
        )
        return (screen, remote)
    }

    /// The size range a window takes along one axis, never below one pixel.
    private static func limits(_ minimum: UInt32, _ maximum: UInt32) -> (Int64, Int64) {
        let low = max(Int64(minimum), 1)
        return (low, max(Int64(maximum), low))
    }
}
