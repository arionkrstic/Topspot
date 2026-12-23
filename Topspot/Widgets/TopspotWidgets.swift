import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TopspotWidgets: WidgetBundle {
    var body: some Widget { GatewayLiveActivity() }
}

struct GatewayLiveActivity: Widget {
    fileprivate typealias Context = ActivityViewContext<GatewayActivityAttributes>

    private static func readout(_ c: Context) -> GatewayActivityReadout {
        .init(stale: c.isStale, health: c.state.health, clients: c.state.clients,
              transport: c.state.transport, rateBytesPerSecond: c.state.rateBytesPerSecond,
              sessionBytes: c.state.sessionBytes, down: c.state.downBytesPerSecond, up: c.state.upBytesPerSecond)
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GatewayActivityAttributes.self) { c in
            let m = Self.readout(c)
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("Topspot").font(.subheadline.bold())
                    uptime(c, m)
                    Spacer(minLength: 0)
                    total(m)
                }
                .font(.caption).lineLimit(1).minimumScaleFactor(0.75)
                panel(c, m)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background {
                RadialGradient(colors: [m.tint.opacity(0.11), .clear], center: .leading,
                               startRadius: 0, endRadius: 180)
            }
            .foregroundStyle(.white)
            .activityBackgroundTint(Color(red: 0.025, green: 0.052, blue: 0.095))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session))
        } dynamicIsland: { c in
            let m = Self.readout(c)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Topspot").font(.subheadline.bold())
                        uptime(c, m)
                    }.font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    total(m).font(.caption).multilineTextAlignment(.trailing)
                        .lineLimit(2).minimumScaleFactor(0.75)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    panel(c, m).padding(.top, 3)
                }
            } compactLeading: {
                RelayLight(m: m, small: true).frame(width: 20, height: 16)
            } compactTrailing: {
                ViewThatFits(in: .horizontal) {
                    SampleNumber(text: m.compact).font(.caption2.bold()).fixedSize()
                    Image(systemName: m.symbol)
                }
                .foregroundStyle(m.tint)
                .accessibilityHidden(true) // The leading mark already speaks the full sample.
            } minimal: {
                RelayLight(m: m, small: true).frame(width: 19, height: 16)
            }
            .widgetURL(GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session))
            .keylineTint(m.tint)
        }
    }

    @ViewBuilder private func uptime(_ c: Context, _ m: GatewayActivityReadout) -> some View {
        if m.clients != nil {
            HStack(spacing: 3) {
                Image(systemName: "timer")
                Text(c.attributes.startedAt, style: .timer).monospacedDigit()
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Gateway uptime")
            .accessibilityValue(Text(c.attributes.startedAt, style: .timer))
        }
    }

    @ViewBuilder private func total(_ m: GatewayActivityReadout) -> some View {
        if let bytes = m.total {
            Text("\(bytes) since start").monospacedDigit().foregroundStyle(.secondary)
                .layoutPriority(1)
                .accessibilityLabel("Transferred since gateway start: " + bytes)
        }
    }

    private func panel(_ c: Context, _ m: GatewayActivityReadout) -> some View {
        RelaySummary(m: m) {
            if m.canRefresh, let id = c.state.controlGeneration ?? c.attributes.session,
               let token = c.state.refreshTicket {
                Button(intent: RefreshGatewayStatus(session: id, ticket: token)) {
                    actionIcon("arrow.clockwise", m)
                }.buttonStyle(.plain).accessibilityLabel("Refresh this gateway’s status")
            } else if let url = GatewaySessionLink.url(c.state.controlGeneration ?? c.attributes.session) {
                Link(destination: url) { actionIcon("arrow.up.right", m) }
                    .accessibilityLabel("Open gateway details")
            }
        }
    }

    private func actionIcon(_ symbol: String, _ m: GatewayActivityReadout) -> some View {
        Image(systemName: symbol).font(.body.weight(.semibold))
            .foregroundStyle(m.tint).frame(width: 44, height: 44)
            .background(m.tint.opacity(0.14), in: Circle())
            .contentShape(Circle())
    }
}

struct RelaySummary<Action: View>: View {
    let m: GatewayActivityReadout
    @ViewBuilder let action: () -> Action
    @Environment(\.redactionReasons) private var redaction
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                // Reserve the width for the status and its action at accessibility sizes.
                if !typeSize.isAccessibilitySize {
                    RelayLight(m: m).frame(width: 76, height: 50).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if redaction.contains(.invalidated) {
                        Text("Refreshing…").unredacted()
                    } else {
                        Text(m.status).foregroundStyle(m.tint)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        if let clients = m.clients {
                            Text([m.path, clients].compactMap { $0 }.joined(separator: " · "))
                                .font(.footnote).monospacedDigit()
                        }
                    }
                }.font(.headline)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                action()
            }
            if !redaction.contains(.invalidated), let rate = m.rate {
                SampleLine(m: m, rate: rate)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .invalidatableContent()
    }
}

private struct SampleLine: View {
    let m: GatewayActivityReadout
    let rate: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if let down = m.down, let up = m.up {
                HStack(spacing: 10) {
                    caption
                    direction("arrow.down", down, m.tint)
                    direction("arrow.up", up, .cyan)
                }.fixedSize()
            }
            HStack(spacing: 8) { caption; SampleNumber(text: rate) }
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .font(.system(.callout, design: .rounded, weight: .semibold))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var caption: some View { Text("Last sample").font(.caption).foregroundStyle(.secondary) }

    private func direction(_ arrow: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: arrow).font(.caption.bold()).foregroundStyle(color)
            SampleNumber(text: value)
        }
    }

    private var spoken: String {
        if let down = m.down, let up = m.up { return "Last sample: download \(down), upload \(up)" }
        return "Sampled transfer rate: " + rate
    }
}

private struct SampleNumber: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        Text(text).monospacedDigit()
            .contentTransition(reduceMotion || dimmed ? .identity : .numericText())
            .animation(reduceMotion || dimmed ? nil : .easeOut(duration: 0.3), value: text)
    }
}
