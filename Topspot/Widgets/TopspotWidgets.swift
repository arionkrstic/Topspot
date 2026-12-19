import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen and Dynamic Island presentation of the gateway Live Activity. It shows
/// status only; it does not keep Topspot running.
/// Status: not yet compiled on an Apple SDK.
@main
struct TopspotWidgets: WidgetBundle {
    var body: some Widget { GatewayLiveActivity() }
}

struct GatewayLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GatewayActivityAttributes.self) { context in
            HStack {
                VStack(alignment: .leading) {
                    Text("Topspot · \(context.state.health)").font(.headline)
                    Text("\(context.state.clients) Mac\(context.state.clients == 1 ? "" : "s") · \(context.state.transport)")
                        .font(.subheadline)
                }
                Spacer()
                VStack(alignment: .trailing) {
                    Text(context.state.throughput)
                    Text(ByteCountFormatter.string(fromByteCount: context.state.sessionBytes, countStyle: .file))
                        .font(.caption)
                    Text(context.attributes.startedAt, style: .timer).font(.caption).monospacedDigit()
                }
            }
            .padding()
            .opacity(context.isStale ? 0.5 : 1)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.state.transport) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.throughput) }
                DynamicIslandExpandedRegion(.bottom) {
                    Text("\(context.state.health) · \(context.state.clients) client\(context.state.clients == 1 ? "" : "s")"
                         + (context.isStale ? " · not current" : ""))
                }
            } compactLeading: {
                Image(systemName: "antenna.radiowaves.left.and.right")
            } compactTrailing: {
                Text(context.state.health == "Serving" ? context.state.throughput : context.state.health)
            } minimal: {
                Image(systemName: context.state.health == "Serving" ? "antenna.radiowaves.left.and.right" : "exclamationmark.triangle")
            }
        }
    }
}
