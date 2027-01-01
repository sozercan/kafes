import CKafes
import CoreGraphics

/// A pixel of the Windows desktop.
struct DesktopPoint: Equatable {
    var x: UInt16
    var y: UInt16
}

/// A size in pixels that RDP accepts for a desktop.
struct PixelSize: Equatable {
    static let limits: ClosedRange<CGFloat> = 200...8192

    let width: Int
    let height: Int

    init(width: CGFloat, height: CGFloat) {
        func clamp(_ length: CGFloat) -> Int { Int(min(max(length, Self.limits.lowerBound), Self.limits.upperBound)) }
        // RDP requires an even width.
        self.width = clamp(width) & ~1
        self.height = clamp(height)
    }

    var rect: KafesRect { KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height)) }

    /// By more than a PC rounds.
    func isSmaller(than other: PixelSize) -> Bool { width < other.width - 16 || height < other.height - 16 }
}

extension KafesRect {
    init(_ rect: CGRect) {
        // The PC can report a frame at the limits, which a border would take beyond them.
        func fit<Value: FixedWidthInteger>(_ value: CGFloat) -> Value { Value(min(max(value, CGFloat(Value.min)), CGFloat(Value.max))) }
        // Apart from each other, as a window that Windows only has to move would grow.
        self.init(x: fit(rect.minX.rounded(.down)), y: fit(rect.minY.rounded(.down)),
                  width: fit(rect.width.rounded(.up)), height: fit(rect.height.rounded(.up)))
    }
}

/// Where the app windows have their Windows apps on the remote desktop.
///
/// iOS does not let an app place its windows, and Windows may draw the parts of overlapping
/// windows only once. So the desktop has up to two columns, each with room for a full screen
/// either way up, and each app window gets a column of its own. Resizing one never moves
/// another. A third app window shares the first column.
struct Columns: Equatable {
    static let most = 2
    /// The second one comes with the second app window, and stays.
    private(set) var count = 1
    /// Windows keeps several pictures of the whole desktop, so there is a limit to spare room.
    static let largestRoom: CGFloat = 3000
    /// The width of a column and the height of the desktop.
    private(set) var side: CGFloat

    init(side: CGFloat) {
        self.side = min(max(side, PixelSize.limits.lowerBound), PixelSize.limits.upperBound / CGFloat(Self.most))
    }

    var desktop: PixelSize { PixelSize(width: side * CGFloat(count), height: side) }

    /// The desktop to connect with. Windows sends no H.264 for as long as a connection lasts if its desktop has
    /// more blocks of 16 by 16 pixels than this when it starts. One that grows later keeps it.
    var start: PixelSize {
        let largest = 4096 / 16 * 2304 / 16
        func blocks(_ length: Int) -> Int { (length + 15) / 16 }
        guard blocks(desktop.width) * blocks(desktop.height) > largest else { return desktop }
        let width = PixelSize(width: side, height: side).width
        return PixelSize(width: side, height: min(side, CGFloat(largest / blocks(width) * 16)))
    }

    /// The size to have ready for a screen that is narrower than some Windows apps get, such as
    /// Outlook. They are shown smaller, and need more height to fill it. Windows starts a new
    /// connection for some changes of its desktop, so this does not wait for such an app.
    static func room(on screen: PixelSize, scalePercent: Int) -> PixelSize {
        let narrowest = 6.6 * CGFloat(scalePercent)
        let (width, height) = (CGFloat(screen.width), CGFloat(screen.height))
        guard width < height, width < narrowest else { return screen }
        return PixelSize(width: width, height: max(height, min(largestRoom, height * narrowest / width)))
    }

    /// The place for the Windows app that the app window at `index` shows in `size` pixels.
    func slot(_ index: Int, size: PixelSize) -> CGRect {
        CGRect(x: CGFloat(index % count) * side, y: 0,
               width: min(CGFloat(size.width), side), height: min(CGFloat(size.height), side))
    }

