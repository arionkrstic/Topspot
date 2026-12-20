import AppKit
import Foundation

// No activation, VPN preferences, helper installation or network writes.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let alert = NSAlert()
alert.messageText = "Topspot Ethernet · build probe"
let extDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
let expected = extDir.appendingPathComponent("org.topspot.probe.ethernet.provider.systemextension")
alert.informativeText = FileManager.default.fileExists(atPath: expected.path)
    ? "This build contains a compile-only Ethernet provider. This app did not install or activate it or change network settings."
    : "The provider is missing from this build. This app did not change network settings."
alert.addButton(withTitle: "Close")
app.activate(ignoringOtherApps: true)
alert.runModal()
