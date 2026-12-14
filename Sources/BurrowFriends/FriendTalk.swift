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

    struct Introduced {
        let device: PeerDevice
        let way: Way?
        let profile: Profile
    }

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
        for person in circle.state.friendships.keys where needsTelling(person) {
            await tell(person)
        }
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
        _ = await exchange(stageFrame(for: person), on: link)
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
        if needsTelling(person) { _ = await exchange(stageFrame(for: person), on: link) }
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
        switch await exchange(.hello(way: way), on: link) {
        case .introduce(let profile):
            introduced[device.person] = Introduced(device: device, way: way, profile: profile)
            return Introduction(person: device.person, profile: profile)
        case .unknown:
            throw .notFound
        default:
            throw .unreachable
        }
    }

    package func sendRequest(to introduction: Introduction) async throws(BurrowError) {
        guard let introduced = introduced[introduction.person] else { throw .notFound }
        let person = introduction.person
        switch circle.state.stage(of: person) {
        case .friend, .sent:
            return
        case .received:
            try await circle.answer(person, with: .friend)
        case .ended, nil:
            let note = FriendNote(profile: introduced.profile, route: .reply(Randomness.bytes(32)), way: introduced.way, device: introduced.device)
            try await circle.move(person, to: .sent, note: note)
        }
        await tell(person)
    }

    func needsTelling(_ person: PersonID) -> Bool {
        let state = circle.state
        guard let note = circle.owes(person), !note.heard, !state.blocked.contains(person), state.stage(of: person) != .received else { return false }
        return (try? people.book.moved(person))?.confirmed != true
    }

    func tell(_ person: PersonID) async {
        guard needsTelling(person) else { return }
        let first = circle.state.notes[person]?.device
        let listed = ((try? people.book.listing(of: person))?.devices ?? []).map { PeerDevice(person: person, device: $0.id) }
        for device in ([first].compactMap { $0 } + listed.filter { $0 != first }) {
            guard let link = try? await network.link(to: device) else { continue }
            if await exchange(stageFrame(for: person), on: link) != nil { return }
        }
    }

    private func stageFrame(for person: PersonID) async -> FriendFrame {
        let state = circle.state
        switch state.stage(of: person) {
        case .sent:
            let note = state.notes[person]
            let request = FriendRequest(profile: await circle.myProfile(), reply: note?.reply ?? Data(count: 32), way: note?.way)
            return .stage(.asked, request: request, answer: false)
        case .received: return .stage(.heard, request: nil, answer: false)
        case .friend:
            guard let secret = await circle.recovery(of: person) else { return .stage(.friends, request: nil, answer: false) }
            let request = FriendRequest(profile: await circle.myProfile(), reply: Randomness.bytes(32), way: .restore(proof: circle.restoreProof(secret, for: circle.me.person)))
            return .stage(.friends, request: request, answer: false)
        case .ended, nil: return .stage(.ended, request: nil, answer: false)
        }
    }

    private func exchange(_ frame: FriendFrame, on link: any Link) async -> FriendFrame? {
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
                if case .stage(let stage, _, _) = answer { await heard(answer, stage, from: link.peer) }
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
        case .stage(let stage, _, _):
            return await heard(frame, stage, from: peer)
        case .pointers(let pointers):
            let person = peer.person
            if person == circle.me.person || circle.state.friends.contains(person) { await addresses?.take(pointers) }
            return nil
        case .introduce, .unknown:
            return nil
        }
    }

    @discardableResult
    private func heard(_ frame: FriendFrame, _ stage: TalkStage, from peer: PeerDevice) async -> FriendFrame? {
        guard case .stage(_, let request, let isAnswer) = frame else { return nil }
        let person = peer.person
        let reply: TalkStage
        switch (stage, circle.state.stage(of: person)) {
        case (.asked, .friend), (.heard, .friend):
            reply = .friends
        case (.friends, .friend), (.ended, .ended):
            await circle.settle(person, heard: false)
            reply = stage
        case (.asked, .sent), (.friends, .sent):
            try? await circle.move(person, to: .friend, note: nil)
            reply = .friends
        case (.asked, .received), (.friends, .received), (.heard, .received):
            reply = .heard
        case (.asked, .ended), (.asked, nil):
            reply = await take(request, from: peer) ? .heard : .ended
        case (.friends, nil):
            _ = await take(request, from: peer)
            reply = .heard
        case (.friends, .ended), (.heard, .ended), (.heard, nil), (.ended, nil):
            reply = .ended
        case (.ended, .sent), (.ended, .friend), (.ended, .received):
            try? await circle.move(person, to: .ended, note: nil)
            reply = .ended
        case (.heard, .sent):
            await circle.settle(person, heard: true)
            reply = .asked
        }
        guard !isAnswer else { return nil }
        return .stage(reply, request: nil, answer: true)
    }

    private func take(_ request: FriendRequest?, from peer: PeerDevice) async -> Bool {
        let person = peer.person
        guard let request, request.reply.count == 32, circle.admits(request.way, from: person), allowAsk() else { return false }
        do {
            if case .invite(let ticket) = request.way { try await circle.use(ticket.id, by: person) }
            let note = FriendNote(profile: request.profile, route: .reply(request.reply), device: peer, heard: true)
            try await circle.move(person, to: .received, note: note)
            return true
        } catch {
            return false
        }
    }

    private func allowAsk() -> Bool {
        let now = ContinuousClock.now
        asks.removeAll { now - $0 > Self.askWindow }
        guard asks.count < Self.asksPerWindow else { return false }
        asks.append(now)
        return true
    }
}
