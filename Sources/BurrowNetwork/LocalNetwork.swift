import BurrowCore
import Foundation

package struct LocalEntry: Hashable, Sendable {
    package let name: String
    package let value: Data

    package init(name: String, value: Data) {
        self.name = name
        self.value = value
    }
}

package protocol LocalNetwork: Sendable {
    func announce(_ entries: [LocalEntry], answeringAt port: UInt16?) async
    func sightings() async -> AsyncStream<[LocalEntry]>
    func route(to name: String) async -> String?
    func stop() async
}
