import BurrowCore
import BurrowShim
import Foundation

struct PeerDial {
    let peer: PeerDevice
    let attempt: UUID
    let again: AsyncStream<Void>
    let device: LocalDevice
    let endpoint: Endpoint
    let directory: any DeviceDirectory
    let addresses: any AddressBook
    let table: LinkTable
    let settings: EndpointSettings

    private enum Step: Sendable {
        case lookUp
        case address(DeviceAddress)
        case lookedUp
        case connected(Connection)
        case unreachable(any Error)
        case shook(Handshake.Outcome, Connection)
        case refused(any Error, at: Data)
    }

    func link() async throws -> IrohLink {
        let (steps, deliver) = AsyncStream<Step>.makeStream()
        var tasks = [Task {
            for await _ in again {
                Trace(.link).note("dial \(peer.logCode): trying again beside the first try")
                deliver.yield(.lookUp)
            }
        }]
        var handshakes: Set<Data> = []
        var spare: [Data: [Connection]] = [:]
        defer {
            deliver.finish()
            for task in tasks { task.cancel() }
            for connection in spare.values.joined() { connection.close(.superseded) }
        }
        deliver.yield(.lookUp)
        var running = 0
        var failure: any Error = HandshakeError.refused
        for await step in steps {
            switch step {
            case .lookUp:
                running += 1
                let found = addresses.addresses(of: peer)
                tasks.append(Task {
                    for await address in found { deliver.yield(.address(address)) }
                    deliver.yield(.lookedUp)
                })
            case .address(let address):
                running += 1
                connect(to: address, deliver)
            case .connected(let connection):
                let place = connection.remoteId()
                if handshakes.insert(place).inserted {
                    tasks.append(try await shakeHands(on: connection, deliver))
                } else {
                    spare[place, default: []].append(connection)
                }
            case .shook(let outcome, let connection):
                return try await linked(outcome, connection)
            case .refused(let error, let place):
                if case HandshakeError.superseded(proven: true) = error { throw error }
                if case HandshakeError.superseded = failure {} else { failure = error }
                running -= 1
                if let next = spare[place]?.popLast() {
                    tasks.append(try await shakeHands(on: next, deliver))
                } else {
                    handshakes.remove(place)
                    await table.left(peer, attempt, at: place)
                }
            case .lookedUp:
                running -= 1
            case .unreachable(let error):
                running -= 1
                if case HandshakeError.superseded = failure {} else { failure = error }
            }
            if running == 0 { throw failure }
        }
        throw CancellationError()
    }

    private func connect(to address: DeviceAddress, _ deliver: AsyncStream<Step>.Continuation) {
        guard let address = settings.dialable(address) else {
            deliver.yield(.unreachable(ChannelError.unreachable))
            return
        }
        Task { [endpoint] in
            do {
                let connection = try await endpoint.connect(to: address.shim)
                if case .terminated = deliver.yield(.connected(connection)) { connection.close(.superseded) }
            } catch {
                deliver.yield(.unreachable(error))
            }
        }
    }

    private func shakeHands(on connection: Connection, _ deliver: AsyncStream<Step>.Continuation) async throws -> Task<Void, Never> {
        let place = connection.remoteId()
        guard await table.reached(peer, attempt, at: place) else {
            connection.close(.superseded)
            throw CancellationError()
        }
        return Task { [device, directory, peer] in
            do {
                deliver.yield(.shook(try await Handshake(device: device, directory: directory, connection: connection).dial(expecting: peer), connection))
            } catch {
                deliver.yield(.refused(error, at: place))
            }
        }
    }

    private func linked(_ outcome: Handshake.Outcome, _ connection: Connection) async throws -> IrohLink {
        let link = IrohLink(peer: outcome.peer, role: .dialer, version: outcome.version, connection: connection)
        await outcome.stream.finish()
        guard await table.registerDialed(link, attempt) else { throw CancellationError() }
        return link
    }
}
