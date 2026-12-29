import Foundation

public struct RingingCall: Hashable, Sendable {
    public let scope: Scope
    public let from: PersonID
    public let until: Date

    public init(scope: Scope, from: PersonID, until: Date) {
        self.scope = scope
        self.from = from
        self.until = until
    }
}

public struct CallStart: Hashable, Sendable {
    public static let kind: KindName = "burrow.call"
    public static let version: UInt32 = 1
    public static let ringing: Duration = .seconds(60)

    public let ringsUntil: Date

    public init?(_ content: MessageContent) {
        guard case .app(let payload) = content, payload.kind == Self.kind, payload.version == Self.version,
              let until = try? Wire.decode(UInt64.self, from: payload.bytes, limit: 16)
        else { return nil }
        ringsUntil = Date(milliseconds: until)
    }

    package static func content(at now: UInt64) throws(BurrowError) -> MessageContent {
        .app(AppPayload(kind: kind, version: version, bytes: try Wire.encode(now + UInt64(ringing / .milliseconds(1)))))
    }
}

public enum CallStanding: Hashable, Sendable {
    case unknown, ringing, handled, missed, muted
}

public protocol Calls: Sendable {
    var ringing: AsyncStream<[RingingCall]> { get }
    func people(in scope: Scope) -> AsyncStream<[VoicePerson]>
    func join(_ scope: Scope) async throws(BurrowError) -> any VoiceLine
    func standing(of scope: Scope) async -> CallStanding
    func decline(_ scope: Scope, until: Date?) async throws(BurrowError)
}

extension Calls {
    public func decline(_ scope: Scope) async throws(BurrowError) { try await decline(scope, until: nil) }
}
