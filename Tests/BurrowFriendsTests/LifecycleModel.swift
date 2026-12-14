import BurrowCore
@testable import BurrowFriends
import Foundation

struct LifecycleModel: Hashable, Sendable {
    static let owners = [0, 0, 1, 1]
    static let good = Way.code(salt: Data(repeating: 1, count: 16))
    static let revoked = Way.code(salt: Data(repeating: 2, count: 16))
    static let ids = (0..<4).map { try! DeviceID(bytes: Data(repeating: UInt8($0 + 1), count: 32)) }

    struct Device: Hashable, Sendable {
        var bond = Bond()
        var paired = false
        var moved = false
    }

    struct Frame: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case tell(Ask?)
            case answer
        }

        let from: Int
        let to: Int
        let said: Say?
        let seen: Say?
        let kind: Kind
    }

    enum Part: CaseIterable, Sendable {
        case mine, theirs, told, asks, routes
    }

    enum Act: CaseIterable, Sendable {
        case ask, askRevoked, accept, decline, remove
    }

    enum Step: Hashable, Sendable, CustomStringConvertible {
        case act(Int, Act)
        case replaceRoot
        case learnMove(Int)
        case tell(Int, Int)
        case deliver(Int)
        case drop(Int)
        case sync(Int, Int, Part)

        var description: String {
            switch self {
            case .act(let device, let act): "d\(device) \(act)"
            case .replaceRoot: "d2 replaces the root"
            case .learnMove(let device): "d\(device) learns the move"
            case .tell(let from, let to): "d\(from) tells d\(to)"
            case .deliver(let index): "deliver #\(index)"
            case .drop(let index): "drop #\(index)"
            case .sync(let from, let to, let part): "sync \(part) d\(from)->d\(to)"
            }
        }
    }

    var devices = Array(repeating: Device(), count: 4)
    var flight: [Frame] = []
    var said: [Set<Say>] = [[], []]
    var acts = 0
    var moved = false

    static func other(_ device: Int) -> [Int] { owners[device] == 0 ? [2, 3] : [0, 1] }
    static func own(_ device: Int) -> Int { device ^ 1 }

    func merged(_ person: Int) -> Bond {
        devices.indices.filter { Self.owners[$0] == person }.map { devices[$0].bond }.reduce(Bond()) { $0.merged(with: $1) }
    }

    func steps(acts limit: Int, flight cap: Int) -> [Step] {
        var steps: [Step] = []
        if acts < limit {
            for device in devices.indices {
                steps += Act.allCases.map { .act(device, $0) }
            }
            if !moved { steps.append(.replaceRoot) }
        }
        if moved, !devices[3].moved { steps.append(.learnMove(3)) }
        for device in devices.indices where devices[device].bond.tellable && flight.count < cap {
            steps += Self.other(device).map { .tell(device, $0) }
        }
        steps += flight.indices.flatMap { [Step.deliver($0), .drop($0)] }
        for device in devices.indices where devices[device].moved == devices[Self.own(device)].moved {
            steps += Part.allCases.map { .sync(device, Self.own(device), $0) }
        }
        return steps
    }

    func taking(_ step: Step) -> LifecycleModel? {
        var next = self
        switch step {
        case .act(let device, let act):
            let bond = devices[device].bond
            let after: Bond?
            switch act {
            case .ask, .askRevoked:
                let introduced = Introduced(device: Self.ids[Self.other(device)[0]], address: nil, way: act == .ask ? Self.good : Self.revoked, profile: Profile(name: "\(Self.owners[device])"))
                after = bond.sending(introduced, reply: Data(repeating: UInt8(16 + device * 8 + acts), count: 32))
            case .accept: after = try? bond.choosing(.accept)
            case .decline: after = try? bond.choosing(.decline)
            case .remove: after = try? bond.choosing(.remove)
            }
            guard let after, after != bond else { return nil }
            next.devices[device].bond = after
            if let say = after.mine, say != bond.mine { next.said[Self.owners[device]].insert(say) }
            next.acts += 1
        case .replaceRoot:
            next.moved = true
            next.acts += 1
            next.devices[2].moved = true
            next.devices[2].bond = Bond().merged(with: devices[2].bond.carried())
        case .learnMove(let device):
            next.devices[device].moved = true
            next.devices[device].bond = Bond().merged(with: devices[device].bond.carried())
        case .tell(let from, let to):
            let bond = devices[from].bond
            next.flight.append(Frame(from: from, to: to, said: bond.mine, seen: bond.theirs, kind: .tell(bond.ask)))
        case .deliver(let index):
            next.flight.remove(at: index)
            next.receive(flight[index])
        case .drop(let index):
            next.flight.remove(at: index)
        case .sync(let from, let to, let part):
            let merged = devices[to].bond.merged(with: Self.part(devices[from].bond, part))
            guard merged != devices[to].bond else { return nil }
            next.devices[to].bond = merged
        }
        for device in devices.indices { next.settle(device) }
        return next
    }

    mutating func receive(_ frame: Frame) {
        let bond = devices[frame.to].bond
        switch frame.kind {
        case .tell(let ask):
            let incoming = ask.map { Incoming(reply: $0.reply, profile: Profile(name: "\(Self.owners[frame.from])"), device: Self.ids[frame.from], admitted: $0.way == Self.good) }
            let heard = bond.hearing(frame.said, seen: frame.seen, incoming)
            devices[frame.to].bond = heard.bond
            if heard.taken { flight.append(Frame(from: frame.to, to: frame.from, said: heard.bond.mine, seen: heard.bond.theirs, kind: .answer)) }
        case .answer:
            devices[frame.to].bond = bond.hearing(frame.said, seen: frame.seen, nil).bond
        }
    }

    mutating func settle(_ index: Int) {
        if devices[index].bond.stage == .friend { devices[index].paired = true }
        devices[index].bond = devices[index].bond.settled(paired: devices[index].paired)
    }

    static func part(_ bond: Bond, _ part: Part) -> Bond {
        switch part {
        case .mine: Bond(mine: bond.mine)
        case .theirs: Bond(theirs: bond.theirs)
        case .told: Bond(told: bond.told)
        case .asks: Bond(asks: bond.asks)
        case .routes: Bond(routes: bond.routes, profile: bond.profile)
        }
    }

    func completed() -> LifecycleModel {
        var world = self
        for _ in 0..<8 {
            let before = world
            for device in world.devices.indices where world.moved && !world.devices[device].moved && Self.owners[device] == 1 {
                world = world.taking(.learnMove(device)) ?? world
            }
            for device in world.devices.indices {
                for part in Part.allCases { world = world.taking(.sync(device, Self.own(device), part)) ?? world }
            }
            while !world.flight.isEmpty { world = world.taking(.deliver(0))! }
            for device in world.devices.indices where world.devices[device].bond.tellable {
                for target in Self.other(device) { world = world.taking(.tell(device, target))! }
                while !world.flight.isEmpty { world = world.taking(.deliver(0))! }
            }
            if world == before { break }
        }
        return world
    }

    var summary: String {
        devices.enumerated().map { index, device in
            let bond = device.bond
            return "d\(index)[\([bond.mine, bond.theirs, bond.told].map { $0.map { "\($0.seq)\($0.word)\($0.saw)" } ?? "-" }.joined(separator: " ")) \(bond.stage.map(String.init(describing:)) ?? "-")\(device.moved ? " moved" : "")]"
        }.joined(separator: " ")
    }

    static func reachable(_ bond: Bond, paired: Bool) -> Bool {
        !bond.replies.isEmpty || !bond.devices.isEmpty || bond.asks.values.contains { $0.way != nil } || paired
    }

    func broken() -> String? {
        for device in devices.indices {
            let bond = devices[device].bond
            let me = Self.owners[device]
            if let say = bond.mine, !said[me].contains(say) { return "d\(device) holds a say its person never made: \(say)" }
            if let say = bond.theirs, !said[1 - me].contains(say) { return "d\(device) holds a say the other person never made: \(say)" }
            if let say = bond.told, !said[me].contains(say) { return "d\(device) was told a say its person never made: \(say)" }
        }
        for person in 0..<2 {
            let bond = merged(person)
            let paired = devices.indices.contains { Self.owners[$0] == person && devices[$0].paired }
            if bond.owes, !Self.reachable(bond, paired: paired) { return "person \(person) owes a say with no route" }
            if bond.stage == .received, bond.replies.isEmpty, !paired { return "person \(person) holds a request it can't answer" }
        }
        return nil
    }

    static func mirrored(_ stage: FriendStage?) -> FriendStage? {
        switch stage {
        case .received: .sent
        case .sent: .received
        default: stage
        }
    }

    func unsettled() -> String? {
        let done = completed()
        guard !done.devices.contains(where: { $0.bond.ask?.way == Self.revoked }) else { return nil }
        for device in done.devices.indices {
            let bond = done.devices[device].bond
            if bond.owes { return "d\(device) still owes; ended as \(done.summary)" }
            let twin = done.devices[Self.own(device)].bond
            if (bond.mine, bond.theirs) != (twin.mine, twin.theirs) { return "d\(device) and d\(Self.own(device)) disagree" }
        }
        let first = done.devices[0].bond
        let second = done.devices[2].bond
        if first.mine != second.theirs || first.theirs != second.mine { return "a latest say was never delivered" }
        if first.stage ?? .ended != Self.mirrored(second.stage) ?? .ended { return "the two people see \(String(describing: first.stage)) and \(String(describing: second.stage))" }
        if first.mine != done.said[0].max() || second.mine != done.said[1].max() { return "a person's latest say was lost: \(done.devices.map { $0.bond.mine.map(String.init(describing:)) ?? "-" }) made \(done.said)" }
        if first.stage == .friend, first.mine?.yes != true || second.mine?.yes != true { return "friends after a no" }
        return nil
    }
}
