import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

final class LinkConversation: Sendable {
    let steps: AsyncThrowingStream<LinkingStep, any Error>
    let output: AsyncThrowingStream<LinkingStep, any Error>.Continuation
    private let decisions: AsyncStream<Bool>
    private let decide: AsyncStream<Bool>.Continuation
    let frames: AsyncStream<LinkFrame>
    private let received: AsyncStream<LinkFrame>.Continuation
    private let channel = Mutex<(any Channel)?>(nil)
    private let work = Mutex<Task<Void, Never>?>(nil)

    init() {
        (steps, output) = AsyncThrowingStream<LinkingStep, any Error>.makeStream()
        (decisions, decide) = AsyncStream<Bool>.makeStream()
        (frames, received) = AsyncStream<LinkFrame>.makeStream()
    }

    func run(_ body: @escaping @Sendable (LinkConversation) async throws(BurrowError) -> Void) {
        work.withLock { work in
            work = Task {
                do {
                    try await body(self)
                    self.channel.withLock { $0 = nil }
                    self.output.finish()
                } catch {
                    await self.refuse()
                    self.output.finish(throwing: error)
                }
            }
        }
    }

    func use(_ channel: any Channel, reading messages: sending AsyncThrowingStream<Data, any Error>.Iterator) throws(BurrowError) {
        let isFirst = self.channel.withLock { used in
            guard used == nil else { return false }
            used = channel
            return true
        }
        guard isFirst else { throw .notAllowed }
        Task { [self] in
            var messages = messages
            while let frame = try? await LinkFrame.next(from: &messages), frame != .refused {
                received.yield(frame)
            }
            received.finish()
            work.withLock { $0?.cancel() }
        }
    }

    func send(_ frame: LinkFrame) async throws(BurrowError) {
        guard let channel = channel.withLock({ $0 }) else { throw .closed }
        do { try await channel.send(try frame.encoded()) } catch { throw .unreachable }
    }

    func answer() async -> Data? {
        let answer = try? await within(LinkFrame.answerLimit) { [frames] in
            var iterator = frames.makeAsyncIterator()
            guard case .answer(let shown) = try await LinkFrame.next(from: &iterator), shown.count == LinkOffer.numberBytes else { throw BurrowError.notAllowed }
            return shown
        }
        return answer ?? nil
    }

    func confirm(_ match: Bool) {
        decide.yield(match)
    }

    func decision() async throws(BurrowError) {
        var answers = decisions.makeAsyncIterator()
        guard await answers.next() == true else { throw .notAllowed }
    }

    func refuse() async {
        guard let channel = channel.withLock({ current in defer { current = nil }; return current }) else { return }
        try? await channel.send(LinkFrame.refused.encoded())
        await channel.close()
    }

    func cancel() async {
        decide.finish()
        await refuse()
        work.withLock { $0?.cancel() }
    }
}

package struct JoinedDevice: Sendable {
    package let person: LocalPerson
    package let list: SignedDeviceList
    package let introducer: PeerDevice
    package let introducerAddress: DeviceAddress?
}

package final class NewDeviceLink: Linking {
    package let offer: LinkOffer
    let signer: SigningKey
    private let conversation = LinkConversation()
    private let outcome = Mutex<JoinedDevice?>(nil)

    package init(named name: String, signer: SigningKey, network: any Network, at peer: PeerDevice, address: DeviceAddress? = nil) {
        self.signer = signer
        offer = LinkOffer(peer: peer, key: signer.verifyingKey.digest, secret: Randomness.bytes(LinkOffer.secretBytes), address: address)
        conversation.run { [offer, weak self] conversation throws(BurrowError) in
            conversation.output.yield(.showCode(offer.code))
            guard let hello = await Self.firstHello(on: network.links, offer: offer, conversation: conversation) else { throw .closed }
            let joined = try await Self.serve(hello, name: name, signer: signer, conversation: conversation)
            self?.outcome.withLock { $0 = joined }
            let device = joined.person.listed.id
            conversation.output.yield(.linked(Device(id: device, name: name, isThisDevice: true, isKeeper: joined.list.listing?.keeper == device)))
        }
    }

    package var steps: AsyncThrowingStream<LinkingStep, any Error> { conversation.steps }

    package var joined: JoinedDevice? { outcome.withLock { $0 } }

    package func confirm(wordsMatch: Bool) async { conversation.confirm(wordsMatch) }

    package func approve(with phrase: RecoveryPhrase) async throws(BurrowError) { throw .notAllowed }

    package func cancel() async { await conversation.cancel() }

    private struct Hello {
        let listing: DeviceListing
        let address: DeviceAddress?
        let peer: PeerDevice
        let words: [String]
    }

    private static func firstHello(on links: AsyncStream<any Link>, offer: LinkOffer, conversation: LinkConversation) async -> Hello? {
        let (hellos, heard) = AsyncStream<Hello>.makeStream()
        return await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withDiscardingTaskGroup { attempts in
                    for await link in links {
                        attempts.addTask {
                            _ = try? await within(LinkFrame.answerLimit) {
                                heard.yield(try await Self.hello(on: link, offer: offer, conversation: conversation))
                            }
                        }
                    }
                }
                heard.finish()
            }
            var first = hellos.makeAsyncIterator()
            let hello = await first.next()
            group.cancelAll()
            return hello
        }
    }

    private static func hello(on link: any Link, offer: LinkOffer, conversation: LinkConversation) async throws(BurrowError) -> Hello {
        var incoming = link.incoming.makeAsyncIterator()
        var channel: (any Channel)?
        while let next = await incoming.next() {
            if next.name == LinkOffer.channel { channel = next; break }
        }
        guard let channel else { throw .closed }
        do {
            var messages = channel.messages.makeAsyncIterator()
            guard case .hello(let proof, let commitment, let list, let address) = try await LinkFrame.next(from: &messages), proof == offer.proof(for: list),
                  let listing = list.verified(), listing.person == channel.peer.person, listing.device(channel.peer.device) != nil
            else { throw BurrowError.notAllowed }
            let shown = Randomness.bytes(LinkOffer.numberBytes)
            try await channel.send(LinkFrame.answer(shown).encoded())
            guard case .reveal(let scanning) = try await LinkFrame.next(from: &messages), scanning.count == LinkOffer.numberBytes,
                  offer.commitment(to: scanning) == commitment
            else { throw BurrowError.notAllowed }
            try conversation.use(channel, reading: messages)
            return Hello(listing: listing, address: address, peer: channel.peer, words: offer.words(for: list, scanning: scanning, shown: shown))
        } catch {
            await channel.close()
            throw .notAllowed
        }
    }

    private static func serve(_ hello: Hello, name: String, signer: SigningKey, conversation: LinkConversation) async throws(BurrowError) -> JoinedDevice {
        var frames = conversation.frames.makeAsyncIterator()
        let listing = hello.listing
        conversation.output.yield(.compare(words: hello.words))
        try await conversation.decision()
        try await conversation.send(.join(name: name, key: signer.verifyingKey))
        while true {
            switch try await LinkFrame.next(from: &frames) {
            case .waiting(let keeper):
                conversation.output.yield(.waitingForKeeper(keeper: keeper))
            case .done(let final):
                let person = LocalPerson(person: listing.person, signer: signer, root: nil)
                guard let joined = final.verified(), joined.person == listing.person, joined.device(person.peer.device) != nil else { throw .invalid }
                return JoinedDevice(person: person, list: final, introducer: hello.peer, introducerAddress: hello.address)
            case .hello, .answer, .reveal, .join, .refused:
                throw .notAllowed
            }
        }
    }
}

