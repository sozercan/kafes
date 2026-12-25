import CoreGraphics

/// Only sub-unit motion carries over. The core splits large samples into
/// wire-sized events in one packet, so a reversal never drains an old swipe.
struct ScrollDelta {
    private var remainder: CGFloat = 0

    mutating func units(_ delta: CGFloat, precise: Bool) -> Int16 {
        // A trackpad reports points. A wheel reports lines, at 120 units per notch.
        let motion = delta * (precise ? 4 : 120)
        guard motion.isFinite, motion != 0 else { return 0 }
        if motion.sign != remainder.sign { remainder = 0 }
        let total = motion + remainder
        let whole = total.rounded(.towardZero)
        remainder = total - whole
        return Int16(max(CGFloat(Int16.min), min(CGFloat(Int16.max), whole)))
    }
}
