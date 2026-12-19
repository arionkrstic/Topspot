#if canImport(CoreBluetooth)
import CoreBluetooth
import TopspotCore

/// Topspot's custom GATT service. Two characteristics, each carrying `BLEFragmenter`
/// fragments: control (acknowledged writes, notifications) and data (writes without
/// response, notifications). Random UUIDs, owned by Topspot.
public enum TopspotGATT {
    public static let service = CBUUID(string: "DBC06F40-92A0-41E7-927C-BEF67BDCC2D5")
    public static let control = CBUUID(string: "2B457773-9A82-4E81-98C9-E8DDB7459C91")
    public static let data = CBUUID(string: "0E33D883-678E-4E1D-80CD-98BDFAB4EB8A")

    public static func channel(for uuid: CBUUID) -> BLEChannel? {
        if uuid == control { return .control }
        if uuid == data { return .data }
        return nil
    }
}

extension BluetoothAvailability {
    init(_ state: CBManagerState) {
        switch state {
        case .poweredOn: self = .poweredOn
        case .poweredOff: self = .poweredOff
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .unsupported
        default: self = .unknown
        }
    }
}
#endif
