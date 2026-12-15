import BurrowCore
import BurrowNetwork
import BurrowPeople
import BurrowSync
import Foundation

package struct Reach: Hashable, Sendable {
    package let findings: [Data]
    package let replies: [Data]
    package let ways: [Way]
    package let addresses: [DeviceID: DeviceAddress]
}

extension Circle {
    typealias RecordSource = (KindDescriptor) async throws(BurrowError) -> RecordState

    func bonds(from source: RecordSource) async throws(BurrowError) -> [PersonID: Bond] {
        var bonds: [PersonID: Bond] = [:]
        for (kind, path) in Self.says {
            guard case .maximum(let values) = try await source(kind) else { continue }
            for (key, number) in values {
                if let person = try? PersonID(bytes: key), let say = Say(number: number) { bonds[person, default: Bond()][keyPath: path] = say }
            }
        }
        if case .latest(let values) = try await source(FriendKinds.ask) {
            for (key, value) in values where key.count == PersonID.byteCount + 8 {
                guard let person = try? PersonID(bytes: Data(key.prefix(PersonID.byteCount))), let ask = Self.decoded(Ask.self, value, FriendKinds.ask) else { continue }
                bonds[person, default: Bond()].asks[key.suffix(8).reduce(0) { $0 << 8 | UInt64($1) }] = ask
            }
        }
        if case .set(let values) = try await source(FriendKinds.route) {
            for value in values {
                if let entry = Self.decoded(FriendRoute.self, value, FriendKinds.route) { bonds[entry.person, default: Bond()].routes.insert(entry.route) }
            }
        }
        if case .latest(let values) = try await source(FriendKinds.profile) {
            for (key, value) in values {
                if let person = try? PersonID(bytes: key), let profile = Self.decoded(Profile.self, value, FriendKinds.profile) { bonds[person, default: Bond()].profile = profile }
            }
        }
        return bonds
    }

    func write(_ new: Bond, over old: Bond, for person: PersonID) async throws(BurrowError) {
        let key = person.bytes
        if new.profile != old.profile {
            try await engine.apply(.set(key: key, value: try new.profile.map { (profile) throws(BurrowError) in try Self.encoded(profile) }), to: FriendKinds.profile.name)
        }
        for (epoch, ask) in new.asks where old.asks[epoch] != ask {
            try await engine.apply(.set(key: Self.askKey(person, epoch), value: try Self.encoded(ask)), to: FriendKinds.ask.name)
        }
        for route in new.routes.subtracting(old.routes) {
            try await engine.apply(.insert(try Self.encoded(FriendRoute(person: person, route: route))), to: FriendKinds.route.name)
        }
        for (kind, path) in Self.says {
            if let say = new[keyPath: path], old[keyPath: path].map({ $0 < say }) ?? true { try await engine.apply(.raise(key: key, to: say.number), to: kind.name) }
        }
        for route in old.routes.subtracting(new.routes) {
            try await engine.apply(.remove(try Self.encoded(FriendRoute(person: person, route: route))), to: FriendKinds.route.name)
        }
        for epoch in old.asks.keys where new.asks[epoch] == nil {
            try await engine.apply(.set(key: Self.askKey(person, epoch), value: nil), to: FriendKinds.ask.name)
        }
    }

    static let says: [(KindDescriptor, WritableKeyPath<Bond, Say?> & Sendable)] = [(FriendKinds.mine, \.mine), (FriendKinds.theirs, \.theirs), (FriendKinds.told, \.told)]

    static func askKey(_ person: PersonID, _ epoch: UInt64) -> Data {
        person.bytes + withUnsafeBytes(of: epoch.bigEndian) { Data($0) }
    }

    @discardableResult
    func act(on person: PersonID, _ change: (Bond) throws(BurrowError) -> Bond) async throws(BurrowError) -> Bond {
        try await changingBonds { () async throws(BurrowError) -> Bond in
            let old = snapshot.current.bonds[person] ?? Bond()
            let new = try change(old).settled(paired: await paired(person))
            try await write(new, over: old, for: person)
            await refresh()
            return new
        }
    }

    package func send(_ introduced: Introduced, to person: PersonID) async throws(BurrowError) {
        guard person != me.person else { throw .invalid }
        try await act(on: person) { $0.sending(introduced, reply: Randomness.bytes(32)) }
    }

    package func choose(_ choice: Choice, for person: PersonID) async throws(BurrowError) {
        guard person != me.person else { throw .invalid }
        try await act(on: person) { (bond) throws(BurrowError) in try bond.choosing(choice) }
    }

