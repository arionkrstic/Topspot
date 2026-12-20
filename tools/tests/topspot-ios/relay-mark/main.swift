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
