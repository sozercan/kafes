import CoreGraphics

/// Only sub-unit motion carries over. The core splits large samples into
/// wire-sized events in one packet, so a reversal never drains an old swipe.
struct ScrollDelta {
    private var remainder = CGPoint.zero

    mutating func units(x: CGFloat, y: CGFloat, precise: Bool) -> (vertical: Int16, horizontal: Int16) {
        // A trackpad reports points. A wheel reports lines, at 120 units per notch.
        func axis(_ delta: CGFloat, remainder: inout CGFloat) -> Int16 {
            let motion = delta * (precise ? 4 : 120)
            guard motion.isFinite, motion != 0 else { return 0 }
            let total = motion.sign == remainder.sign ? motion + remainder : motion
            let whole = total.rounded(.towardZero)
            remainder = total - whole
            return Int16(max(CGFloat(Int16.min), min(CGFloat(Int16.max), whole)))
        }
        // Positive horizontal units in Windows go to the right.
        return (axis(y, remainder: &remainder.y), axis(-x, remainder: &remainder.x))
    }
}
