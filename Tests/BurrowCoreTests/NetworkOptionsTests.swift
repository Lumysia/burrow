import BurrowCore
import Foundation
import Testing

struct NetworkOptionsTests {
    @Test func optionsKeptBeforeThereWereBellsStillOpen() throws {
        struct Earlier: Encodable {
            let mainlineDHT = false
            let proxy = Proxy.none
            let localDiscovery = false
            let mail = false
            let pushURL = URL(string: "https://ntfy.example/topic")
        }
        let options = try JSONDecoder().decode(NetworkOptions.self, from: JSONEncoder().encode(Earlier()))
        #expect(options == NetworkOptions(mainlineDHT: false, proxy: .none, localDiscovery: false, mail: false))
    }
}
