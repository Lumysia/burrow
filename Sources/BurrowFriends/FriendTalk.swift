import BurrowCore
import BurrowPeople
import Foundation

package actor FriendTalk {
    static let answerWait: Duration = .seconds(10)
    static let asksPerWindow = 10
    static let askWindow: Duration = .seconds(600)

    let circle: Circle
    let people: People
    let network: any Network
    let addresses: FriendAddresses?
    private var introduced: [PersonID: Introduced] = [:]
    private var asks: [ContinuousClock.Instant] = []
    private var watchers: [Task<Void, Never>] = []
    private var linked: [PeerDevice: Int] = [:]

    package init(circle: Circle, people: People, network: any Network, addresses: FriendAddresses?) {
        self.circle = circle
        self.people = people
        self.network = network
        self.addresses = addresses
    }

    package func start() async {
        let links = network.links
        let changes = await circle.watch()
        watchers = [
            Task { [weak self] in
                for await link in links { await self?.adopt(link) }
            },
            Task { [weak self] in
                for await persons in changes {
                    for person in persons { await self?.tell(person) }
                }
            },
        ]
    }

    package func close() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
    }

    package func catchUp() async {
        for person in circle.state.bonds.keys where needsTelling(person) {
            await tell(person)
        }
        await circle.settleAll()
        for person in circle.state.friends where !linked.keys.contains(where: { $0.person == person }) {
            await findRecovered(person)
        }
    }

    private func findRecovered(_ person: PersonID) async {
        guard let addresses, let secret = await circle.recovery(of: person) else { return }
        let day = FindingSlot.day(at: circle.now())
        guard let card = await addresses.card(at: [.recovery(secret, day: day), .recovery(secret, day: day - 1)]), card.device.person == person,
              (try? people.book.listing(of: person))?.device(card.device.device) == nil
        else { return }
        guard let link = try? await network.link(to: card.device) else { return }
        _ = await exchange(stageFrame(for: person), on: link, about: nil)
    }

    private func adopt(_ link: any Link) async {
        let incoming = link.incoming
        let peer = link.peer
        linked[peer, default: 0] += 1
        Task { [weak self] in
            for await channel in incoming { await self?.serve(channel) }
            await self?.unlinked(peer)
        }
        let person = link.peer.person
        if let addresses, person == circle.me.person || circle.state.friends.contains(person) {
            let pointers = await addresses.pointers()
            if !pointers.isEmpty { await post(.pointers(pointers), on: link) }
        }
        if needsTelling(person) { _ = await exchange(stageFrame(for: person), on: link, about: circle.state.bonds[person]?.number) }
    }

    private func unlinked(_ peer: PeerDevice) {
        linked[peer, default: 1] -= 1
        if linked[peer] == 0 { linked[peer] = nil }
    }

    private func post(_ frame: FriendFrame, on link: any Link) async {
        guard let channel = try? await link.open(FriendFrame.channel), let bytes = try? Wire.encode(frame) else { return }
        try? await channel.send(bytes)
        await channel.close()
    }

    package func lookUp(_ invite: InviteLink) async throws(BurrowError) -> Introduction {
        try await lookUp(PeerDevice(person: invite.person, device: invite.device), way: .invite(invite.ticket))
    }

    package func lookUp(_ device: PeerDevice, way: Way?) async throws(BurrowError) -> Introduction {
        guard device.person != circle.me.person else { throw .invalid }
        guard let link = try? await network.link(to: device) else { throw .unreachable }
        switch await exchange(.hello(way: way), on: link, about: nil) {
        case .introduce(let profile):
            introduced[device.person] = Introduced(device: device.device, address: await addresses?.cachedAddress(of: device), way: way, profile: profile)
            return Introduction(person: device.person, profile: profile)
        case .unknown:
            throw .notFound
        default:
            throw .unreachable
        }
    }

    package func sendRequest(to introduction: Introduction) async throws(BurrowError) {
        guard let introduced = introduced[introduction.person] else { throw .notFound }
        try await circle.send(introduced, to: introduction.person)
        await tell(introduction.person)
    }

    func needsTelling(_ person: PersonID) -> Bool {
        let state = circle.state
        guard state.bonds[person]?.owes == true, !state.blocked.contains(person) else { return false }
        return (try? people.book.moved(person))?.confirmed != true
    }

    func tell(_ person: PersonID) async {
        guard needsTelling(person), let bond = circle.state.bonds[person] else { return }
        let routed = bond.devices.keys.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let listed = ((try? people.book.listing(of: person))?.devices ?? []).map(\.id)
        let frame = await stageFrame(for: person)
        for device in routed + listed.filter({ !routed.contains($0) }) {
            guard let link = try? await network.link(to: PeerDevice(person: person, device: device)) else { continue }
            if await exchange(frame, on: link, about: bond.number) != nil { return }
        }
    }

    private func stageFrame(for person: PersonID) async -> FriendFrame {
        let bond = circle.state.bonds[person] ?? Bond()
        switch bond.stage {
        case .sent:
            guard let ask = bond.ask else { return .stage(.asked, request: nil, answer: false) }
            return .stage(.asked, request: FriendRequest(profile: await circle.myProfile(), reply: ask.reply, way: ask.way), answer: false)
        case .friend:
            guard let secret = await circle.recovery(of: person) else { return .stage(.friends, request: nil, answer: false) }
            let request = FriendRequest(profile: await circle.myProfile(), reply: Randomness.bytes(32), way: .restore(proof: circle.restoreProof(secret, for: circle.me.person)))
            return .stage(.friends, request: request, answer: false)
        case .received, .ended, nil:
            return .stage(bond.stage.map(Bond.said) ?? .ended, request: nil, answer: false)
        }
    }

    private func exchange(_ frame: FriendFrame, on link: any Link, about told: UInt64?) async -> FriendFrame? {
        guard let channel = try? await link.open(FriendFrame.channel), let bytes = try? Wire.encode(frame) else { return nil }
        let deadline = Task {
            try await Task.sleep(for: Self.answerWait)
            await channel.close()
        }
        defer { deadline.cancel() }
        guard (try? await channel.send(bytes)) != nil else { return nil }
        do {
            for try await reply in channel.messages {
                guard let answer = try? Wire.decode(FriendFrame.self, from: reply, limit: FriendFrame.maximumBytes) else { break }
                if case .stage(let stage, let request, _) = answer { _ = await circle.hear(stage, request: request, from: link.peer, about: told, allowed: false) }
                await channel.close()
                return answer
            }
        } catch {}
        await channel.close()
        return nil
    }

    private func serve(_ channel: any Channel) async {
        guard channel.name == FriendFrame.channel else { return await channel.close() }
        do {
            for try await bytes in channel.messages {
                guard let frame = try? Wire.decode(FriendFrame.self, from: bytes, limit: FriendFrame.maximumBytes) else { break }
                guard let reply = await answer(frame, from: channel.peer), let encoded = try? Wire.encode(reply) else { continue }
                try await channel.send(encoded)
            }
        } catch {}
        await channel.close()
    }

    private func answer(_ frame: FriendFrame, from peer: PeerDevice) async -> FriendFrame? {
        switch frame {
        case .hello(let way):
            guard circle.admits(way, from: peer.person) else { return .unknown }
            return .introduce(profile: await circle.myProfile())
        case .stage(let stage, let request, let isAnswer):
            let allowed = canAsk()
            guard let heard = await circle.hear(stage, request: request, from: peer, about: nil, allowed: allowed) else { return nil }
            if heard.took { recordAsk() }
            return isAnswer ? nil : .stage(heard.reply, request: nil, answer: true)
        case .pointers(let pointers):
            let person = peer.person
            if person == circle.me.person || circle.state.friends.contains(person) { await addresses?.take(pointers) }
            return nil
        case .introduce, .unknown:
            return nil
        }
    }

    private func canAsk() -> Bool {
        let now = ContinuousClock.now
        asks.removeAll { now - $0 > Self.askWindow }
        return asks.count < Self.asksPerWindow
    }

    private func recordAsk() {
        asks.append(.now)
    }
}
