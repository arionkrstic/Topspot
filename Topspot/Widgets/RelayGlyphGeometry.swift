import Foundation

/// Shared coordinates for the link shapes and the design-scale fixture. At 16×12.8pt the
/// transfer point has >1pt clear air from each arm; a tight central joint reads as a bow tie.
struct RelayGlyphGeometry {
    enum Direction { case arc, chevron }
    let width: CGFloat
    let height: CGFloat
    let direction: Direction

    var armStroke: CGFloat { max(1.5, height * 0.11) }
    var dotRadius: CGFloat { height * 0.10 }
    var slashStroke: CGFloat { max(1.6, height * 0.095) }
    var nose: CGFloat { direction == .arc ? 0.29 : 0.37 }
    var dotClearance: CGFloat { (0.5 - nose) * width - dotRadius - armStroke / 2 }
    var dot: CGRect { .init(x: width / 2 - dotRadius, y: height / 2 - dotRadius,
                            width: 2 * dotRadius, height: 2 * dotRadius) }
    /// Control point offset for each half of the crossing light trails.
    func bend(energy: CGFloat) -> CGFloat {
        height * (0.12 + 0.33 * min(1, max(0, energy)))
    }

    func p(_ x: CGFloat, _ y: CGFloat, mirrored: Bool = false) -> CGPoint {
        .init(x: (mirrored ? 1-x : x) * width, y: y * height)
    }
}
