import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import Synchronization

package enum KeepFrame: Hashable, Sendable, Codable {
    case hold(SealedParcel)
    case held(until: UInt64)
    case refused
    case ask([SealingKey])
    case prove([Sealed])
    case proof([Data])
    case kept(id: Int64, parcel: SealedParcel)
    case end
    case took([Int64])

    package static let channel: ChannelName = "keep"
    static let maximumBytes = SealedParcel.maximumBytes + 1024
    static let askedKeys = 64
}

package enum KeyProof {
    static let nonceBytes = 32

    static func challenge(_ key: SealingKey, from keeper: PeerDevice, to asker: PeerDevice) -> (nonce: Data, sealed: Sealed)? {
        let nonce = Randomness.bytes(nonceBytes)
        return (try? key.seal(nonce, for: .keptParcels, authenticating: talk(between: keeper, asker))).map { (nonce, $0) }
    }

    static func answer(_ challenge: Sealed, with key: OpeningKey, from keeper: PeerDevice, to asker: PeerDevice) -> Data {
        (try? key.open(challenge, for: .keptParcels, authenticating: talk(between: keeper, asker))) ?? Data()
    }

    private static func talk(between keeper: PeerDevice, _ asker: PeerDevice) throws -> Data {
        try Wire.encode([keeper.device, asker.device])
    }
}

