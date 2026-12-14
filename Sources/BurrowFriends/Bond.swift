import BurrowCore
import BurrowNetwork
import Foundation

package enum Route: Hashable, Sendable, Codable {
    case reply(Data)
    case device(DeviceID, address: DeviceAddress?)
}

package struct FriendRoute: Hashable, Sendable, Codable {
    package let person: PersonID
    package let route: Route

    package init(person: PersonID, route: Route) {
        self.person = person
        self.route = route
    }
}

package struct Ask: Hashable, Sendable, Codable {
    package let reply: Data
    package let way: Way?

    package init(reply: Data, way: Way?) {
        self.reply = reply
        self.way = way
    }
}

package struct Introduced: Hashable, Sendable {
    package let device: DeviceID
    package let address: DeviceAddress?
    package let way: Way?
    package let profile: Profile

    package init(device: DeviceID, address: DeviceAddress?, way: Way?, profile: Profile) {
        self.device = device
        self.address = address
        self.way = way
        self.profile = profile
    }
}

package struct Incoming: Hashable, Sendable {
    package let reply: Data
    package let profile: Profile
    package let device: DeviceID
    package let admitted: Bool

    package init(reply: Data, profile: Profile, device: DeviceID, admitted: Bool) {
        self.reply = reply
        self.profile = profile
        self.device = device
        self.admitted = admitted
    }
}

package enum Choice: Hashable, Sendable, CaseIterable {
    case accept
    case decline
    case remove
    case block
}

package struct Bond: Hashable, Sendable {
    package var friendship: Friendship?
    package var told: UInt64 = 0
    package var asks: [UInt64: Ask] = [:]
    package var routes: Set<Route> = []
    package var profile: Profile?

    package init(friendship: Friendship? = nil, told: UInt64 = 0, asks: [UInt64: Ask] = [:], routes: Set<Route> = [], profile: Profile? = nil) {
        self.friendship = friendship
        self.told = told
        self.asks = asks
        self.routes = routes
        self.profile = profile
    }

    package var stage: FriendStage? { friendship?.stage }
    package var number: UInt64 { friendship?.number ?? 0 }
    package var owes: Bool { stage != nil && stage != .received && told < number }
    package var ask: Ask? { friendship.flatMap { asks[$0.epoch] } }

    package var replies: [Data] {
        routes.compactMap { if case .reply(let secret) = $0 { secret } else { nil } }
    }

    package var devices: [DeviceID: DeviceAddress?] {
        Dictionary(routes.compactMap { if case .device(let id, let address) = $0 { (id, address) } else { nil } }) { first, second in first ?? second }
    }

    package struct Heard: Hashable, Sendable {
        package let bond: Bond
        package let reply: TalkStage
        package let took: Bool
    }

    package func sending(_ introduced: Introduced, reply: Data) -> Bond {
        var next = self
        switch friendship {
        case .some(let current) where current.stage == .friend:
            return self
        case .some(let current) where current.stage == .received:
            next.friendship = current.moved(to: .friend)
            return next
        case .some(let current) where current.stage == .sent:
            guard !asks.values.contains(where: { $0.way == introduced.way }) else { return self }
            next.friendship = Friendship(epoch: current.epoch + 1, stage: .sent)
        default:
            next.friendship = (friendship ?? Self.start).moved(to: .sent)
        }
        next.asks[next.number >> 3] = Ask(reply: reply, way: introduced.way)
        next.routes.insert(.device(introduced.device, address: introduced.address))
        next.profile = introduced.profile
        return next
    }

    package func choosing(_ choice: Choice) throws(BurrowError) -> Bond {
        var next = self
        switch (choice, friendship) {
        case (.accept, .some(let current)) where current.stage == .received:
            next.friendship = current.moved(to: .friend)
        case (.decline, .some(let current)) where current.stage == .received,
             (.remove, .some(let current)) where current.stage != .ended:
            next.friendship = current.moved(to: .ended)
        case (.block, .some(let current)):
            next.friendship = current.stage == .ended ? current : current.moved(to: .ended)
            next.told = max(told, next.number)
        case (.block, nil):
            return self
        default:
            throw .notFound
        }
        return next
    }

    package func hearing(_ theirs: TalkStage, _ incoming: Incoming?, about told: UInt64?) -> Heard {
        var next = self
        var took = false
        let reply: TalkStage
        switch (theirs, stage) {
        case (.asked, .received):
            if let incoming, !replies.contains(incoming.reply) {
                next.routes = routes.filter { if case .reply = $0 { false } else { true } }
                next.routes.insert(.reply(incoming.reply))
                next.routes.insert(.device(incoming.device, address: nil))
                next.profile = incoming.profile
                took = true
            }
            reply = .heard
        case (.asked, .ended) where owes:
            reply = .ended
        case (.asked, .ended), (.asked, nil), (.friends, nil):
            guard let incoming, incoming.admitted else {
                reply = .ended
                break
            }
            next.friendship = (friendship ?? Self.start).moved(to: .received)
            next.routes.insert(.reply(incoming.reply))
            next.routes.insert(.device(incoming.device, address: nil))
            next.profile = incoming.profile
            took = true
            reply = .heard
        case (.asked, .sent), (.friends, .sent):
            next.friendship = friendship?.moved(to: .friend)
            reply = .friends
        case (.ended, .sent), (.ended, .received), (.ended, .friend):
            next.friendship = friendship?.moved(to: .ended)
            reply = .ended
        case (_, .some(let mine)):
            reply = Self.said(mine)
        case (_, nil):
            reply = .ended
        }
        if Self.agree(theirs, next.stage) {
            next.told = max(next.told, next.number)
        } else if let told, Self.agree(theirs, Friendship(number: told)?.stage) {
            next.told = max(next.told, told)
        }
        return Heard(bond: next, reply: reply, took: took)
    }

    package func settled(paired: Bool) -> Bond {
        guard let stage, told >= number, stage == .ended || stage == .friend && paired, asks.count + routes.count > 0 || profile != nil else { return self }
        return Bond(friendship: friendship, told: told)
    }

    package func carried() -> Bond? {
        var next = self
        switch stage {
        case .received, nil: return nil
        case .sent: next.told = 0
        case .friend, .ended: next.told = number
        }
        return next
    }

    package func followed() -> Bond {
        var next = self
        switch stage {
        case .sent: next.told = 0
        case .friend: next.told = number
        case .received, .ended, nil: break
        }
        return next
    }

    package func quietlyEnded() -> Bond {
        guard let friendship, friendship.stage != .ended else { return self }
        var next = Bond(friendship: friendship.moved(to: .ended))
        next.told = next.number
        return next
    }

    package static func said(_ stage: FriendStage) -> TalkStage {
        switch stage {
        case .received: .heard
        case .sent: .asked
        case .friend: .friends
        case .ended: .ended
        }
    }

    static func agree(_ theirs: TalkStage, _ mine: FriendStage?) -> Bool {
        switch (theirs, mine) {
        case (.heard, .sent), (.friends, .friend), (.ended, .ended): true
        default: false
        }
    }

    static let start = Friendship(epoch: 0, stage: .ended)
}