    /// Whether the columns had to grow for a screen of this size.
    mutating func fit(_ size: PixelSize) -> Bool {
        let before = side
        side = Columns(side: max(side, CGFloat(max(size.width, size.height)))).side
        return side != before
    }

    mutating func fit(windows: Int) { count = min(max(count, windows), Self.most) }
}

/// Maps a part of the remote desktop to a view that can zoom into it.
struct Viewport: Equatable {
    static let maxZoom: CGFloat = 5

    /// The part of the desktop to show, in its pixels.
    var source = CGRect.zero { didSet { if source != oldValue { clamp() } } }
    /// What panning can bring into view: at least `source`.
    var reach = CGRect.zero { didSet { if reach != oldValue { clamp() } } }
    /// The size of the view in points.
    var size = CGSize.zero { didSet { if size != oldValue { clamp() } } }
    /// Points at the bottom of the view that the keyboard covers.
    var covered: CGFloat = 0 { didSet { if covered != oldValue { clamp() } } }
    /// Pixels per point of the screen.
    var screenScale: CGFloat = 1
    private(set) var zoom: CGFloat = 1
    /// Where the top left corner of `source` is in the view.
    private(set) var origin = CGPoint.zero

    /// Points per desktop pixel.
    var factor: CGFloat { fitted * zoom }

    private var fitted: CGFloat {
        guard source.width > 0, source.height > 0, size.width > 0, size.height > 0 else { return 1 / screenScale }
        let fit = min(size.width / source.width, size.height / source.height)
        // RDP rounds widths down to an even number of pixels. Keep those pixels sharp.
        return abs(fit * screenScale - 1) < 0.01 ? 1 / screenScale : fit
    }

    func desktop(_ point: CGPoint) -> CGPoint {
        CGPoint(x: source.minX + (point.x - origin.x) / factor, y: source.minY + (point.y - origin.y) / factor)
    }

    func view(_ point: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + (point.x - source.minX) * factor, y: origin.y + (point.y - source.minY) * factor)
    }

    func view(_ rect: CGRect) -> CGRect {
        CGRect(origin: view(rect.origin), size: CGSize(width: rect.width * factor, height: rect.height * factor))
    }

    private var content: CGRect { reach.isEmpty ? source : reach.union(source) }

    /// Whether there is more to see than fits.
    var canPan: Bool {
        content.width * factor > size.width + 1 || content.height * factor > size.height - covered + 1
    }

    /// Shows the whole of `source` again.
    mutating func fit() {
        zoom = 1
        clamp()
    }

    /// Zooms while `anchor`, a point of the view, stays on the same desktop pixel.
    mutating func zoom(by scale: CGFloat, around anchor: CGPoint) {
        guard scale.isFinite, scale > 0 else { return }
        let fixed = desktop(anchor)
        zoom = min(max(zoom * scale, 1), Self.maxZoom)
        origin.x = anchor.x - (fixed.x - source.minX) * factor
        origin.y = anchor.y - (fixed.y - source.minY) * factor
        clamp()
    }

    mutating func pan(by offset: CGPoint) {
        origin.x += offset.x
        origin.y += offset.y
        clamp()
    }

    /// A fold can change the view and, one server round trip later, the remote
    /// window. Keep looking at the same relative place through both changes.
    mutating func resize(to newSize: CGSize, source newSource: CGRect, reach newReach: CGRect) {
        let center = CGPoint(x: size.width / 2, y: (size.height - covered) / 2)
        let old = desktop(center)
        let previous = source
        (size, source, reach) = (newSize, newSource, newReach)
        guard zoom > 1, !previous.isEmpty, !source.isEmpty else { return }
        let anchor = CGPoint(x: source.minX + (old.x - previous.minX) * source.width / previous.width,
                             y: source.minY + (old.y - previous.minY) * source.height / previous.height)
        let point = view(anchor)
        pan(by: CGPoint(x: size.width / 2 - point.x, y: (size.height - covered) / 2 - point.y))
    }

    /// Pans as little as possible to show `rect` of the desktop above the keyboard.
    mutating func reveal(_ rect: CGRect, margin: CGFloat = 24) {
        let target = view(rect).insetBy(dx: -margin, dy: -margin)
        func shift(_ low: CGFloat, _ high: CGFloat, _ length: CGFloat) -> CGFloat {
            if low < 0 || high - low > length { return -low }
            return high > length ? length - high : 0
        }
        pan(by: CGPoint(x: shift(target.minX, target.maxX, size.width),
                        y: shift(target.minY, target.maxY, size.height - covered)))
    }

    private mutating func clamp() {
        func clamped(_ origin: CGFloat, _ content: CGFloat, _ length: CGFloat, _ covered: CGFloat) -> CGFloat {
            let lowest = length - covered - content
            let centered = max(0, (length - content) / 2)
            // What fits stays in the center, or right above the keyboard.
            return lowest >= 0 ? min(centered, lowest) : min(max(origin, lowest), centered)
        }
        let content = content
        let (left, top) = ((content.minX - source.minX) * factor, (content.minY - source.minY) * factor)
        origin.x = clamped(origin.x + left, content.width * factor, size.width, 0) - left
        origin.y = clamped(origin.y + top, content.height * factor, size.height, covered) - top
        // Whole screen pixels, so that an unscaled picture stays sharp.
        origin.x = (origin.x * screenScale).rounded() / screenScale
        origin.y = (origin.y * screenScale).rounded() / screenScale
    }
}

