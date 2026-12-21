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
    /// For a move, where the pointer holds the window: its offset from the window's
    /// top-left corner, in desktop pixels.
    var grabX: Int32 = 0
    var grabY: Int32 = 0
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
    /// How far the shown part sat inside the whole window on each side when the button
    /// went down: the invisible resize borders.
    private let insets: Insets
    private let geometry: DesktopGeometry
    /// Whether the button came up and the server is yet to end the move.
    var released = false

    private typealias Insets = (left: Int64, top: Int64, right: Int64, bottom: Int64)

    /// `nil` for a kind the Mac does not track. Rectangles are in desktop pixels; `visible`
    /// is the shown part of `startFrame`, clipped to the desktop.
    init?(
        _ request: MoveSizeRequest,
        startPointer: CGPoint,
        startFrame: KafesRect,
        visible: KafesRect,
        geometry: DesktopGeometry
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
        guard geometry.scale > 0 else { return nil }
        self.edges = edges
        self.request = request
        self.startPointer = startPointer
        self.startFrame = startFrame
        self.geometry = geometry
        insets = Self.insets(of: startFrame, visible: visible, desktop: Self.desktop(geometry))
    }

    /// The window with the pointer at `pointer`, given the server's latest `frame` and
    /// `visible` part for it. A move keeps the server's size, which changes when Windows
    /// restores a maximized window as the move starts. A resize keeps the window within
    /// its size limits.
    func frames(
        pointer: CGPoint, frame current: KafesRect, visible currentVisible: KafesRect?,
        keepTitleBarVisible: Bool = false
    ) -> Frames {
        let scale = geometry.scale
        let desktop = Self.desktop(geometry)
        var (left, top, right, bottom) = Self.sides(startFrame)
        var insets = self.insets

        // Desktop pixels grow downward from the display's top; screen points grow upward.
        let dx = Int64(((pointer.x - startPointer.x) * scale).rounded())
        let dy = Int64(((startPointer.y - pointer.y) * scale).rounded())
        let isMove = edges.left && edges.right
        if isMove {
            let (width, height) = (Int64(current.width), Int64(current.height))
            if current.width == startFrame.width, current.height == startFrame.height {
                // Windows can measure the grab after the first mouse movement.
                // Anchor at the press so the window doesn't jump on release.
                left += dx
                top += dy
            } else {
                // A restored window has a new grab point chosen by Windows.
                let x = Int64(((pointer.x - geometry.screenFrame.minX) * scale).rounded())
                let y = Int64(((geometry.screenFrame.maxY - pointer.y) * scale).rounded())
                left = x - Self.grab(Int64(request.grabX), was: Int64(startFrame.width), now: width)
                top = y - Self.grab(Int64(request.grabY), was: Int64(startFrame.height), now: height)
            }
            if let currentVisible {
                insets = Self.insets(of: current, visible: currentVisible, desktop: desktop)
            }
            if keepTitleBarVisible {
                // Leave enough of the title bar to drag the app back, even
                // when the pointer leaves the shared Mac window.
                let grip = min(Int64(160 * scale), width - insets.left - insets.right)
                let title = min(Int64(32 * scale), height - insets.top - insets.bottom)
                left = min(max(left, grip - width + insets.right), Int64(desktop.width) - grip - insets.left)
                top = min(max(top, -insets.top), Int64(desktop.height) - title - insets.top)
            }
            (right, bottom) = (left + width, top + height)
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

    /// Where the pointer holds a window that is now `now` long along one axis. A grab that
    /// falls outside it was measured before Windows resized the window, such as when it
    /// restored a maximized one, so the pointer keeps the same proportion instead.
    private static func grab(_ grab: Int64, was: Int64, now: Int64) -> Int64 {
        let grab = max(grab, 0)
        guard grab >= now, was > 0 else { return grab }
        return min(grab * now / was, max(now - 1, 0))
    }

    private static func desktop(_ geometry: DesktopGeometry) -> KafesRect {
        let size = geometry.pixelSize
        return KafesRect(x: 0, y: 0, width: UInt32(size.width), height: UInt32(size.height))
    }

    /// How far `visible` sits inside `frame` on each side. On a side the desktop cuts off,
    /// the shown part ends at the desktop edge, which says nothing about the border.
    private static func insets(of frame: KafesRect, visible: KafesRect, desktop: KafesRect) -> Insets {
        let (frame, shown, screen) = (sides(frame), sides(visible), sides(desktop))
        let inset = { (frameSide: Int64, shownSide: Int64, desktopSide: Int64, inward: Int64) in
            let cutOff = shownSide == desktopSide && (frameSide - desktopSide) * inward < 0
            return cutOff ? 0 : max((shownSide - frameSide) * inward, 0)
        }
        return (
            left: inset(frame.left, shown.left, screen.left, 1),
            top: inset(frame.top, shown.top, screen.top, 1),
            right: inset(frame.right, shown.right, screen.right, -1),
            bottom: inset(frame.bottom, shown.bottom, screen.bottom, -1)
        )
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
