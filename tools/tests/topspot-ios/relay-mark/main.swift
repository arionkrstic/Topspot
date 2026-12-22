import Foundation

for n in [16, 18, 19, 20, 22, 26] {
    let w = CGFloat(n), h = w * 0.8
    let arc = RelayGlyphGeometry(width: w, height: h, direction: .arc)
    let angular = RelayGlyphGeometry(width: w, height: h, direction: .chevron)
    precondition(arc.dotClearance >= 1 && arc.dotClearance > angular.dotClearance)
    precondition(arc.dot.width >= 2 && arc.armStroke >= 1.5)
    let a = arc.p(arc.nose, 0.5), b = arc.p(arc.nose, 0.5, mirrored: true)
    precondition(abs(a.x+b.x-w) < 0.0001 && a.y == b.y && arc.dot.midY == a.y)
}
print("Real 16–26pt mirrored marks: central dot diameter ≥2pt, ≥1pt separation at all six widths.")

for size in [CGSize(width: 76, height: 50), CGSize(width: 44, height: 36)] {
    let g = RelayGlyphGeometry(width: size.width, height: size.height, direction: .arc)
    var previous: CGFloat = 0
    for level: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
        let bend = g.bend(energy: level)
        precondition(bend > previous && bend <= size.height * 0.46)
        previous = bend
    }
    precondition(g.bend(energy: -1) == g.bend(energy: 0))
    precondition(g.bend(energy: 2) == g.bend(energy: 1))
}
print("Both link sizes keep increasing ribbon excursions within the canvas.")