/// How a session fills an app window.
struct SessionLayout: Equatable {
    /// Where Windows is shown.
    var canvas: CGRect
    /// A trackpad below the fold of an iPhone Duo that is partly folded like a laptop.
    var trackpad: CGRect?
    /// The gap is fixed in book posture. On a flat display it follows the divider.
    var crease: CGRect?

    struct Split: Equatable {
        let left, divider, right: CGRect
    }

    func split(at fraction: CGFloat) -> Split? {
        guard trackpad == nil else { return nil }
        let gap: CGRect
        if let crease {
            gap = crease
        } else {
            // Leave room for the launcher and keyboard on both sides. A phone on
            // its side is wide enough, but not tall enough for two work areas.
            let minimum: CGFloat = 280
            guard canvas.width >= minimum * 2 + 12, canvas.height >= 420 else { return nil }
            let x = min(max(canvas.width * fraction - 6, minimum), canvas.width - minimum - 12)
            gap = CGRect(x: canvas.minX + x, y: canvas.minY, width: 12, height: canvas.height)
        }
        return Split(left: canvas.divided(atDistance: gap.minX - canvas.minX, from: .minXEdge).slice,
                     divider: gap, right: canvas.divided(atDistance: canvas.maxX - gap.maxX, from: .maxXEdge).slice)
    }

    /// `insets` are the safe area's. The bottom one is ignored: only the Home indicator is
    /// there, and it hides. `fold` is the crease while the display is partly folded.
    init(size: CGSize, insets: (top: CGFloat, left: CGFloat, right: CGFloat), fold: CGRect?) {
        canvas = CGRect(x: insets.left, y: insets.top, width: max(0, size.width - insets.left - insets.right),
                        height: max(0, size.height - insets.top))
        guard let fold else { return }
        if fold.height > fold.width {
            if fold.minX - canvas.minX >= 240, canvas.maxX - fold.maxX >= 240 {
                crease = CGRect(x: fold.minX, y: canvas.minY, width: fold.width, height: canvas.height)
            }
            return
        }
        guard fold.width > fold.height, fold.minY - insets.top > 100, size.height - fold.maxY > 100 else { return }
        canvas.size.height = fold.minY - insets.top
        trackpad = CGRect(x: 0, y: fold.maxY, width: size.width, height: size.height - fold.maxY)
    }
}
