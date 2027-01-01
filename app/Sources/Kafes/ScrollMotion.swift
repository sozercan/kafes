import CKafes
import Foundation

/// Shows a page that Windows scrolls at an even speed.
///
/// Windows moves a page in steps, up to 30 times per second, and they reach Kafes in bursts with
/// gaps of several refreshes. So the page on the screen follows them as if a spring pulled it: it
/// gets faster and slower gradually, and comes to rest where Windows has it, without going past that.
///
/// What a finger does takes a while to come back from Windows. So a page that followed a finger before
/// moves with the next one at once, and glides on once that is gone, up to a part of its height. The
/// rows at its edge come later.
///
/// Positive distances mean content travels up. All coordinates are top-down surface pixels.
struct ScrollMotion {
    struct Step {
        let viewport: CGRect
        /// The part that moved with the last step, which is all that the last presentation has of the page.
        let shown: CGRect
        /// How far the page moves on the screen.
        let advance: Int
        /// How far the bitmap of Windows is from that. Negative if the page is past it.
        let remaining: Int
    }

    /// Per second. An even scroll is behind Windows by twice the inverse, which is 80 ms.
    /// A stiffer spring shows the steps of Windows, and a softer one drags.
    private static let stiffness = 24.0
    /// A spring only comes close to its rest.
    private static let end: TimeInterval = 1.5
    /// How far a page goes past Windows at most, as a part of its height.
    private static let reach = 0.4
    /// iOS can tell of a finger with every other refresh only, which this spreads.
    private static let spread = 0.012
    /// How long the last moves of a finger count for the speed of the page after it.
    private static let recent: TimeInterval = 0.045
    /// A page loses its speed within this time, unless Windows moves it on.
    private static let glide = 0.06
    /// Windows takes a finger that rests for longer to select something.
    private static let rest: TimeInterval = 0.4
    /// Without an answer of Windows for this long, as at the end of a page, it goes back.
    private static let quiet: TimeInterval = 0.4
    private static let giveUp = 0.12
    /// How long after the last input a page can start to move.
    private static let patience: TimeInterval = 3

    private struct Finger {
        let start: CGPoint
        let time: TimeInterval
        let slop: CGFloat
        /// What counted of its way, or `nil` before it is clear what it does.
        var way: CGFloat?
        var leads = false
        var moves: [(time: TimeInterval, pixels: CGFloat)] = []
    }
    private var finger: Finger?
    /// Whether Windows scrolled the page with the last finger.
    private var follows = false
    /// What the finger moved and Windows has not shown yet.
    private var lead = 0.0
    /// What of that is not on the screen yet.
    private var hand = 0.0
    /// The speed of a page that a finger left.
    private var coast = 0.0
    private var lastInput = -TimeInterval.infinity
    private var lastCopy: TimeInterval = 0
    private var lastStep: TimeInterval = 0
    private var steps = 0
    private var viewport = CGRect.zero
    private var shown: CGRect?
    private var speed = 0.0
    /// What the page on the screen still has to move.
    private var gap = 0.0
    /// How far the bitmap of Windows is from what is on the screen.
    private var remaining = 0
    private(set) var isMoving = false

    /// Whether the page goes on by itself. One that nobody draws ends then.
    func hasWork(at time: TimeInterval) -> Bool {
        isMoving && time - max(lastCopy, lastInput) < Self.end
    }

    mutating func wheel(_ units: Int16, at time: TimeInterval) { if units != 0 { lastInput = time } }

    /// The only finger on the screen. Windows ignores the first `slop` pixels of its way.
    mutating func fingerDown(at point: CGPoint, slop: CGFloat, time: TimeInterval) {
        finger = Finger(start: point, time: time, slop: slop)
        coast = 0
    }

    /// The page moves with the finger.
    mutating func fingerMoved(to point: CGPoint, time: TimeInterval) {
        lastInput = time
        guard var finger else { return }
        defer { self.finger = finger }
        let x = point.x - finger.start.x, y = finger.start.y - point.y
        if finger.way == nil, max(abs(x), abs(y)) > finger.slop {
            finger.way = 0
            finger.leads = follows && abs(y) > abs(x) && time - finger.time < Self.rest && viewport.contains(finger.start)
        }
        guard finger.leads, let before = finger.way else { return }
        let way = y.magnitude > finger.slop ? y - (y < 0 ? -finger.slop : finger.slop) : 0
        if !isMoving { begin(at: time) }
        let ahead = self.ahead
        lead += way - before
        hand += self.ahead - ahead
        finger.way = way
        finger.moves.removeAll { time - $0.time > Self.recent }
        finger.moves.append((time, way - before))
    }

