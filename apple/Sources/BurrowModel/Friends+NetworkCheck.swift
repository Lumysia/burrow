import Foundation
import BurrowKit

extension Friends {
    public func networkCheck() async -> String? {
        guard let burrow else { return nil }
        let found = await burrow.diagnose()
        var lines = ["Proxy", "  " + found.proxy]
        func probes(_ title: String, _ list: [Probe]) {
            lines.append(title)
            if list.isEmpty { lines.append("  none") }
            for probe in list {
                let result = probe.reached ? "reached, \(probe.ms) ms" : "not reached"
                lines.append("  \(probe.target): \(result)" + (probe.note.isEmpty ? "" : " (\(probe.note))"))
            }
        }
        probes("Home relays", found.homeRelays)
        probes("Relays", found.relays)
        probes("Boards", found.boards)
        probes("Email", found.mail)
        lines.append("Addresses")
        lines.append(contentsOf: found.addresses.isEmpty ? ["  none"] : found.addresses.map { "  " + $0 })
        lines.append("Devices")
        if found.devices.isEmpty { lines.append("  none") }
        for path in found.devices {
            let who = path.person == me?.id ? "you" : (list.friends.first { $0.id == path.person }?.displayName ?? String(path.person.prefix(8)))
            let label = devices.first { $0.device == path.device }?.label
            let device = label.map { "\($0) (\(path.device.prefix(8)))" } ?? String(path.device.prefix(8))
            var state = path.connected ? "connected" : "not connected"
            if let relay = path.relay { state += " via \(relay)" } else if path.connected { state += " direct" }
            if let rtt = path.rttMs { state += ", \(rtt) ms" }
            lines.append("  \(who), \(device): \(state)")
        }
        return lines.joined(separator: "\n")
    }
}
