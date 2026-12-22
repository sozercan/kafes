import CKafes
import CoreGraphics

/// Windows left a move or resize to the Mac: the user pressed the mouse button on a
/// window's title bar or edge. See `move_size` in `kafes.h`.
enum MoveSizeRequest: Codable, Equatable {
    case move(grabX: Int32, grabY: Int32)
    case resize(horizontal: Edge, vertical: Edge, width: ClosedRange<Int64>, height: ClosedRange<Int64>)

    enum Edge: Codable {
        case fixed, start, end

        func resize(_ start: inout Int64, _ end: inout Int64, by delta: Int64, within size: ClosedRange<Int64>) {
            switch self {
            case .fixed: break
            case .start: start = min(max(start + delta, end - size.upperBound), end - size.lowerBound)
            case .end: end = max(min(end + delta, start + size.upperBound), start + size.lowerBound)
            }
        }
    }

    private static let edges: [Int: (Edge, Edge)] = [
        KAFES_MOVE_SIZE_LEFT: (.start, .fixed), KAFES_MOVE_SIZE_RIGHT: (.end, .fixed),
        KAFES_MOVE_SIZE_TOP: (.fixed, .start), KAFES_MOVE_SIZE_BOTTOM: (.fixed, .end),
        KAFES_MOVE_SIZE_TOP_LEFT: (.start, .start), KAFES_MOVE_SIZE_TOP_RIGHT: (.end, .start),
        KAFES_MOVE_SIZE_BOTTOM_LEFT: (.start, .end), KAFES_MOVE_SIZE_BOTTOM_RIGHT: (.end, .end),
    ]

    init?(kind: UInt32, minWidth: UInt32, minHeight: UInt32, maxWidth: UInt32, maxHeight: UInt32,
          grabX: Int32, grabY: Int32) {
        if Int(kind) == KAFES_MOVE_SIZE_MOVE {
            self = .move(grabX: grabX, grabY: grabY)
            return
        }
        guard let (x, y) = Self.edges[Int(kind)] else { return nil }
        func limits(_ minimum: UInt32, _ maximum: UInt32) -> ClosedRange<Int64> {
            let low = max(Int64(minimum), 1)
            return low...max(Int64(maximum), low)
        }
        self = .resize(horizontal: x, vertical: y, width: limits(minWidth, maxWidth), height: limits(minHeight, maxHeight))
    }
}

/// A move or resize in progress: the Mac window follows the pointer, and the server
/// learns the window's new frame when the button comes up.
struct LocalMoveSize {
    /// The window's shown part and the whole window, in desktop pixels.
    struct Frames: Equatable {
        /// The whole window, for the server.
        var frame: KafesRect
        /// The part the Mac window shows; `nil` once the window is off the desktop.
        var visible: KafesRect?
    }

    private let request: MoveSizeRequest
    /// Where the button went down, in screen points.
    private let startPointer: CGPoint
    /// The whole window when the button went down.
    private let startFrame: KafesRect
    /// How far the shown part sat inside the whole window on each side when the button
    /// went down: the invisible resize borders.
    private let insets: Insets
    private let geometry: DesktopGeometry

    private typealias Insets = (left: Int64, top: Int64, right: Int64, bottom: Int64)

    /// `visible` is the shown part of `startFrame`, clipped to the desktop in pixels.
    init?(
        _ request: MoveSizeRequest,
        startPointer: CGPoint,
        startFrame: KafesRect,
        visible: KafesRect,
        geometry: DesktopGeometry
    ) {
        guard geometry.scale > 0 else { return nil }
        self.request = request
        self.startPointer = startPointer
        self.startFrame = startFrame
        self.geometry = geometry
        insets = Self.insets(of: startFrame, visible: visible, desktop: geometry.pixelBounds)
    }

    /// The window with the pointer at `pointer`, given the server's latest `frame` and
    /// `visible` part for it. A move keeps the server's size, which changes when Windows
    /// restores a maximized window as the move starts. A resize keeps the window within
    /// its size limits.
    func frames(pointer: CGPoint, frame current: KafesRect, visible currentVisible: KafesRect?) -> Frames {
        let scale = geometry.scale
        let desktop = geometry.pixelBounds
        var (left, top, right, bottom) = Self.sides(startFrame)
        var insets = self.insets

        // Desktop pixels grow downward from the display's top; screen points grow upward.
        let dx = Int64(((pointer.x - startPointer.x) * scale).rounded())
        let dy = Int64(((startPointer.y - pointer.y) * scale).rounded())
        switch request {
        case let .move(grabX, grabY):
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
                left = x - Self.grab(Int64(grabX), was: Int64(startFrame.width), now: width)
                top = y - Self.grab(Int64(grabY), was: Int64(startFrame.height), now: height)
            }
            (right, bottom) = (left + width, top + height)
            if let currentVisible {
                insets = Self.insets(of: current, visible: currentVisible, desktop: desktop)
            }
        case let .resize(horizontal, vertical, width, height):
            horizontal.resize(&left, &right, by: dx, within: width)
            vertical.resize(&top, &bottom, by: dy, within: height)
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

    /// The whole window after macOS moved or resized the Mac window that shows its `visible`
    /// part from `old` to `new`, in screen points.
    static func frame(
        _ frame: KafesRect, visible: KafesRect, movedFrom old: CGRect, to new: CGRect, geometry: DesktopGeometry
    ) -> KafesRect {
        let pixels = { (points: CGFloat) in Int64((points * geometry.scale).rounded()) }
        let by = (left: pixels(new.minX - old.minX), top: pixels(old.maxY - new.maxY),
                  right: pixels(new.maxX - old.maxX), bottom: pixels(old.minY - new.minY))
        var (left, top, right, bottom) = sides(frame)
        // A resized side ends where the Mac window does, plus its invisible border. Along an axis
        // that only moved, a part hanging off the desktop moves along.
        let shown = sides(visible)
        let insets = insets(of: frame, visible: visible, desktop: geometry.pixelBounds)
        if by.left == by.right {
            (left, right) = (left + by.left, right + by.right)
        } else {
            if by.left != 0 { left = shown.left + by.left - insets.left }
            if by.right != 0 { right = shown.right + by.right + insets.right }
        }
        if by.top == by.bottom {
            (top, bottom) = (top + by.top, bottom + by.bottom)
        } else {
            if by.top != 0 { top = shown.top + by.top - insets.top }
            if by.bottom != 0 { bottom = shown.bottom + by.bottom + insets.bottom }
        }
        return rect(left: left, top: top, right: right, bottom: bottom)
    }

    /// The whole window when its shown part fills `screen`, with its invisible borders around it.
    static func frame(
        _ frame: KafesRect, visible: KafesRect, filling screen: CGRect, geometry: DesktopGeometry
    ) -> KafesRect {
        let insets = insets(of: frame, visible: visible, desktop: geometry.pixelBounds)
        let target = sides(geometry.desktopRect(for: screen))
        return rect(left: target.left - insets.left, top: target.top - insets.top,
                    right: target.right + insets.right, bottom: target.bottom + insets.bottom)
    }

    /// Where the pointer holds a window that is now `now` long along one axis. A grab that
    /// falls outside it was measured before Windows resized the window, such as when it
    /// restored a maximized one, so the pointer keeps the same proportion instead.
    private static func grab(_ grab: Int64, was: Int64, now: Int64) -> Int64 {
        let grab = max(grab, 0)
        guard grab >= now, was > 0 else { return grab }
        return min(grab * now / was, max(now - 1, 0))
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
}
