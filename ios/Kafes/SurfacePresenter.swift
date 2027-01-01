import CKafes
import IOSurface
import UIKit

/// Shows a window's bitmap in a layer. The compositor may still read what it was last given,
/// so changes are copied to a buffer that it does not use.
final class SurfacePresenter {
    let layer = CALayer()
    private var isDirty = false
    private lazy var frames = SurfaceFrames { [weak self] in self?.current }
    private var current: IOSurface?
    /// Whether the next display refresh can show something else.
    var needsFrame: Bool { isDirty || isMoving }
    /// Whether a page scrolls, which looks best at the highest rate of the display.
    var isMoving: Bool { frames.isMoving }

    var surface: WindowSurface? {
        didSet {
            guard surface !== oldValue else { return }
            frames.reset()
            isDirty = true
        }
    }

    init() {
        layer.anchorPoint = .zero
        layer.contentsGravity = .resize
        layer.minificationFilter = .linear
        layer.magnificationFilter = .linear
    }

    func invalidate(_ region: KafesRect) {
        isDirty = true
        frames.painted(region)
    }

    func scrolled(_ move: WindowScroll, rows: Data) {
        isDirty = true
        frames.scrolled(move, rows: rows)
    }

    /// What moves the page, to show the steps between two pictures of it.
    func wheel(_ units: Int16) { if steps { frames.wheel(units) } }
    /// The only finger on the screen, in points of `layer`.
    func fingerDown(at point: CGPoint) {
        guard steps, let (place, scale) = place(of: point) else { return }
        frames.fingerDown(at: place, slop: Self.slop * scale)
    }

    func fingerMoved(to point: CGPoint) {
        guard steps, let (place, _) = place(of: point) else { return }
        frames.fingerMoved(to: place)
    }

    func fingerUp() { frames.fingerUp() }

    /// How far a finger moves before Windows scrolls.
    private static let slop: CGFloat = 8

    /// The pixel of the surface, and how many of them fill a point.
    private func place(of point: CGPoint) -> (CGPoint, scale: CGFloat)? {
        guard let surface, !layer.bounds.isEmpty else { return nil }
        let (width, height) = (CGFloat(surface.width), CGFloat(surface.height)), part = layer.contentsRect
        let scale = CGSize(width: part.width * width / layer.bounds.width, height: part.height * height / layer.bounds.height)
        return (CGPoint(x: part.minX * width + point.x * scale.width, y: part.minY * height + point.y * scale.height), scale.height)
    }

    private var steps: Bool {
        if UIAccessibility.isReduceMotionEnabled { cancelScroll() }
        return !UIAccessibility.isReduceMotionEnabled
    }

    func cancelScroll() {
        if frames.isMoving { isDirty = true }
        frames.cancelScroll()
    }

    /// Call once per frame while `needsFrame`.
    func present(at time: TimeInterval) {
        if frames.isMoving, UIAccessibility.isReduceMotionEnabled { cancelScroll() }
        guard needsFrame else { return }
        guard let surface else {
            layer.contents = nil
            current = nil
            isDirty = false
            return
        }
        switch frames.next(of: surface, at: time) {
        case .unchanged: break
        case .busy: return isDirty = true // Try again on the next display refresh.
        case let .ready(image):
            current = image
            layer.contents = image
        case .unavailable:
            current = nil
            layer.contents = surface.makeImage()
        }
        isDirty = false
    }
}
