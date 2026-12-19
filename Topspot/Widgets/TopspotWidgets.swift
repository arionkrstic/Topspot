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
    private func readout(_ context: ActivityViewContext<GatewayActivityAttributes>) -> GatewayActivityReadout {
        .init(stale: context.isStale, health: context.state.health, clients: context.state.clients,
              transport: context.state.transport, throughput: context.state.throughput)
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GatewayActivityAttributes.self) { context in
            let display = readout(context)
            HStack {
                VStack(alignment: .leading) {
                    Text("Topspot · \(display.status)").font(.headline)
                    if let metrics = display.metrics {
                        Text("\(metrics.clients) · \(metrics.transport)").font(.subheadline)
                    } else {
                        Text("Open Topspot for the current status.").font(.subheadline)
                    }
                }
                Spacer()
                if let metrics = display.metrics {
                    VStack(alignment: .trailing) {
                        Text(metrics.throughput)
                        Text(ByteCountFormatter.string(fromByteCount: context.state.sessionBytes, countStyle: .file))
                            .font(.caption)
                        Text(context.attributes.startedAt, style: .timer).font(.caption).monospacedDigit()
                    }
                }
            }
            .padding()
        } dynamicIsland: { context in
            let display = readout(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(display.metrics?.transport ?? "Topspot") }
                DynamicIslandExpandedRegion(.trailing) {
                    if let metrics = display.metrics { Text(metrics.throughput) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let metrics = display.metrics {
                        Text("\(display.status) · \(metrics.clients)")
                    } else {
                        Label(display.status, systemImage: display.symbol)
                    }
                }
            } compactLeading: {
                Image(systemName: display.symbol).accessibilityHidden(true)
            } compactTrailing: {
                Text(display.compact).accessibilityLabel("Topspot: \(display.status)")
            } minimal: {
                Image(systemName: display.symbol).accessibilityLabel("Topspot: \(display.status)")
            }
        }
    }
}
