"""Replay the shipping SwiftUI traffic row builder as labels and values, not a rendering."""
from pathlib import Path
import os
import subprocess
import tempfile

here = Path(__file__).resolve().parent
view = (here.parents[3] / "Topspot/iOS/GatewayView.swift").read_text()
rows = view.split("struct TrafficRows: View", 1)[1].split("var body: some View {", 1)[1].split("\n    }\n}", 1)[0]
fixture = r"""
import Foundation
typealias Row = (name: String, value: String)
func LabeledContent(_ name: String, value: String) -> [Row] { [(name, value)] }
@resultBuilder enum Rows {
    static func buildBlock(_ children: [Row]...) -> [Row] { children.flatMap { $0 } }
    static func buildOptional(_ child: [Row]?) -> [Row] { child ?? [] }
}
enum GatewayView {
    static func rate(_ rate: Double) -> String { "rate:\(rate)" }
    static func bytes(_ bytes: Int64) -> String { "bytes:\(bytes)" }
}
struct Sample {
    let rates: (down: Double, up: Double)?
    var downloaded: Int64 = 123, uploaded: Int64 = 456
}
struct Traffic { let value: Sample }
@Rows func display(_ traffic: Traffic, relayReady: Bool) -> [Row] {
// SHIPPING_BODY
}
let totals = ["Downloaded=bytes:123", "Uploaded=bytes:456"]
func check(_ reason: String, _ ready: Bool, _ rates: (down: Double, up: Double)?, _ expectedRates: [String]) {
    let sample = Traffic(value: Sample(rates: rates))
    let actual = display(sample, relayReady: ready).map { "\($0.name)=\($0.value)" }
    precondition(actual == expectedRates + totals, "\(reason): \(actual)")
}
check("Inactive relay must not advertise even a nonzero sample", false, (down: 16, up: 8), [])
check("Relays waiting for a fresh sample must not advertise a rate", true, nil, [])
check("A genuinely idle relay displays zero rates", true, (down: 0, up: 0),
      ["Download rate=rate:0.0", "Upload rate=rate:0.0"])
check("A fresh sample displays distinct rates", true, (down: 16, up: 8),
      ["Download rate=rate:16.0", "Upload rate=rate:8.0"])
print("Four traffic display scenarios passed: offline and unsampled totals, measured zero, and measured traffic.")
"""
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    src, binary = root / "main.swift", root / "rows"
    src.write_text(fixture.replace("// SHIPPING_BODY", rows))
    subprocess.run([os.environ.get("SWIFTC", "swiftc"), "-module-cache-path", str(root / "cache"),
                    str(src), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], cwd=root, check=True)
