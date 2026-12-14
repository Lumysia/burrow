import BurrowCore
import BurrowFriends
import Foundation

package final class LiveChannel: Channel {
    package let name: ChannelName
    let session: LiveSession

    init(name: ChannelName, session: LiveSession) {
        self.name = name
        self.session = session
    }

    package var peer: PeerDevice { session.peer }
    package var messages: AsyncThrowingStream<Data, any Error> { session.messages }
    package var datagrams: AsyncStream<Data> { session.datagrams }
    package var paths: AsyncStream<[NetworkPath]> { session.paths }

    package func send(_ message: Data) async throws(ChannelError) {
        try await session.send(message)
    }

    package func sendDatagram(_ datagram: Data) throws(ChannelError) {
        try session.sendDatagram(datagram)
    }

    package func close() async {
        await session.close()
    }
}

package actor LiveChannels {
    let me: PeerDevice
    nonisolated let incoming: AsyncStream<any Channel>
    private let announce: AsyncStream<any Channel>.Continuation
    private let network: any Network
    private let circle: Circle?
    private let timing: LiveTiming
    private var sessions: [Data: LiveSession] = [:]
    private var rooms: [RoomID: RoomHost] = [:]
    private var tasks: [Task<Void, Never>] = []

    package init(me: PeerDevice, network: any Network, circle: Circle?, timing: LiveTiming = LiveTiming()) {
        self.me = me
        self.network = network
        self.circle = circle
        self.timing = timing
        (incoming, announce) = AsyncStream.makeStream()
    }

    package func start() async {
        let links = network.links
        tasks = [
            Task { [weak self] in
                for await link in links {
                    let channels = link.incoming
                    Task { [weak self] in
                        for await channel in channels { await self?.serve(channel) }
                    }
                }
            },
        ]
        if let changes = await circle?.watch() {
            tasks.append(Task { [weak self] in
                for await _ in changes { await self?.closeUnfriended() }
            })
        }
    }

    package func close() async {
        for task in tasks { task.cancel() }
        tasks = []
        for session in sessions.values { await session.close() }
        sessions = [:]
        announce.finish()
    }

    package func open(_ name: ChannelName, to peer: PeerDevice) async throws(BurrowError) -> any Channel {
        guard allows(peer.person) else { throw .notAllowed }
        return LiveChannel(name: name, session: try await session(to: peer, for: .app(name.rawValue)))
    }

    func session(to peer: PeerDevice, for purpose: LivePurpose) async throws(BurrowError) -> LiveSession {
        let network = network
        let dial: @Sendable () async -> (any Channel)? = {
            guard let link = try? await network.link(to: peer) else { return nil }
            return try? await link.open(LiveFrame.channel)
        }
        guard let channel = await dial() else { throw .unreachable }
        let session = LiveSession(id: Randomness.bytes(LiveFrame.idBytes), peer: peer, purpose: purpose, timing: timing, dial: dial) { [weak self] ended in
            await self?.forget(ended)
        }
        sessions[session.id] = session
        switch await session.open(on: channel) {
        case .accepted: return session
        case .refused: throw .notAllowed
        case .full: throw .full
        case .lost: throw .unreachable
        }
    }

    func host(_ room: RoomHost) {
        rooms[room.id] = room
    }

    func unhost(_ room: RoomID) {
        rooms[room] = nil
    }

    private func allows(_ person: PersonID) -> Bool {
        person == me.person || circle?.state.friends.contains(person) == true
    }

    private func serve(_ channel: any Channel) async {
        guard channel.name == LiveFrame.channel else { return await channel.close() }
        await LiveSession.read(channel, bound: nil) { [weak self] frame in
            await self?.bind(frame, on: channel)
        }
    }

    private func bind(_ frame: LiveFrame, on channel: any Channel) async -> (LiveSession, Int)? {
        switch frame {
        case .open(let id, .app(let name)) where allows(channel.peer.person) && sessions[id] == nil:
            let session = LiveSession(id: id, peer: channel.peer, purpose: .app(name), timing: timing, dial: nil) { [weak self] ended in
                await self?.forget(ended)
            }
            sessions[id] = session
            let generation = await session.accept(on: channel)
            announce.yield(LiveChannel(name: ChannelName(name), session: session))
            return (session, generation)
        case .open(let id, .room(let bytes)) where sessions[id] == nil:
            let ticket = RoomTicket(bytes: bytes)
            guard let room = RoomTicketContent(ticket).flatMap({ rooms[$0.room] }) else { break }
            let session = LiveSession(id: id, peer: channel.peer, purpose: .room(ticket: bytes), timing: timing, dial: nil) { [weak self] ended in
                await self?.forget(ended)
            }
            switch await room.admit(ticket, session: session) {
            case .accepted:
                sessions[id] = session
                return (session, await session.accept(on: channel))
            case .full:
                return await refuse(channel, with: .full)
            case .refused, .lost:
                break
            }
        case .resume(let id, let received):
            guard let session = sessions[id], session.peer == channel.peer,
                  let generation = await session.resume(on: channel, peerReceived: received)
            else { break }
            return (session, generation)
        default:
            break
        }
        return await refuse(channel, with: .refused)
    }

    private func refuse(_ channel: any Channel, with frame: LiveFrame) async -> (LiveSession, Int)? {
        if let bytes = try? Wire.encode(frame) { try? await channel.send(bytes) }
        await channel.close()
        return nil
    }

    private func forget(_ session: LiveSession) {
        if sessions[session.id] === session { sessions[session.id] = nil }
    }

    private func closeUnfriended() async {
        for session in sessions.values where session.purpose.isApp && !allows(session.peer.person) {
            await session.close()
        }
    }
}
