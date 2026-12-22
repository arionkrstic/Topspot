import Foundation

// Native APIs are inert. The three monitor / restoration entry points are inserted
// unchanged from GatewayView. The movie beneath this boundary is also production code.
final class PresentationFixture {
    enum Phase { case active, inactive }
    final class Gateway { var pocketConnection: UUID? }
    final class Monitor {
        var movie = TrafficMovie()
        var open = false
        func start(_ gateway: Gateway) {
            open = movie.begin(serving: gateway.pocketConnection != nil, foreground: true, mix: true)
        }
        func stop() { movie.end(); open = false }
        func consumeRestore(active: Bool, running: Bool) -> Bool {
            movie.consumePocket(active: active, running: running)
        }
    }
    var pocket = PocketConsent()
    let gateway = Gateway(), monitor = Monitor()
    var scenePhase = Phase.active
    var monitorConnectionID: UUID?

    // MONITOR HANDLERS

    static func check() {
        let ui = PresentationFixture(), a = UUID(), b = UUID()
        ui.gateway.pocketConnection = a
        ui.startMonitor(for: a)
        precondition(ui.monitor.open && ui.monitor.movie.requestPocket(running: true))
        ui.monitor.stop() // normal OS expansion/didStop
        ui.scenePhase = .inactive
        ui.restorePocket()
        precondition(ui.pocket.ticket == nil)
        ui.scenePhase = .active
        ui.restorePocket()
        guard let warning = ui.pocket.ticket else { fatalError("Expansion did not show warning") }
        precondition(warning.connection == a && !ui.pocket.permitsDisplay(warning, live: a, foreground: true))
        ui.pocket.cancel(warning); ui.restorePocket()
        precondition(ui.pocket.ticket == nil)

        for replacement in [nil, b] as [UUID?] {
            ui.gateway.pocketConnection = a
            ui.startMonitor(for: a)
            precondition(ui.monitor.movie.requestPocket(running: true))
            ui.gateway.pocketConnection = replacement
            if let replacement { ui.startMonitor(for: replacement) } // cannot relabel an open player
            ui.monitor.stop()
            ui.restorePocket() // before a SwiftUI connection-change callback
            precondition(ui.pocket.ticket == nil, "Retired monitor cannot request a new connection's warning")
            ui.gateway.pocketConnection = b; ui.restorePocket()
            precondition(ui.pocket.ticket == nil)
        }

        ui.startMonitor(for: a) // stale button, live connection is b
        precondition(!ui.monitor.open)
        ui.startMonitor(for: b)
        precondition(ui.monitor.movie.requestPocket(running: true))
        ui.stopMonitor() // explicit close before AVKit's finish/return
        ui.restorePocket()
        precondition(!ui.monitor.open && ui.pocket.ticket == nil)
    }
}
