import CKafes
import IOSurface
import QuartzCore

/// Shows a window's bitmap in a layer. The compositor may still read what it was last given,
/// so changes are copied to a buffer that it does not use.
final class SurfacePresenter {
    private struct Buffer {
        let storage: IOSurface
        /// What changed in the bitmap since this buffer was last filled.
        var dirty: [CGRect]
    }

    let layer = CALayer()
    private(set) var isDirty = false
    private var buffers: [Buffer] = []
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
        for index in buffers.indices {
            buffers[index].dirty.append(region.cgRect)
            if buffers[index].dirty.count > 32 {
                buffers[index].dirty = [buffers[index].dirty.reduce(.null) { $0.union($1) }]
            }
        }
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
        var available = buffers.firstIndex { $0.storage !== current && !$0.storage.isInUse }
        if available == nil {
            // Without a free buffer, this picture goes out with the next frame.
            guard buffers.count < 3 else { return }
            if let storage = surface.makeDisplayBuffer() {
                available = buffers.count
                buffers.append(Buffer(storage: storage, dirty: [CGRect(x: 0, y: 0, width: surface.width, height: surface.height)]))
            }
        }
        if let available, surface.copy(to: buffers[available].storage, dirty: buffers[available].dirty) {
            buffers[available].dirty.removeAll(keepingCapacity: true)
            current = buffers[available].storage
            layer.contents = current
        } else {
            current = nil
            layer.contents = surface.makeImage()
        }
        isDirty = false
    }
}
