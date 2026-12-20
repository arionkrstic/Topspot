import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TopspotWidgets: WidgetBundle {
    var body: some Widget { GatewayLiveActivity() }
}

/// No frame loop and no activity-owned network access. The app publishes actual observations.
struct GatewayLiveActivity: Widget {
    fileprivate typealias Context = ActivityViewContext<GatewayActivityAttributes>

    fileprivate static func readout(_ c: Context) -> GatewayActivityReadout {
        .init(stale: c.isStale, health: c.state.health, clients: c.state.clients,
              transport: c.state.transport, rateBytesPerSecond: c.state.rateBytesPerSecond,
              sessionBytes: c.state.sessionBytes, down: c.state.downBytesPerSecond, up: c.state.upBytesPerSecond)
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GatewayActivityAttributes.self) { c in
            let m = Self.readout(c)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 9) {
                    RelayMark(phase: m.phase).frame(width: 26, height: 20).accessibilityHidden(true)
                    Text("Topspot").font(.headline)
                    Spacer()
                    if let total = m.total {
                        Text("\(total) since start").font(.caption).monospacedDigit()
                            .accessibilityLabel("Transferred since gateway start: " + total)
                    }
                }
                RelayHeadline(m: m, showDirections: true)
                ViewThatFits(in: .horizontal) {
                    HStack { metadata(c, m); Spacer(); action(c, m) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { metadata(c, m); action(c, m) }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .foregroundStyle(Color(red: 0.99, green: 0.98, blue: 0.95))
            .activityBackgroundTint(Color(red: 0.06, green: 0.08, blue: 0.09))
            .widgetURL(GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session))
        } dynamicIsland: { c in
            let m = Self.readout(c)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 4) {
                        RelayMark(phase: m.phase).frame(width: 18, height: 14).accessibilityHidden(true)
                        Text(m.path ?? "Topspot").font(.caption)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let total = m.total {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("Gateway total").font(.caption2)
                            Text(total).font(.caption).monospacedDigit()
                        }.accessibilityElement(children: .combine)
                    }
                }
                DynamicIslandExpandedRegion(.center) { RelayHeadline(m: m) }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack { metadata(c, m); Spacer(); action(c, m) }
                }
            } compactLeading: {
                RelayMark(phase: m.phase).frame(width: 20, height: 16)
                    .accessibilityLabel(m.spokenStatus)
            } compactTrailing: {
                if let rate = m.rate {
                    ViewThatFits(in: .horizontal) {
                        Text(rate).font(.caption2).monospacedDigit().fixedSize()
                        Image(systemName: m.symbol)
                    }.accessibilityLabel("Sampled rate: " + rate)
                } else {
                    Image(systemName: m.symbol).accessibilityLabel(m.status)
                }
            } minimal: {
                RelayMark(phase: m.phase).frame(width: 19, height: 16)
                    .accessibilityLabel(m.spokenStatus)
            }
            .widgetURL(GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session))
        }
    }

    @ViewBuilder private func metadata(_ c: Context, _ m: GatewayActivityReadout) -> some View {
        if let clients = m.clients {
            VStack(alignment: .leading, spacing: 1) {
                Text([m.path, clients].compactMap { $0 }.joined(separator: " · "))
                HStack(spacing: 3) {
                    Text("Uptime")
                    Text(c.attributes.startedAt, style: .timer).monospacedDigit()
                }.accessibilityElement(children: .ignore)
                    .accessibilityLabel("Gateway uptime")
                    .accessibilityValue(Text(c.attributes.startedAt, style: .timer))
            }.font(.caption).accessibilityElement(children: .combine)
        } else {
            Label("Open for current status", systemImage: "arrow.up.right").font(.caption)
        }
    }

    @ViewBuilder private func action(_ c: Context, _ m: GatewayActivityReadout) -> some View {
        if m.canRefresh, let id = c.state.controlGeneration ?? c.attributes.session, let token = c.state.refreshTicket {
            Button(intent: RefreshGatewayStatus(session: id, ticket: token)) {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
            }.buttonStyle(.bordered).accessibilityLabel("Refresh this gateway’s status")
        } else if let url = GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session) {
            Link(destination: url) { Text("Details").font(.caption.weight(.semibold)) }
        }
    }
}

