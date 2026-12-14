import BurrowCore
@testable import BurrowFriends
import Foundation
import Testing

struct LifecycleTableTests {
    enum State: String, CaseIterable, Sendable {
        case none, received, sent, sentHeard, sentRenewed, friendOwed, friend, endedOwed, endedFromFriend, ended

        var bond: Bond {
            let me = Bond()
            switch self {
            case .none: return me
            case .received: return me.hearing(.asked, Self.request(Self.theirReply), about: nil).bond
            case .sent: return me.sending(Self.introduced(Self.firstWay), reply: Self.myReply)
            case .sentHeard: return State.sent.bond.hearing(.heard, nil, about: State.sent.bond.number).bond
            case .sentRenewed: return State.sentHeard.bond.sending(Self.introduced(Self.secondWay), reply: Self.myOtherReply)
            case .friendOwed: return try! State.received.bond.choosing(.accept)
            case .friend: return State.friendOwed.bond.hearing(.friends, nil, about: State.friendOwed.bond.number).bond.settled(paired: true)
            case .endedOwed: return try! State.received.bond.choosing(.decline)
            case .endedFromFriend: return try! State.friend.bond.choosing(.remove)
            case .ended: return State.endedOwed.bond.hearing(.ended, nil, about: nil).bond.settled(paired: false)
            }
        }

        var paired: Bool { [.friend, .endedFromFriend].contains(self) }

        static let myReply = Data(repeating: 1, count: 32)
        static let myOtherReply = Data(repeating: 2, count: 32)
        static let theirReply = Data(repeating: 3, count: 32)
        static let theirNewReply = Data(repeating: 4, count: 32)
        static let device = try! DeviceID(bytes: Data(repeating: 5, count: 32))
        static let firstWay = Way.code(salt: Data(repeating: 6, count: 16))
        static let secondWay = Way.invite(Ticket(id: Data(repeating: 7, count: 16), secret: Data(repeating: 8, count: 16)))

        static func introduced(_ way: Way) -> Introduced {
            Introduced(device: device, address: nil, way: way, profile: Profile(name: "Ben"))
        }

        static func request(_ reply: Data, admitted: Bool = true) -> Incoming {
            Incoming(reply: reply, profile: Profile(name: "Ben"), device: device, admitted: admitted)
        }
    }

    enum Event: String, CaseIterable, Sendable {
        case sendByNewWay, sendBySameWay, accept, decline, remove, block
        case askedAnew, askedAnewUnadmitted, askedAgain, heard, friends, ended
        case answeredHeard, answeredFriends, answeredEnded, lateHeardForFirstRequest
        case myRootReplaced, theirRootConfirmed

        func apply(to bond: Bond) -> (bond: Bond, reply: TalkStage?)? {
            switch self {
            case .sendByNewWay: return (bond.sending(State.introduced(State.secondWay), reply: State.myOtherReply), nil)
            case .sendBySameWay: return (bond.sending(State.introduced(State.firstWay), reply: State.myOtherReply), nil)
            case .accept, .decline, .remove, .block:
                let choice: Choice = [.accept: .accept, .decline: .decline, .remove: .remove, .block: .block][self]!
                return (try? bond.choosing(choice)).map { ($0, nil) }
            case .askedAnew: return heard(bond.hearing(.asked, State.request(State.theirNewReply), about: nil))
            case .askedAnewUnadmitted: return heard(bond.hearing(.asked, State.request(State.theirNewReply, admitted: false), about: nil))
            case .askedAgain: return heard(bond.hearing(.asked, State.request(State.theirReply), about: nil))
            case .heard: return heard(bond.hearing(.heard, nil, about: nil))
            case .friends: return heard(bond.hearing(.friends, nil, about: nil))
            case .ended: return heard(bond.hearing(.ended, nil, about: nil))
            case .answeredHeard: return (bond.hearing(.heard, nil, about: bond.number).bond, nil)
            case .answeredFriends: return (bond.hearing(.friends, nil, about: bond.number).bond, nil)
            case .answeredEnded: return (bond.hearing(.ended, nil, about: bond.number).bond, nil)
            case .lateHeardForFirstRequest: return (bond.hearing(.heard, nil, about: Friendship(epoch: 1, stage: .sent).number).bond, nil)
            case .myRootReplaced: return (bond.carried() ?? Bond(), nil)
            case .theirRootConfirmed: return (bond.followed(), nil)
            }
        }

