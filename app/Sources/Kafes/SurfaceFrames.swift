import CKafes
import IOSurface
import QuartzCore

/// The display buffers of one window, and the steps that its scrolls take between two pictures of Windows.
final class SurfaceFrames {
    enum Frame {
        /// What is on the screen is right.
        case unchanged
        case ready(IOSurface)
        /// The compositor still reads all buffers.
        case busy
        case unavailable
    }

    private var buffers: [WindowSurface.Buffer] = []
    private var motion = ScrollMotion()
    /// What the page moved while the compositor still read all buffers.
    private var missed = 0
    /// Whether the page on the screen is not where the bitmap has it. A scroll that was canceled leaves it
    /// there until the next presentation, and another cannot start from that.
    private var isDisplaced = false
    /// The part of the page that moved with what is on the screen.
    private var shown: CGRect?
    // Intermediate buffers stay dirty until restored to the server image.
    // Track actual deliveries separately so stationary ticks need no copy.
    private var receivedUpdate = false
    private static let quietTime: TimeInterval = 1
    private var lastPresentation: TimeInterval = 0
    private var isTrimming = false
    private let front: () -> IOSurface?

    /// `front` returns the buffer that is on the screen.
    init(front: @escaping () -> IOSurface?) { self.front = front }

    var isMoving: Bool { motion.isMoving }

    /// For a window that got another bitmap.
    func reset() {
        motion = ScrollMotion()
        (isDisplaced, shown) = (false, nil)
        buffers.removeAll()
    }

    func wheel(_ units: Int16) { motion.wheel(units, at: CACurrentMediaTime()) }
    /// In pixels of the surface from the top left corner.
    func fingerDown(at point: CGPoint, slop: CGFloat) { motion.fingerDown(at: point, slop: slop, time: CACurrentMediaTime()) }
    func fingerMoved(to point: CGPoint) {
        if canMove { motion.fingerMoved(to: point, time: CACurrentMediaTime()) }
    }
    func fingerUp() { motion.fingerUp(time: CACurrentMediaTime()) }
    func cancelScroll() { motion = ScrollMotion() }
    private var canMove: Bool { motion.isMoving || !isDisplaced }

    /// Ends a scroll that has nothing left to show, also if nobody draws the window meanwhile.
    func settle() {
        if !motion.hasWork(at: CACurrentMediaTime()) { motion.finish() }
    }

    /// Call once `WindowSurface` has moved the rows.
    func scrolled(_ move: WindowScroll, rows: Data) {
        if canMove { motion.received(move, rows: rows, at: CACurrentMediaTime()) }
        invalidate(move.region)
    }

    /// `region` is in pixels of the surface from the top left corner.
    func painted(_ region: KafesRect) { invalidate(region) }

    private func invalidate(_ region: KafesRect) {
        receivedUpdate = true
        for index in buffers.indices { buffers[index].invalidate(region.cgRect) }
    }

    private func isCurrent(_ image: IOSurface?) -> Bool {
        buffers.contains { $0.storage === image && $0.dirty.isEmpty }
    }

    func next(of surface: WindowSurface, at time: TimeInterval) -> Frame {
        let current = front()
        if motion.isMoving, !buffers.contains(where: { $0.storage === current }) { motion.finish() }
        let step = motion.step(at: time).map { ScrollMotion.Step(viewport: $0.viewport, advance: $0.advance + missed, remaining: $0.remaining, shown: shown) }
        missed = 0
        defer {
            lastPresentation = CACurrentMediaTime()
            if buffers.count > 2 { trimWhenQuiet() }
        }
        if step == nil && isCurrent(current) { return .unchanged }
        if step?.advance == 0 && !receivedUpdate { return .unchanged }
        receivedUpdate = false
        // During resize or scrolling the compositor can still be reading both buffers.
        switch surface.frame(in: &buffers, replacing: current, limit: 3, scroll: step) {
        case let .ready(image):
            isDisplaced = (step?.remaining ?? 0) != 0
            shown = isDisplaced ? step?.viewport : nil
            return .ready(image)
        case .busy:
            missed = step?.advance ?? 0
            if step != nil { isDisplaced = true }
            receivedUpdate = true
            return .busy
        case .unavailable:
            motion.finish()
            (isDisplaced, shown) = (false, nil)
            return .unavailable
        }
    }

    /// A new buffer needs a copy of the whole window, so keep the third while frames still come.
    private func trimWhenQuiet() {
        guard !isTrimming else { return }
        isTrimming = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quietTime) { [weak self] in
            guard let self else { return }
            isTrimming = false
            guard buffers.count > 2 else { return }
            // Dropping a busy buffer would let the next paint allocate a fourth.
            let front = front()
            guard !motion.isMoving, CACurrentMediaTime() - lastPresentation >= Self.quietTime,
                  let spare = buffers.firstIndex(where: { $0.storage !== front && !$0.storage.isInUse }) else {
                return trimWhenQuiet()
            }
            buffers.remove(at: spare)
        }
    }
}