private struct RelayHeadline: View {
    let m: GatewayActivityReadout
    var showDirections = false
    @Environment(\.redactionReasons) private var redaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if redaction.contains(.invalidated) {
                Text("Refreshing…").font(.headline).unredacted()
            } else {
                Text(m.status).font(.headline)
                if showDirections, let down = m.down, let up = m.up {
                    Text("Last sample: ↓ \(down)  ↑ \(up)").font(.caption)
                        .monospacedDigit().contentTransition(reduceMotion || dimmed ? .identity : .numericText())
                        .accessibilityLabel("Last sample: download " + down + ", upload " + up)
                } else if let rate = m.rate {
                    Text("Last sample: \(rate)").font(.system(.callout, design: .rounded).weight(.medium))
                        .monospacedDigit().contentTransition(reduceMotion || dimmed ? .identity : .numericText())
                        .accessibilityLabel("Sampled transfer rate: " + rate)
                }
            }
        }.invalidatableContent().accessibilityElement(children: .combine)
    }
}

/// Mirrored relay: two arms with a single transfer point. Interrupted states also change
/// shape (not just tint) so the mark remains meaningful in monochrome and Always On.
private struct RelayMark: View {
    let phase: GatewayActivityReadout.Phase
    var shape: RelayGlyphGeometry.Direction = .arc
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    var body: some View {
        ZStack { canvas.id(phase).transition(reduceMotion || dimmed ? .identity : .opacity) }
            .animation(reduceMotion || dimmed ? nil : .easeInOut(duration: 0.16), value: phase)
    }
    private var canvas: some View {
        Canvas { context, size in
            let g = RelayGlyphGeometry(width: size.width, height: size.height, direction: shape)
            let color: Color
            switch phase {
            case .relay: color = .cyan
            case .recovering, .unavailable: color = .orange
            default: color = .gray
            }
            let ink = GraphicsContext.Shading.color(color)
            for mirror in [false, true] {
                func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint { g.p(x, y, mirrored: mirror) }
                var arm = Path()
                arm.move(to: q(0.1,0.12))
                switch shape {
                case .arc:
                    arm.addQuadCurve(to: q(g.nose,0.5), control: q(0.24,0.14))
                    arm.addQuadCurve(to: q(0.1,0.88), control: q(0.24,0.86))
                case .chevron:
                    arm.addLine(to: q(g.nose,0.5)); arm.addLine(to: q(0.1,0.88))
                }
                context.stroke(arm, with: ink, style: StrokeStyle(lineWidth: g.armStroke, lineCap: .round))
            }
            if phase == .relay {
                context.fill(Path(ellipseIn: g.dot), with: ink)
            } else if phase == .recovering || phase == .unavailable {
                var slash = Path(); slash.move(to: g.p(0.43,0.73)); slash.addLine(to: g.p(0.57,0.27))
                context.stroke(slash, with: ink, lineWidth: g.slashStroke)
            }
        }
    }
}

#if DEBUG
// Canvas-only component previews. These are not captures from a signed app or OS activity.
private struct RelayMarkComparison: PreviewProvider {
    static var previews: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Curved relay")
                ForEach([16, 20, 26], id: \.self) { w in
                    RelayMark(phase: .relay).frame(width: CGFloat(w), height: CGFloat(w) * 0.8)
                }
                RelayMark(phase: .recovering).frame(width: 20, height: 16)
            }
            HStack {
                Text("Angular relay")
                ForEach([16, 20, 26], id: \.self) { w in
                    RelayMark(phase: .relay, shape: .chevron).frame(width: CGFloat(w), height: CGFloat(w) * 0.8)
                }
                RelayMark(phase: .recovering, shape: .chevron).frame(width: 20, height: 16)
            }
            RelayHeadline(m: .init(stale: true, health: "Serving", clients: 1, transport: "USB",
                                   rateBytesPerSecond: 5000, sessionBytes: 40000))
            RelayHeadline(m: .init(stale: false, health: "Paused", clients: 1, transport: "USB",
                                   rateBytesPerSecond: 5000, sessionBytes: 40000))
            Text("Paused is unsupported; Stop removes the activity. Neither has live metrics.").font(.caption)
        }
        .padding().background(Color.black).foregroundStyle(Color.white)
        .transaction { $0.disablesAnimations = true }
        .previewDisplayName("Actual-size marks / stale / unsupported")

        RelayHeadline(m: .init(stale: false, health: "Reconnecting", clients: 1, transport: "USB",
                               rateBytesPerSecond: nil, sessionBytes: 20))
            .environment(\.layoutDirection, .rightToLeft)
            .dynamicTypeSize(.accessibility3)
            .frame(width: 125, alignment: .leading)
            .previewDisplayName("Narrow RTL, accessibility type")

    }
}
#endif