package final class ExistingDeviceLink: Linking {
    private let conversation = LinkConversation()
    private let joining = Mutex<ListedDevice?>(nil)
    let people: People

    package init(
        people: People, code: LinkCode, network: any Network,
        address: @escaping @Sendable () async -> DeviceAddress? = { nil },
        introduce: @escaping @Sendable (PeerDevice, DeviceAddress) async -> Void = { _, _ in }
    ) {
        self.people = people
        conversation.run { [weak self] conversation throws(BurrowError) in
            guard let offer = LinkOffer.read(code), let list = try people.book.current(of: people.me.person) else { throw .invalid }
            guard offer.peer.person != people.me.person, (try? people.book.owner(of: offer.peer.device)) == nil else { throw .invalid }
            if let address = offer.address { await introduce(offer.peer, address) }
            await people.expectLink(from: offer.peer, key: offer.key)
            let channel: any Channel
            do { channel = try await network.link(to: offer.peer).open(LinkOffer.channel) } catch {
                await people.endLink(from: offer.peer)
                throw .unreachable
            }
            await people.endLink(from: offer.peer)
            try conversation.use(channel, reading: channel.messages.makeAsyncIterator())
            let scanning = Randomness.bytes(LinkOffer.numberBytes)
            try await conversation.send(.hello(proof: offer.proof(for: list), commitment: offer.commitment(to: scanning), list: list, address: await address()))
            guard let shown = await conversation.answer() else { throw .unreachable }
            try await conversation.send(.reveal(scanning))
            conversation.output.yield(.compare(words: offer.words(for: list, scanning: scanning, shown: shown)))
            try await conversation.decision()
            var frames = conversation.frames.makeAsyncIterator()
            guard case .join(let name, let key) = try await LinkFrame.next(from: &frames), key.digest == offer.key else { throw .notAllowed }
            let device = ListedDevice(of: people.me.person, verifyingKey: key)
            self?.joining.withLock { $0 = device }
            if let address = offer.address { await introduce(PeerDevice(person: people.me.person, device: device.id), address) }
            if await people.isKeeper {
                try await people.add(device)
            } else {
                try await people.ask(Randomness.bytes(16), for: key, named: name)
                let keeper = await people.keeperName()
                try await conversation.send(.waiting(keeper: keeper))
                conversation.output.yield(.waitingForKeeper(keeper: keeper))
            }
            guard await people.waitUntilListed(device.id), let final = try people.book.current(of: people.me.person) else { throw .notAllowed }
            try await conversation.send(.done(list: final))
            conversation.output.yield(.linked(Device(id: device.id, name: name, isThisDevice: false, isKeeper: false)))
        }
    }

    package var steps: AsyncThrowingStream<LinkingStep, any Error> { conversation.steps }

    package func confirm(wordsMatch: Bool) async { conversation.confirm(wordsMatch) }

    package func approve(with phrase: RecoveryPhrase) async throws(BurrowError) {
        guard let device = joining.withLock({ $0 }) else { throw .notAllowed }
        try await people.add(device, with: phrase)
    }

    package func cancel() async { await conversation.cancel() }
}
