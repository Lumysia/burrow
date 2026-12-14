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

package struct Say: Hashable, Sendable, Comparable, Codable {
    package enum Word: UInt64, Hashable, Sendable {
        case ask = 1
        case accept = 2
        case no = 3
    }

    package let seq: UInt64
    package let word: Word
    package let saw: UInt64

    static let limit: UInt64 = 1 << 30

    package init(seq: UInt64, word: Word, saw: UInt64) {
        self.seq = seq
        self.word = word
        self.saw = saw
    }

    package init?(number: UInt64) {
        guard let word = Word(rawValue: number >> 30 & 3) else { return nil }
        self.init(seq: number >> 32, word: word, saw: number & (Self.limit - 1))
        guard seq > 0, seq < Self.limit else { return nil }
    }

    package var number: UInt64 { seq << 32 | word.rawValue << 30 | saw }
    package var yes: Bool { word != .no }

    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.number < rhs.number }

    package init(from decoder: any Decoder) throws {
        guard let say = Say(number: try decoder.singleValueContainer().decode(UInt64.self)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "say"))
        }
        self = say
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(number)
    }
}

package struct Bond: Hashable, Sendable {
    package var mine: Say?
    package var theirs: Say?
    package var told: Say?
    package var asks: [UInt64: Ask] = [:]
    package var routes: Set<Route> = []
    package var profile: Profile?

    package init(mine: Say? = nil, theirs: Say? = nil, told: Say? = nil, asks: [UInt64: Ask] = [:], routes: Set<Route> = [], profile: Profile? = nil) {
        self.mine = mine
        self.theirs = theirs
        self.told = told
        self.asks = asks
        self.routes = routes
        self.profile = profile
    }

    package var stage: FriendStage? { Self.stage(mine, theirs) }
    package var isEmpty: Bool { mine == nil && theirs == nil }
    package var ask: Ask? { mine.flatMap { $0.word == .ask ? asks[$0.seq] : nil } }

    package var owes: Bool {
        guard let mine else { return false }
        return told.map { $0 < mine } ?? true
    }

    package var replies: [Data] {
        routes.compactMap { if case .reply(let secret) = $0 { secret } else { nil } }
    }

    package var devices: [DeviceID: DeviceAddress?] {
        Dictionary(routes.compactMap { if case .device(let id, let address) = $0 { (id, address) } else { nil } }) { first, second in first ?? second }
    }

    package static func stage(_ mine: Say?, _ theirs: Say?) -> FriendStage? {
        switch (mine, theirs) {
        case (nil, nil):
            return nil
        case (_, let t?) where t.word == .no:
            return mine.map { $0.word == .ask && t.saw < $0.seq } == true ? .sent : .ended
        case (let m?, _) where m.word == .no:
            return theirs.map { $0.word == .ask && m.saw < $0.seq } == true ? .received : .ended
        case (let m?, nil):
            return m.word == .ask ? .sent : nil
        case (nil, let t?):
            return t.word == .ask ? .received : nil
        case (let m?, let t?):
            switch (m.word, t.word) {
            case (.ask, .accept): return t.saw < m.seq ? .sent : .friend
            case (.accept, .ask): return m.saw < t.seq ? .received : .friend
            default: return .friend
            }
        }
    }

    package var tellable: Bool { owes && (mine?.word != .ask || ask != nil) }

    package struct Heard: Hashable, Sendable {
        package let bond: Bond
        package let taken: Bool
        package let took: Bool
    }

    func saying(_ word: Say.Word) -> Bond {
        var next = self
        let seq = Swift.min(Swift.max(mine?.seq ?? 0, theirs?.saw ?? 0) + 1, Say.limit - 1)
        next.mine = Say(seq: seq, word: word, saw: theirs?.seq ?? 0)
        return next
    }

    package func sending(_ introduced: Introduced, reply: Data) -> Bond {
        var next: Bond
        switch stage {
        case .friend:
            return self
        case .received:
            return saying(.accept)
        case .sent:
            guard let mine, let ask = asks[mine.seq], ask.way != introduced.way else { return self }
            next = self
            next.asks[mine.seq] = Ask(reply: ask.reply, way: introduced.way)
        case .ended, nil:
            next = saying(.ask)
            next.asks[next.mine!.seq] = Ask(reply: reply, way: introduced.way)
        }
        next.routes.insert(.device(introduced.device, address: introduced.address))
        next.profile = introduced.profile
        return next
    }

    package func choosing(_ choice: Choice) throws(BurrowError) -> Bond {
        switch (choice, stage) {
        case (.accept, .received):
            return saying(.accept)
        case (.decline, .received), (.remove, .received), (.remove, .sent), (.remove, .friend):
            return saying(.no)
        case (.block, let stage):
            var next = stage == nil || stage == .ended ? self : saying(.no)
            next.told = next.mine
            return next
        default:
            throw .notFound
        }
    }

    package func hearing(_ said: Say?, seen: Say?, _ incoming: Incoming?) -> Heard {
        var next = self
        var took = false
        if let said, theirs.map({ $0 < said }) ?? true {
            let restoring = isEmpty && said.yes && incoming?.admitted == true
            next.theirs = restoring ? Say(seq: said.seq, word: .ask, saw: said.saw) : said
            if next.stage == .received && stage != .received {
                guard let incoming, incoming.admitted else { return Heard(bond: self, taken: false, took: false) }
            }
            took = isEmpty || next.stage == .received && stage != .received
            if let incoming {
                next.routes.insert(.reply(incoming.reply))
                next.routes.insert(.device(incoming.device, address: nil))
                next.profile = incoming.profile
            }
        }
        if let seen, let mine = next.mine {
            next.told = Self.larger(next.told, Swift.min(seen, mine))
        }
        return Heard(bond: next, taken: true, took: took)
    }

    package func settled(paired: Bool) -> Bond {
        guard !owes, stage == .ended || stage == .friend && paired, !asks.isEmpty || !routes.isEmpty || profile != nil else { return self }
        return Bond(mine: mine, theirs: theirs, told: told)
    }

    package func merged(with other: Bond) -> Bond {
        Bond(
            mine: Self.larger(mine, other.mine),
            theirs: Self.larger(theirs, other.theirs),
            told: Self.larger(told, other.told),
            asks: asks.merging(other.asks) { one, two in one.reply.lexicographicallyPrecedes(two.reply) ? two : one },
            routes: routes.union(other.routes),
            profile: profile ?? other.profile
        )
    }

    package func carried() -> Bond {
        var next = self
        if stage == .sent { next.told = nil }
        return next
    }

    package func retired() -> Bond {
        var next = stage == nil || stage == .ended ? self : saying(.no)
        next.told = next.mine
        return Bond(mine: next.mine, theirs: theirs, told: next.told)
    }

    static func larger(_ one: Say?, _ two: Say?) -> Say? {
        [one, two].compactMap { $0 }.max()
    }
}
