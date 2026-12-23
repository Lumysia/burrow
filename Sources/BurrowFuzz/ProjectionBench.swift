import BurrowChats
import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

final class ProjectionBench {
    private enum Outcome: Error { case rolledBack }

    private static let me = person(1)
    private static let friend = person(2)
    private static let group = try! GroupID(bytes: Data(repeating: 3, count: 32))
    private static let scopes = [LogScope.own(me), .pair(me, friend), .group(group), .roster(group)]
    private static let kinds = (ChatKinds.all + MomentKinds.all + GroupBook.kinds + PeopleKinds.all).compactMap { kind -> (name: KindName, version: UInt32)? in
        if case .message(let version, _) = kind.category { (kind.name, version) } else { nil }
    }

    private let store = try! Store.inMemory(schemas: [ChatProjection.schema, ChatProjection.keptSchema, MomentProjection.schema, FileService.schema, GroupBook.schema, EndBook.schema, EndBook.headSchema])

    func run(_ data: Data) {
        for kind in Self.kinds {
            let payload = AppPayload(kind: kind.name, version: kind.version, bytes: data)
            for scope in Self.scopes { apply(payload, in: scope) }
        }
        if let end = try? Wire.decode(DeviceEnd.self, from: data, limit: PeopleKinds.deviceEnd.maximumBytes) {
            _ = try? EndBook(store: store).raiseNote(end.device, in: .own(Self.me), to: end.end)
        }
        if let key = try? Wire.decode(ReceivingKey.self, from: data, limit: PeopleKinds.receivingKey.maximumBytes) { _ = key.isSealable(at: 0) }
    }

    private func apply(_ payload: AppPayload, in scope: LogScope) {
        let device = try! DeviceID(bytes: Data(repeating: 4, count: 32))
        let message = LoggedMessage(scope: scope, dot: Dot(device: device, sequence: 1), author: Self.friend, time: HybridTime(milliseconds: 1, counter: 0, device: device), basis: nil, payload: payload, arrival: .live)
        let groups = try! GroupBook(me: Self.me, store: store)
        let files = FileScopes()
        let projections: [any LogProjection] = [groups, ChatProjection(me: Self.me, groups: groups, files: files), MomentProjection(groups: groups, files: files)]
        try? store.write { db in
            for projection in projections { try projection.apply(message, db) }
            throw Outcome.rolledBack
        }
    }

    private static func person(_ byte: UInt8) -> PersonID {
        try! PersonID(bytes: Data(repeating: byte, count: 32))
    }
}
