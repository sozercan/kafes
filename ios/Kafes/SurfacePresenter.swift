import CKafes
import IOSurface
import QuartzCore

/// Shows a window's bitmap in a layer. The compositor may still read what it was last given,
/// so changes are copied to a buffer that it does not use.
final class SurfacePresenter {
    let layer = CALayer()
    private(set) var isDirty = false
    private var buffers: [WindowSurface.Buffer] = []
    private var current: IOSurface?

    var surface: WindowSurface? {
        didSet {
            guard surface !== oldValue else { return }
            buffers.removeAll()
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
        for index in buffers.indices { buffers[index].invalidate(region.cgRect) }
    }

    /// Call once per frame while `isDirty`.
    func present() {
        guard isDirty else { return }
        guard let surface else {
            layer.contents = nil
            current = nil
            isDirty = false
            return
        }
        switch surface.frame(in: &buffers, replacing: current, limit: 3) {
        case .busy: return // Try again on the next display refresh.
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
