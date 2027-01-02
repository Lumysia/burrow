import BurrowCore
import BurrowNetwork
import BurrowPeople
import Foundation

package actor FriendTalk {
    static let answerWait: Duration = .seconds(10)
    static let asksPerWindow = 10
    static let askWindow: Duration = .seconds(600)
    package static let retryPace = LinkKeeper.Pace(sweep: .seconds(15), longest: .seconds(120))

    let circle: Circle
    let people: People
    let network: any Network
    let addresses: FriendAddresses?
    let retryPace: LinkKeeper.Pace
    private let trace = Trace(.requests)
    private var retries: [PersonID: (count: Int, task: Task<Void, Never>)] = [:]
    private var offered: [PersonID: Bond] = [:]
    private var introduced: [PersonID: Introduced] = [:]
    private var asks: [ContinuousClock.Instant] = []
    private var watchers: [Task<Void, Never>] = []
    private var linked: [PeerDevice: Int] = [:]

    package init(circle: Circle, people: People, network: any Network, addresses: FriendAddresses?, retryPace: LinkKeeper.Pace = FriendTalk.retryPace) {
        self.circle = circle
        self.people = people
        self.network = network
        self.addresses = addresses
        self.retryPace = retryPace
    }

    package func start() async {
        let links = network.links
        let changes = await circle.watch()
        for person in owed { offered[person] = circle.state.bonds[person] }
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
        for retry in retries.values { retry.task.cancel() }
        retries = [:]
    }

    package func catchUp() async {
        for retry in retries.values { retry.task.cancel() }
        retries = [:]
        await tell(owed)
        await circle.settleAll()
        for person in circle.state.friends where !linked.keys.contains(where: { $0.person == person }) {
            await findRecovered(person)
        }
    }

    package func handOver() async {
        await tell(owed.filter { offered[$0]?.mine != circle.state.bonds[$0]?.mine || offered[$0] == nil })
    }

    private var owed: [PersonID] { circle.state.bonds.keys.filter(needsTelling) }

    private func tell(_ people: [PersonID]) async {
        await withTaskGroup { group in
            for person in people { group.addTask { await self.tell(person) } }
        }
    }

    private func findRecovered(_ person: PersonID) async {
        guard let addresses, let secret = await circle.recovery(of: person) else { return }
        let day = FindingSlot.day(at: circle.now())
        for card in await addresses.cards(at: [.recovery(secret, day: day), .recovery(secret, day: day - 1)], where: { $0.device.person == person }) {
            guard (try? people.book.listing(of: person))?.device(card.device.device) == nil, let link = try? await network.link(to: card.device) else { continue }
            _ = await exchange(await sayFrame(for: person), on: link)
        }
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
        if needsTelling(person) { _ = await exchange(await sayFrame(for: person), on: link) }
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
        let start = ContinuousClock.now
        let link: any Link
        do {
            link = try await network.link(to: device)
        } catch {
            trace.problem("hello to \(device.logCode) via \(way.logName): no link (\(error)) in \(start.millisecondsSince) ms")
            throw .unreachable
        }
        let answer = await exchange(.hello(way: way), on: link)
        trace.note("hello to \(device.logCode) via \(way.logName): \(answer.logName) in \(start.millisecondsSince) ms")
        switch answer {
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
        guard let introduced = introduced[introduction.person] else {
            trace.problem("request to \(introduction.person.shortCode): not introduced on this run")
            throw .notFound
        }
        try await circle.send(introduced, to: introduction.person)
        trace.note("request to \(introduction.person.shortCode) stored, way \(introduced.way.logName)")
        await tell(introduction.person)
    }

    func needsTelling(_ person: PersonID) -> Bool {
        let state = circle.state
        guard state.bonds[person]?.tellable == true, !state.blocked.contains(person) else { return false }
        return (try? people.book.moved(person))?.confirmed != true
    }

    func tell(_ person: PersonID) async {
        guard needsTelling(person), let bond = circle.state.bonds[person] else { return await told(person) }
        let routed = bond.devices.keys.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let frame = await sayFrame(for: person)
        let word = bond.mine?.word.logName ?? "nothing"
        let target = (try? people.book.moved(person)).flatMap { $0.contested ? nil : $0.new } ?? person
        let listed = ((try? people.book.listing(of: target))?.devices ?? []).map(\.id)
        let devices = routed + listed.filter { !routed.contains($0) }
        await tried(person)
        for device in devices {
            let peer = PeerDevice(person: target, device: device)
            let start = ContinuousClock.now
            let link: any Link
            do {
                link = try await network.link(to: peer)
            } catch {
                trace.problem("tell \(word) to \(peer.logCode): no link (\(error)) in \(start.millisecondsSince) ms")
                continue
            }
            let answer = await exchange(frame, on: link)
            trace.note("tell \(word) to \(peer.logCode): \(answer.logName) in \(start.millisecondsSince) ms")
            if case .say = answer { return await told(person) }
        }
        guard needsTelling(person) else { return await told(person) }
        offered[person] = bond
        retry(person, word: word, devices: devices.count)
    }

    private func retry(_ person: PersonID, word: String, devices: Int) {
        let count = (retries[person]?.count ?? 0) + 1
        let wait = retryPace.wait(afterFailures: count)
        retries[person]?.task.cancel()
        retries[person] = (count, Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.tell(person)
        })
        trace.problem("\(word) to \(person.shortCode) not delivered to \(devices) devices, try \(count), next in \(wait.components.seconds) s")
    }

    private func tried(_ person: PersonID) async {
        let directory = circle.directory
        let now = Date()
        await MainActor.run { directory.tried(person, at: now) }
    }

    private func told(_ person: PersonID) async {
        retries.removeValue(forKey: person)?.task.cancel()
        let directory = circle.directory
        await MainActor.run { directory.tried(person, at: nil) }
    }

    private func sayFrame(for person: PersonID) async -> FriendFrame {
        let bond = circle.state.bonds[person] ?? Bond()
        var request: FriendRequest?
        if let ask = bond.ask {
            request = FriendRequest(profile: await circle.myProfile(), reply: ask.reply, way: ask.way)
        } else if bond.stage == .friend, let secret = await circle.recovery(of: person) {
            request = FriendRequest(profile: await circle.myProfile(), reply: Randomness.bytes(32), way: .restore(proof: circle.restoreProof(secret, for: circle.me.person)))
        }
        return .say(bond.mine, seen: bond.theirs, request: request, moved: try? people.book.change(to: circle.me.person), answer: false)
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
                if case .say(let said, let seen, let request, let moved, _) = answer {
                    if let moved { await people.learn(moved) }
                    _ = await circle.hear(said, seen: seen, request: request, from: link.peer, allowed: false)
                }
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
            let admitted = circle.admits(way, from: peer.person)
            trace.note("hello from \(peer.logCode) via \(way.logName): \(admitted ? "introduced" : "unknown")")
            guard admitted else { return .unknown }
            return .introduce(profile: await circle.myProfile())
        case .say(let said, let seen, let request, let moved, let isAnswer):
            if let moved { await people.learn(moved) }
            let allowed = canAsk()
            let heard = await circle.hear(said, seen: seen, request: request, from: peer, allowed: allowed)
            trace.note("heard \(said?.word.logName ?? "nothing")\(request == nil ? "" : " with request") from \(peer.logCode): \(heard.map { $0.took ? "new" : $0.taken ? "taken" : "not yet" } ?? "failed")\(allowed ? "" : ", over the ask limit")")
            guard let heard else { return nil }
            if heard.took { recordAsk() }
            guard !isAnswer else { return nil }
            return heard.taken ? .say(heard.bond.mine, seen: heard.bond.theirs, request: nil, moved: try? people.book.change(to: circle.me.person), answer: true) : .notYet
        case .pointers(let pointers):
            let person = peer.person
            if person == circle.me.person || circle.state.friends.contains(person) { await addresses?.take(pointers, from: person) }
            return nil
        case .introduce, .unknown, .notYet:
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

extension Optional where Wrapped == Way {
    var logName: String {
        switch self {
        case .invite: "invite"
        case .code: "code"
        case .restore: "restore"
        case nil: "none"
        }
    }
}

extension Optional where Wrapped == FriendFrame {
    var logName: String {
        switch self {
        case .hello: "hello"
        case .introduce: "introduced"
        case .unknown: "unknown"
        case .say(_, _, _, _, let isAnswer): isAnswer ? "answered" : "said"
        case .notYet: "not yet"
        case .pointers: "pointers"
        case nil: "no answer"
        }
    }
}

extension Say.Word {
    var logName: String { "\(self)" }
}
