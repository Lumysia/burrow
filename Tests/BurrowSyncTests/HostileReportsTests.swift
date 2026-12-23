import BurrowCore
import BurrowTestSupport
import Foundation
import Testing
@testable import BurrowSync

@Suite(.timeLimit(.minutes(1)))
struct HostileReportsTests {
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024)

    struct Friends {
        let phone: Device
        let laptop: Device
        let rogue: Device
        let scope: LogScope
    }

    func friends() async throws -> Friends {
        let world = World()
        let (ana, mal) = (world.person(), world.person())
        world.befriend(ana, mal)
        let friends = Friends(phone: try await world.device(of: ana), laptop: try await world.device(of: ana), rogue: try await world.device(of: mal), scope: LogScope(.pair(mal), me: ana))
        for device in [friends.phone, friends.laptop, friends.rogue] { try await device.data.register([note]) }
        for device in [friends.rogue, friends.phone] { await device.engine.catchUp() }
        #expect(try await eventually { await friends.rogue.engine.sessions.values.contains { $0.session.peer == friends.phone.peer } })
        return friends
    }

    @Test func reportsOfEndlessLogsOnlyShowAsWaiting() async throws {
        let friends = try await friends()
        let endless = UInt64(Int64.max)
        let claims = [friends.laptop, friends.rogue].map { Holding(author: $0.peer.device, contiguous: endless, highest: endless) }
        #expect(try await eventually {
            await friends.rogue.engine.say(.holdings(friends.scope, claims))
            return await MainActor.run {
                guard case .fetching(_, _, .max) = friends.phone.history.overall else { return false }
                return friends.phone.history.gaps.count == 2
            }
        })
        _ = try await friends.rogue.engine.append(note.payload("still here"), to: friends.scope)
        #expect(try await eventually { try await friends.phone.engine.database { db in try db.log(friends.scope, friends.rogue.peer.device).contiguous } == 1 })
    }
}

extension SyncEngine {
    func say(_ frame: SyncFrame) {
        for state in sessions.values { state.session.send(frame) }
    }
}