    package func hear(_ said: Say?, seen: Say?, request: FriendRequest?, from peer: PeerDevice, allowed: Bool) async -> Bond.Heard? {
        let person = counterpart(of: peer.person)
        let incoming = request.flatMap { request in
            allowed && request.reply.count == 32 ? Incoming(reply: request.reply, profile: request.profile, device: peer.device, admitted: admits(request.way, from: person)) : nil
        }
        guard allowed || snapshot.current.bonds[person]?.isEmpty == false else { return Bond.Heard(bond: Bond(), taken: false, took: false) }
        var heard: Bond.Heard?
        do {
            try await act(on: person) { bond in
                let result = bond.hearing(said, seen: seen, incoming)
                heard = result
                return result.bond
            }
        } catch {
            return nil
        }
        if heard?.took == true, case .invite(let ticket) = request?.way, !snapshot.current.uses(of: ticket.id).contains(person) { try? await use(ticket.id, by: person) }
        return heard
    }

    nonisolated func counterpart(of person: PersonID) -> PersonID {
        guard snapshot.current.bonds[person]?.isEmpty ?? true, let old = try? people.book.mover(to: person), snapshot.current.bonds[old] != nil else { return person }
        return old
    }

    package func settleAll() async {
        for person in snapshot.current.bonds.keys {
            let bond = snapshot.current.bonds[person] ?? Bond()
            if bond.settled(paired: await paired(person)) != bond { _ = try? await act(on: person) { $0 } }
        }
    }

    package func reach(_ person: PersonID) async -> Reach {
        let bond = snapshot.current.bonds[person] ?? Bond()
        let findings = bond.stage == .friend || bond.owes ? await friendSecrets(FriendKinds.finding, of: person) : []
        return Reach(findings: findings, replies: bond.replies, ways: bond.asks.values.compactMap(\.way), addresses: bond.devices.compactMapValues { $0 })
    }

    func paired(_ person: PersonID) async -> Bool {
        let pair = LogScope(.pair(person), me: me.person)
        guard await secret(FriendKinds.finding, in: pair, of: person) != nil else { return false }
        return await pairProfile(of: person) != nil
    }

    package func followMoves() async {
        for person in snapshot.current.bonds.keys { try? await follow(person) }
    }

    func follow(_ old: PersonID) async throws(BurrowError) {
        guard let move = try people.book.moved(old), move.confirmed, !move.contested, move.new != me.person else { return }
        try await changingBonds { () async throws(BurrowError) in
            let state = snapshot.current
            guard let bond = state.bonds[old], bond.stage != nil, bond.stage != .ended || bond.owes else { return }
            let current = state.bonds[move.new] ?? Bond()
            try await write(current.merged(with: bond), over: current, for: move.new)
            if let nickname = state.nicknames[old], state.nicknames[move.new] == nil { try await engine.apply(.set(key: move.new.bytes, value: Data(nickname.utf8)), to: FriendKinds.nickname.name) }
            if state.muted.contains(old) { try await engine.apply(.insert(move.new.bytes), to: FriendKinds.muted.name) }
            if state.blocked.contains(old) { try await engine.apply(.insert(move.new.bytes), to: FriendKinds.blocked.name) }
            try await write(bond.retired(), over: bond, for: old)
            await refresh()
        }
    }

    func takeOwnMove() async throws(BurrowError) {
        guard let old = try people.book.confirmedMove(to: me.person) else { return }
        let engine = engine
        let source: RecordSource = { (kind) throws(BurrowError) in
            guard case .record(let rule, _) = kind.category else { throw .wrongCategory(kind.name) }
            return try await engine.records(of: kind.name, rule: rule, in: .own(old), of: old)
        }
        let marker = old.bytes
        if case .latest(let values) = try await engine.state(of: FriendKinds.settings.name), values[FriendSetting.movedFrom.key] != marker {
            for kind in FriendKinds.moved {
                switch try await source(kind) {
                case .latest(let values):
                    for (key, value) in values where !(kind == FriendKinds.settings && key == FriendSetting.movedFrom.key) {
                        try await engine.apply(.set(key: key, value: value), to: kind.name)
                    }
                case .set(let values):
                    for value in values { try await engine.apply(.insert(value), to: kind.name) }
                case .maximum(let values):
                    for (key, value) in values { try await engine.apply(.raise(key: key, to: value), to: kind.name) }
                case .perDevice:
                    break
                }
            }
            try await engine.apply(.set(key: FriendSetting.movedFrom.key, value: marker), to: FriendKinds.settings.name)
        }
        await refresh()
        for (person, bond) in try await bonds(from: source) {
            let current = snapshot.current.bonds[person] ?? Bond()
            let carried = current.merged(with: bond.carried())
            if carried != current { try await write(carried, over: current, for: person) }
        }
        await refresh()
    }
}
