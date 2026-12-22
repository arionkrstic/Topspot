import SwiftUI

extension GatewayActivityReadout {
    var tint: Color {
        switch phase {
        case .relay: Color(red: 0.28, green: 1, blue: 0.84)
        case .waiting: Color(red: 0.56, green: 0.79, blue: 1)
        case .recovering, .paused: Color(red: 1, green: 0.78, blue: 0.37)
        case .unavailable: Color(red: 1, green: 0.55, blue: 0.51)
        case .stale, .unknown: Color(white: 0.76)
        }
    }
}

/// One static frame per observation. WidgetKit may interpolate the two strands
/// between frames; their spread represents aggregate traffic, not a time series.
struct RelayLight: View {
    let m: GatewayActivityReadout
    var small = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.redactionReasons) private var redaction

    private var level: CGFloat { redaction.isEmpty ? CGFloat(m.energy) : 0 }
    private var blue: Color { Color(red: 0.32, green: 0.59, blue: 1) }
    private var spectrum: LinearGradient {
        LinearGradient(colors: [blue, .cyan, m.tint], startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        ZStack {
            if m.phase == .relay {
                if small {
                    Arms().stroke(spectrum, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                } else {
                    trails(1).stroke(spectrum, lineWidth: 2.2)
                        .shadow(color: .cyan.opacity(dimmed ? 0 : 0.85), radius: 3)
                    trails(0.58).stroke(spectrum, lineWidth: 1).opacity(0.55)
                    HStack(spacing: 0) {
                        terminal(blue)
                        Spacer(minLength: 0)
                        terminal(m.tint)
                    }.padding(.horizontal, 3)
                }
                Circle().fill(.white)
                    .frame(width: small ? 3.2 : 5, height: small ? 3.2 : 5)
                    .scaleEffect(1 + level * (small ? 0.23 : 0.55))
                    .shadow(color: dimmed ? .clear : m.tint, radius: small ? 2 : 4)
            } else {
                if !small {
                    HStack(spacing: 0) {
                        terminal(m.tint)
                        Capsule().frame(height: 1.5)
                        Color.clear.frame(width: 30)
                        Capsule().frame(height: 1.5)
                        terminal(m.tint)
                    }.foregroundStyle(m.tint).opacity(0.45)
                }
                Image(systemName: m.symbol).resizable().scaledToFit()
                    .frame(width: small ? 15 : 21, height: small ? 14 : 21)
                    .foregroundStyle(m.tint).id(m.phase)
            }
        }
        .background {
            if !dimmed && m.phase == .relay {
                Ellipse().fill(RadialGradient(colors: [m.tint.opacity(0.14 + 0.18 * Double(level)), .clear],
                                              center: .center, startRadius: 0, endRadius: small ? 9 : 28))
            }
        }
        .animation(reduceMotion || dimmed ? nil : .easeInOut(duration: 0.38), value: level)
        .animation(reduceMotion || dimmed ? nil : .easeOut(duration: 0.22), value: m.phase)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(m.spokenStatus)
    }

    private func terminal(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .overlay(Circle().fill(.white).padding(2))
            .shadow(color: dimmed ? .clear : color, radius: 3)
    }

    private func trails(_ depth: CGFloat) -> Trails {
        Trails(level: level, depth: depth)
    }
}

private struct Trails: Shape {
    var level: CGFloat
    let depth: CGFloat
    var animatableData: CGFloat {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let g = RelayGlyphGeometry(width: rect.width, height: rect.height, direction: .arc)
        let bend = g.bend(energy: level) * depth
        let y = rect.midY
        let a = rect.minX + 6.5, b = rect.maxX - 6.5
        let step = (b - a) / 6
        var path = Path()
        for offset in [bend, -bend] {
            path.move(to: CGPoint(x: a, y: y))
            path.addCurve(to: CGPoint(x: rect.midX, y: y),
                          control1: CGPoint(x: a + step, y: y - offset),
                          control2: CGPoint(x: rect.midX - step, y: y - offset))
            path.addCurve(to: CGPoint(x: b, y: y),
                          control1: CGPoint(x: rect.midX + step, y: y + offset),
                          control2: CGPoint(x: b - step, y: y + offset))
        }
        return path
    }
}

/// At Island scale keep the crossing's two inward curves and its luminous core.
private struct Arms: Shape {
    func path(in rect: CGRect) -> Path {
        let g = RelayGlyphGeometry(width: rect.width, height: rect.height, direction: .arc)
        var path = Path()
        for mirror in [false, true] {
            func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint { g.p(x, y, mirrored: mirror) }
            path.move(to: q(0.1, 0.12))
            path.addQuadCurve(to: q(g.nose, 0.5), control: q(0.24, 0.14))
            path.addQuadCurve(to: q(0.1, 0.88), control: q(0.24, 0.86))
        }
        return path
    }
}
