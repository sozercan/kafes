import CKafes
import Foundation

/// Interpolate confirmed vertical copies, never wheel deltas. Positive offsets
/// mean content travels up. All coordinates are top-down surface pixels.
struct ScrollMotion {
    struct Step {
        let viewport: CGRect
        let advance: Int
        let remaining: Int
    }

    private var direction = 0
    private var lastWheel: TimeInterval = 0
    private var viewport = CGRect.zero
    private var pending = 0
    private var paintedPixels: CGFloat = 0
    private var moves: [(pixels: Int, end: TimeInterval, duration: TimeInterval)] = []

    var isMoving: Bool { pending != 0 }

    func hasWork(at time: TimeInterval) -> Bool {
        moves.contains { $0.end > time }
    }

    mutating func wheel(_ units: Int16, at time: TimeInterval) {
        let next = -Int(units.signum())
        if next != direction { finish() }
        direction = next
        lastWheel = time
    }

    mutating func finish() {
        moves.removeAll(keepingCapacity: true)
        pending = 0
        paintedPixels = 0
    }

    mutating func painted(_ rect: CGRect) {
        // Windows can replace the page in many tiles between refreshes.
        // Count overlaps conservatively. Redundant paints can only make us
        // show the authoritative bitmap sooner.
        guard isMoving else { return }
        let overlap = viewport.intersection(rect)
        paintedPixels += overlap.width * overlap.height
        if paintedPixels >= viewport.width * viewport.height / 2 { finish() }
    }

    /// Called only after WindowSurface has validated and applied every row.
    mutating func received(_ move: WindowScroll, rows: Data, at time: TimeInterval) {
        let r = move.region
        let height = Int(r.height)
        guard direction != 0, time - lastWheel < 0.3,
              height >= 64, r.width >= 64, rows.count == height * 2 else {
            finish()
            return
        }
        // Fractional scaling may repeat a row. Use the midpoint for motion
        // only. The last presentation always uses the exact server bitmap.
        let offset = rows.withUnsafeBytes {
            Int($0.loadUnaligned(fromByteOffset: (height / 2) * 2, as: UInt16.self))
        } - (Int(r.y) + height / 2)
        let area = CGRect(x: Int(r.x), y: Int(r.y) + min(0, offset),
                          width: Int(r.width), height: height + abs(offset))
        guard offset.signum() == direction, area.minY >= 0, area.maxY <= CGFloat(move.contentHeight),
              abs(offset) <= height / 3 else {
            finish()
            return
        }
        if isMoving {
            // Edge moves the copy bounds by a few pixels between frames.
            // Only their intersection has scrolled for the entire pending
            // movement. Present changed margins directly from the bitmap.
            let common = viewport.intersection(area)
            if common.width < max(viewport.width, area.width) * 0.95 ||
                common.height < max(viewport.height, area.height) * 0.95 {
                finish()
                return
            }
            viewport = common
        } else {
            viewport = area
        }
        pending += offset
        guard abs(pending) <= height / 2, moves.count < 16 else {
            finish()
            return
        }
        // Cover five 60 Hz refreshes during sustained input. Once
        // the wheel goes quiet, catch up to late replies in one refresh.
        let duration = time - lastWheel < 0.050 ? 5.0 / 60 : 1.0 / 60
        moves.append((offset, time + duration, duration))
    }

    mutating func step(at time: TimeInterval) -> Step? {
        paintedPixels = 0
        // Give each movement its own deadline. New frames can't postpone
        // older ones. Show some motion even on the first refresh.
        moves.removeAll { time >= $0.end }
        let distance = moves.reduce(0.0) { sum, move in
            // Begin at speed, then ease to a stop across a late frame.
            // The short head start avoids a stationary first refresh.
            let t = (move.end - time) / (move.duration + 1.0 / 120)
            return sum + Double(move.pixels) * t * t * (2 - t)
        }
        let remaining = Int(distance.rounded())
        guard remaining != 0 else {
            finish()
            return nil
        }
        let step = Step(viewport: viewport, advance: pending - remaining, remaining: remaining)
        pending = remaining
        return step
    }
}