package final class Keeping: Carrier {
    package static let route = CarrierRoute("keeping")
    static let keepers = 3
    static let answerWithin: Duration = .seconds(10)
    static let handOverWithin: Duration = .seconds(120)

    private struct State {
        var links: [PeerDevice: any Link] = [:]
        var receive: (@Sendable (SealedParcel) async -> Bool)?
        var watcher: Task<Void, Never>?
    }

    package var route: CarrierRoute { Self.route }
    package let delay: Duration
    package let openings: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation
    private let me: PeerDevice
    private let network: any Network
    private let circle: CircleReader
    private let keys: OpeningKeys
    private let kept: KeptParcels
    private let state = Mutex(State())

    package init(me: PeerDevice, network: any Network, circle: CircleReader, keys: OpeningKeys, kept: KeptParcels, delay: Duration = .seconds(3)) {
        self.me = me
        self.network = network
        self.circle = circle
        self.keys = keys
        self.kept = kept
        self.delay = delay
        (openings, opened) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package func start(receiving: @escaping @Sendable (SealedParcel) async -> Bool) async {
        let links = network.links
        let watcher = Task { [weak self] in
            for await link in links { self?.adopt(link) }
        }
        state.withLock { state in
            state.receive = receiving
            state.watcher = watcher
        }
    }

    package func close() {
        state.withLock { $0.watcher?.cancel() }
        opened.finish()
    }

    package func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover {
        let keepers = Dictionary(grouping: state.withLock { Array($0.links.values) }.filter { link in
            link.peer.person != device.person && link.peer.person != me.person && isFriend(link.peer.person)
        }, by: \.peer.person).values.compactMap { $0.min { $0.peer.device < $1.peer.device } }.prefix(Self.keepers)
        let taken = await withTaskGroup(of: Bool.self) { group in
            for link in keepers { group.addTask { await Self.hold(parcel, on: link) } }
            return await group.contains(true)
        }
        return taken ? .held(.mutualFriend) : .notTaken
    }

    package func collect() async {
        let friends = state.withLock { Array($0.links.values) }.filter { isFriend($0.peer.person) }
        await withTaskGroup(of: Void.self) { group in
            for link in friends { group.addTask { await self.ask(link) } }
        }
    }

    private func adopt(_ link: any Link) {
        state.withLock { $0.links[link.peer] = link }
        let incoming = link.incoming
        Task { [weak self] in
            for await channel in incoming where channel.name == KeepFrame.channel {
                Task { await self?.serve(channel) }
            }
            self?.drop(link)
        }
        guard isFriend(link.peer.person) else { return }
        Task { [weak self] in
            await self?.ask(link)
            self?.opened.yield()
        }
    }

    private func drop(_ link: any Link) {
        state.withLock { state in
            if let current = state.links[link.peer], current as AnyObject === link as AnyObject { state.links[link.peer] = nil }
        }
    }

    private func isFriend(_ person: PersonID) -> Bool {
        person != me.person && circle.friends.contains(person) && !circle.refuses(person)
    }

    private static func hold(_ parcel: SealedParcel, on link: any Link) async -> Bool {
        guard let channel = try? await link.open(KeepFrame.channel) else { return false }
        var talk = FrameTalk(channel, within: answerWithin)
        defer { talk.end() }
        await talk.send(.hold(parcel))
        guard case .held = await talk.next() else { return false }
        return true
    }

    private func ask(_ link: any Link) async {
        guard let receive = state.withLock({ $0.receive }),
              let keys = try? keys.held().prefix(KeepFrame.askedKeys), !keys.isEmpty,
              let channel = try? await link.open(KeepFrame.channel)
        else { return }
        var talk = FrameTalk(channel, within: Self.handOverWithin)
        defer { talk.end() }
        await talk.send(.ask(keys.map(\.sealingKey)))
        guard case .prove(let challenges) = await talk.next(), challenges.count == keys.count else { return }
        await talk.send(.proof(zip(challenges, keys).map { KeyProof.answer($0, with: $1, from: link.peer, to: me) }))
        var took: [Int64] = []
        while case .kept(let id, let parcel) = await talk.next() {
            _ = await receive(parcel)
            took.append(id)
        }
        await talk.send(.took(took))
        _ = await talk.next()
    }

    private func serve(_ channel: any Channel) async {
        var talk = FrameTalk(channel, within: Self.handOverWithin)
        defer { talk.end() }
        guard isFriend(channel.peer.person) else { return }
        switch await talk.next() {
        case .hold(let parcel):
            await talk.send(kept.keep(parcel, from: channel.peer.person).map { .held(until: $0) } ?? .refused)
        case .ask(let keys):
            guard let proven = await provenKeys(among: keys, by: channel.peer, &talk) else { return }
            let waiting = kept.waiting(for: proven)
            for parcel in waiting { await talk.send(.kept(id: parcel.id, parcel: parcel.parcel)) }
            await talk.send(.end)
            guard case .took(let ids) = await talk.next() else { return }
            kept.taken(Set(ids).intersection(waiting.map(\.id)))
            await talk.send(.end)
        default:
            return
        }
        _ = await talk.next()
    }

    private func provenKeys(among keys: [SealingKey], by asker: PeerDevice, _ talk: inout FrameTalk) async -> [Digest]? {
        let challenges = keys.prefix(KeepFrame.askedKeys).compactMap { KeyProof.challenge($0, from: me, to: asker) }
        guard challenges.count == keys.count else { return nil }
        await talk.send(.prove(challenges.map(\.sealed)))
        guard case .proof(let answers) = await talk.next(), answers.count == keys.count else { return nil }
        return zip(keys, zip(challenges, answers)).filter { $1.0.nonce == $1.1 }.map(\.0.digest)
    }
}

struct FrameTalk {
    private let channel: any Channel
    private var frames: AsyncThrowingStream<Data, any Error>.Iterator
    private let deadline: Task<Void, Never>

    init(_ channel: any Channel, within limit: Duration) {
        self.channel = channel
        frames = channel.messages.makeAsyncIterator()
        deadline = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await channel.close()
        }
    }

    func send(_ frame: KeepFrame) async {
        guard let bytes = try? Wire.encode(frame) else { return }
        try? await channel.send(bytes)
    }

    mutating func next() async -> KeepFrame? {
        guard let bytes = try? await frames.next() else { return nil }
        return try? Wire.decode(KeepFrame.self, from: bytes, limit: KeepFrame.maximumBytes)
    }

    func end() {
        deadline.cancel()
        let channel = channel
        Task { await channel.close() }
    }
}