        private func heard(_ heard: Bond.Heard) -> (bond: Bond, reply: TalkStage?) { (heard.bond, heard.reply) }

        var isLocal: Bool { [.sendByNewWay, .sendBySameWay, .accept, .decline, .remove, .block].contains(self) }
    }

    struct Expect: Hashable, Sendable {
        let stage: FriendStage?
        let owes: Bool
        let says: TalkStage?
    }

    static let refused: Expect? = nil

    static func to(_ stage: FriendStage?, owes: Bool = false, says: TalkStage? = nil) -> Expect? { Expect(stage: stage, owes: owes, says: says) }

    static let table: [State: [Event: Expect?]] = [
        .none: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: refused, .block: to(nil),
            .askedAnew: to(.received, says: .heard), .askedAnewUnadmitted: to(nil, says: .ended), .askedAgain: to(.received, says: .heard),
            .heard: to(nil, says: .ended), .friends: to(nil, says: .ended), .ended: to(nil, says: .ended),
            .answeredHeard: to(nil), .answeredFriends: to(nil), .answeredEnded: to(nil), .lateHeardForFirstRequest: to(nil),
            .myRootReplaced: to(nil), .theirRootConfirmed: to(nil),
        ],
        .received: [
            .sendByNewWay: to(.friend, owes: true), .sendBySameWay: to(.friend, owes: true), .accept: to(.friend, owes: true), .decline: to(.ended, owes: true), .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.received, says: .heard), .askedAnewUnadmitted: to(.received, says: .heard), .askedAgain: to(.received, says: .heard),
            .heard: to(.received, says: .heard), .friends: to(.received, says: .heard), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.received), .answeredFriends: to(.received), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.received),
            .myRootReplaced: to(nil), .theirRootConfirmed: to(.received),
        ],
        .sent: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.friend, owes: true, says: .friends), .askedAnewUnadmitted: to(.friend, owes: true, says: .friends), .askedAgain: to(.friend, owes: true, says: .friends),
            .heard: to(.sent, owes: true, says: .asked), .friends: to(.friend, says: .friends), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.sent), .answeredFriends: to(.friend), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.sent),
            .myRootReplaced: to(.sent, owes: true), .theirRootConfirmed: to(.sent, owes: true),
        ],
        .sentHeard: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent), .accept: refused, .decline: refused, .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.friend, owes: true, says: .friends), .askedAnewUnadmitted: to(.friend, owes: true, says: .friends), .askedAgain: to(.friend, owes: true, says: .friends),
            .heard: to(.sent, says: .asked), .friends: to(.friend, says: .friends), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.sent), .answeredFriends: to(.friend), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.sent),
            .myRootReplaced: to(.sent, owes: true), .theirRootConfirmed: to(.sent, owes: true),
        ],
        .sentRenewed: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.friend, owes: true, says: .friends), .askedAnewUnadmitted: to(.friend, owes: true, says: .friends), .askedAgain: to(.friend, owes: true, says: .friends),
            .heard: to(.sent, owes: true, says: .asked), .friends: to(.friend, says: .friends), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.sent), .answeredFriends: to(.friend), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.sent, owes: true),
            .myRootReplaced: to(.sent, owes: true), .theirRootConfirmed: to(.sent, owes: true),
        ],
        .friendOwed: [
            .sendByNewWay: to(.friend, owes: true), .sendBySameWay: to(.friend, owes: true), .accept: refused, .decline: refused, .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.friend, owes: true, says: .friends), .askedAnewUnadmitted: to(.friend, owes: true, says: .friends), .askedAgain: to(.friend, owes: true, says: .friends),
            .heard: to(.friend, owes: true, says: .friends), .friends: to(.friend, says: .friends), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.friend, owes: true), .answeredFriends: to(.friend), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.friend, owes: true),
            .myRootReplaced: to(.friend), .theirRootConfirmed: to(.friend),
        ],
        .friend: [
            .sendByNewWay: to(.friend), .sendBySameWay: to(.friend), .accept: refused, .decline: refused, .remove: to(.ended, owes: true), .block: to(.ended),
            .askedAnew: to(.friend, says: .friends), .askedAnewUnadmitted: to(.friend, says: .friends), .askedAgain: to(.friend, says: .friends),
            .heard: to(.friend, says: .friends), .friends: to(.friend, says: .friends), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.friend), .answeredFriends: to(.friend), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.friend),
            .myRootReplaced: to(.friend), .theirRootConfirmed: to(.friend),
        ],
        .endedOwed: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: refused, .block: to(.ended),
            .askedAnew: to(.ended, owes: true, says: .ended), .askedAnewUnadmitted: to(.ended, owes: true, says: .ended), .askedAgain: to(.ended, owes: true, says: .ended),
            .heard: to(.ended, owes: true, says: .ended), .friends: to(.ended, owes: true, says: .ended), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.ended, owes: true), .answeredFriends: to(.ended, owes: true), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.ended, owes: true),
            .myRootReplaced: to(.ended), .theirRootConfirmed: to(.ended, owes: true),
        ],
        .endedFromFriend: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: refused, .block: to(.ended),
            .askedAnew: to(.ended, owes: true, says: .ended), .askedAnewUnadmitted: to(.ended, owes: true, says: .ended), .askedAgain: to(.ended, owes: true, says: .ended),
            .heard: to(.ended, owes: true, says: .ended), .friends: to(.ended, owes: true, says: .ended), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.ended, owes: true), .answeredFriends: to(.ended, owes: true), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.ended, owes: true),
            .myRootReplaced: to(.ended), .theirRootConfirmed: to(.ended, owes: true),
        ],
        .ended: [
            .sendByNewWay: to(.sent, owes: true), .sendBySameWay: to(.sent, owes: true), .accept: refused, .decline: refused, .remove: refused, .block: to(.ended),
            .askedAnew: to(.received, says: .heard), .askedAnewUnadmitted: to(.ended, says: .ended), .askedAgain: to(.received, says: .heard),
            .heard: to(.ended, says: .ended), .friends: to(.ended, says: .ended), .ended: to(.ended, says: .ended),
            .answeredHeard: to(.ended), .answeredFriends: to(.ended), .answeredEnded: to(.ended), .lateHeardForFirstRequest: to(.ended),
            .myRootReplaced: to(.ended), .theirRootConfirmed: to(.ended),
        ],
    ]

    static func reachable(_ bond: Bond, paired: Bool) -> Bool {
        !bond.replies.isEmpty || bond.asks.values.contains { $0.way != nil } || paired && (bond.stage == .friend || bond.owes)
    }

    static func checkInvariants(_ before: Bond, _ after: Bond, paired: Bool, _ row: String) {
        #expect(after.number >= before.number, "friendship went back: \(row)")
        #expect(after.told <= after.number, "told beyond the friendship: \(row)")
        #expect(!after.owes || reachable(after, paired: paired), "owes with no route: \(row)")
        if after.stage == .sent { #expect(after.ask != nil, "sent without a request: \(row)") }
        if after.stage == .received { #expect(!after.replies.isEmpty, "received without a reply route: \(row)") }
    }

    @Test(arguments: State.allCases)
    func everyEventFromEveryState(_ state: State) throws {
        let rows = try #require(Self.table[state])
        #expect(Set(rows.keys) == Set(Event.allCases), "missing rows for \(state)")
        let before = state.bond
        for event in Event.allCases {
            let row = "\(state.rawValue) + \(event.rawValue)"
            let outcome = event.apply(to: before)
            guard let expected = rows[event] ?? nil else {
                #expect(outcome == nil, "should be refused: \(row)")
                continue
            }
            let (after, reply) = try #require(outcome, "refused: \(row)")
            #expect(after.stage == expected.stage, "stage: \(row)")
            #expect(after.owes == expected.owes, "owes: \(row)")
            if !event.isLocal, event.rawValue.hasPrefix("answered") == false, event != .lateHeardForFirstRequest, ![.myRootReplaced, .theirRootConfirmed].contains(event) {
                #expect(reply == expected.says, "says: \(row)")
            }
            if event != .myRootReplaced { Self.checkInvariants(before, after, paired: state.paired, row) }
        }
    }

    @Test func aRenewedRequestReplacesTheOldReplyRouteAndAnIdenticalOneChangesNothing() {
        let received = State.received.bond
        let renewed = received.hearing(.asked, State.request(State.theirNewReply), about: nil)
        #expect(renewed.took)
        #expect(renewed.bond.replies == [State.theirNewReply])
        let again = received.hearing(.asked, State.request(State.theirReply), about: nil)
        #expect(!again.took)
        #expect(again.bond == received)
    }

    @Test func settlingDropsRoutesOnlyOnceNothingIsOwedAndAFriendCanBeFoundWithoutThem() {
        let owed = State.friendOwed.bond
        #expect(owed.settled(paired: true) == owed)
        let confirmed = owed.hearing(.friends, nil, about: owed.number).bond
        #expect(confirmed.settled(paired: false) == confirmed)
        #expect(confirmed.settled(paired: true).routes.isEmpty)
        let declined = State.endedOwed.bond
        #expect(declined.settled(paired: false) == declined)
    }

    static func merged(_ base: Bond, _ one: Bond, _ other: Bond) -> Bond {
        var asks = base.asks
        for key in Set(one.asks.keys).union(other.asks.keys).union(base.asks.keys) {
            asks[key] = other.asks[key] != base.asks[key] ? other.asks[key] : one.asks[key]
        }
        return Bond(
            friendship: [one.friendship, other.friendship].compactMap { $0 }.max(),
            told: max(one.told, other.told),
            asks: asks,
            routes: one.routes.intersection(other.routes).union(one.routes.subtracting(base.routes)).union(other.routes.subtracting(base.routes)),
            profile: other.profile != base.profile ? other.profile : one.profile
        )
    }

    @Test(arguments: State.allCases)
    func twoOfMyDevicesActingApartMergeIntoAStateThatStillKeepsItsPromises(_ state: State) {
        let base = state.bond
        let events = Event.allCases.filter { $0 != .myRootReplaced && $0 != .theirRootConfirmed }
        for first in events {
            for second in events {
                guard let one = first.apply(to: base)?.bond, let other = second.apply(to: base)?.bond else { continue }
                let row = "\(state.rawValue): \(first.rawValue) here, \(second.rawValue) on another device"
                let merged = Self.merged(base, one.settled(paired: state.paired), other.settled(paired: state.paired))
                #expect(merged.number == max(one.number, other.number), "stage: \(row)")
                Self.checkInvariants(base, merged, paired: state.paired || one.stage == .friend || other.stage == .friend, row)
            }
        }
    }

    @Test func anEndBeatsAnAcceptMadeApartAndIsStillTold() {
        let base = State.received.bond
        let declined = try! base.choosing(.decline)
        let accepted = try! base.choosing(.accept)
        for merged in [Self.merged(base, declined, accepted), Self.merged(base, accepted, declined)] {
            #expect(merged.stage == .ended)
            #expect(merged.owes)
            #expect(merged.replies == [State.theirReply])
        }
    }

    @Test func aNewStartAfterAnEndBeatsTheEnd() {
        let base = State.friend.bond
        let removed = try! base.choosing(.remove)
        let merged = Self.merged(base, removed, removed.sending(State.introduced(State.firstWay), reply: State.myReply))
        #expect(merged.friendship == Friendship(epoch: 2, stage: .sent))
        #expect(merged.owes)
        #expect(merged.ask?.reply == State.myReply)
    }
}