    mutating func fingerUp(time: TimeInterval) {
        guard let finger, finger.leads, isMoving else { return }
        coast = finger.moves.reduce(0) { $0 + (time - $1.time > Self.recent ? 0 : $1.pixels) } / Self.recent
    }

    /// How far the page is past Windows for the finger. Near the most, it follows less.
    private var ahead: Double {
        let most = viewport.height * Self.reach
        return most > 0 ? lead / (1 + pow(lead / most, 2)).squareRoot() : 0
    }

    private mutating func begin(at time: TimeInterval) {
        shown = nil
        (isMoving, lastStep, steps, speed, gap, lead, hand, coast, remaining) = (true, time, 0, 0, 0, 0, 0, 0, 0)
    }

    mutating func finish() {
        (isMoving, speed, gap, lead, hand, coast, remaining) = (false, 0, 0, 0, 0, 0, 0)
    }

    /// Called only after WindowSurface has validated and applied every row.
    mutating func received(_ move: WindowScroll, rows: Data, at time: TimeInterval) {
        let r = move.region, height = Int(r.height)
        guard height > 0, rows.count == height * 2 else { return }
        // Fractional scaling may repeat a row. Use the midpoint for motion
        // only. The last presentation always uses the exact server bitmap.
        let offset = rows.withUnsafeBytes {
            Int($0.loadUnaligned(fromByteOffset: (height / 2) * 2, as: UInt16.self))
        } - (Int(r.y) + height / 2)
        let area = CGRect(x: Int(r.x), y: Int(r.y) + min(0, offset), width: Int(r.width), height: height + abs(offset))
        guard offset != 0, area.minY >= 0, area.maxY <= CGFloat(move.contentHeight) else { return }
        let size = area.width * area.height
        if isMoving {
            // Windows also copies small parts that it needs for the picture after a scroll, and scroll bars.
            // Another pane can scroll at the same time.
            guard area.width >= viewport.width / 4, area.height >= viewport.height / 4, area.intersects(viewport) else { return }
            // Edge moves the copy bounds by a few pixels between frames. Only their intersection
            // has scrolled all the time. A much smaller copy lacks what Windows sent as pixels,
            // which moved as far.
            let common = viewport.intersection(area)
            if common.width >= max(viewport.width, area.width) * 0.95, common.height >= max(viewport.height, area.height) * 0.95 {
                viewport = common
            } else if size > viewport.width * viewport.height {
                viewport = area
            }
        } else {
            guard time - lastInput < Self.patience, size >= CGFloat(move.contentWidth * move.contentHeight) / 4 else { return }
            viewport = area
            begin(at: time)
        }
        let before = ahead
        if lead * Double(offset) > 0 { lead = lead > 0 ? max(0, lead - Double(offset)) : min(0, lead - Double(offset)) }
        gap = min(max(gap + Double(offset) + ahead - before, -viewport.height), viewport.height)
        remaining += offset
        lastCopy = time
        if let finger, time - finger.time < Self.patience { follows = true }
    }

    mutating func step(at time: TimeInterval) -> Step? {
        guard isMoving else { return nil }
        // The first two are not a refresh apart, and would start with a jerk.
        steps += 1
        let elapsed = min(max(0, time - lastStep), steps < 3 ? 1.0 / 120 : 0.05)
        lastStep = max(lastStep, time)
        lead += coast * elapsed
        coast = abs(coast) < 60 ? 0 : coast * exp(-elapsed / Self.glide)
        hand *= exp(-elapsed / Self.spread)
        if lead != 0, time - max(lastCopy, lastInput) > Self.quiet {
            if let finger, lastCopy < finger.time { follows = false }
            lead *= exp(-elapsed / Self.giveUp)
        }
        // A critically damped spring, which is the softest one that does not swing.
        let pull = Self.stiffness * gap - speed, decay = exp(-Self.stiffness * elapsed)
        gap = (gap + pull * elapsed) * decay
        speed = (speed + Self.stiffness * pull * elapsed) * decay
        if abs(gap) < 1, abs(speed) < 30, abs(ahead) < 1, abs(hand) < 1, coast == 0, finger?.leads != true || time - lastInput > Self.quiet {
            finish()
            return nil
        }
        let before = remaining, most = Int(viewport.height)
        remaining = min(max(Int((gap + hand - ahead).rounded()), -most), most)
        defer { shown = viewport }
        return Step(viewport: viewport, shown: shown ?? viewport, advance: before - remaining, remaining: remaining)
    }
}
