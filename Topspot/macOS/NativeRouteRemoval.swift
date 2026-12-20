// Passive cleanup evidence. Reading a receipt never alters routes or removes anything.
import Foundation
#if os(macOS)
import Darwin
import SystemConfiguration
#endif

enum NativeRouteRemoval {
    struct Receipt {
        let name: String
        let index: UInt32
        let serviceID: String

        init?(interface: String, index: UInt32, serviceID: String) {
            guard index != 0, interface.hasPrefix("utun"), (5...15).contains(interface.utf8.count),
                  interface.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) }),
                  let uuid = UUID(uuidString: serviceID), uuid.uuidString == serviceID else { return nil }
            self.name = interface; self.index = index; self.serviceID = serviceID
        }
        // Strict anchoring also checks supplemental DNS services, even if their
        // IPv4/IPv6 dictionaries vanished already; includes any child key.
        var keysPattern: String {
            "^State:/Network/Service/" + serviceID + "(-dns-[0-9]+)?(/.*)?$"
        }
        func absent(interfaces: [(String, UInt32)]?, keys: [String]?) -> Bool {
            guard let interfaces, !interfaces.isEmpty, let keys, keys.isEmpty else { return false }
            // Treat name/index reuse as indeterminate rather than approving cleanup.
            return !interfaces.contains { $0.0 == name || $0.1 == index }
        }
    }

    #if os(macOS)
    static func confirmed(interface: String, index: UInt32, serviceID: String) -> Bool {
        guard let r = Receipt(interface: interface, index: index, serviceID: serviceID),
              let list = if_nameindex() else { return false }
        defer { if_freenameindex(list) }
        var observed: [(String, UInt32)] = []
        var p = list
        while p.pointee.if_index != 0 {
            guard let name = p.pointee.if_name else { return false }
            observed.append((String(cString: name), p.pointee.if_index))
            p = p.advanced(by: 1)
        }
        guard let store = SCDynamicStoreCreate(nil, "Topspot cleanup observation" as CFString, nil, nil) else { return false }
        let keys = SCDynamicStoreCopyKeyList(store, r.keysPattern as CFString) as? [String]
        // Engine creates no persistent proxy/DNS rules or non-interface routes: the four
        // halves belong to this specific kernel interface, not to a generic utun spelling.
        return r.absent(interfaces: observed, keys: keys)
    }
    #endif
}
