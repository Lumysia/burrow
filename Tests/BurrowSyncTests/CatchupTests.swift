import BurrowCore
import Foundation
import Synchronization
import Testing
@testable import BurrowSync

@Suite struct CatchupTests {
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024, retention: .days(7))

    func person(devices count: Int) async throws -> (World, [Device]) {
        let world = World()
        let person = world.person()
        var devices: [Device] = []
        for _ in 0..<count {
            let device = try await world.device(of: person)
            try await device.data.register([note])
            devices.append(device)
        }
        return (world, devices)
    }

    func write(_ text: String, on device: Device, to scope: LogScope? = nil) async throws {
        _ = try await device.engine.append(note.payload(text), to: scope ?? .own(device.peer.person))
    }

    func entries(of author: Device, in scope: LogScope) async throws -> [SignedEntry] {
        try await author.engine.database { db in try db.entries(scope, author.peer.device, after: 0, through: .max) }
    }

    func states(_ device: Device) async -> [BackfillState] {
        await MainActor.run { device.history.gaps.map(\.state) }
    }

    @Test func aNewDeviceGetsHistoryAsBackfillAndLaterMessagesAsLive() async throws {
        let (world, devices) = try await person(devices: 1)
        let phone = devices[0]
        for text in ["one", "two", "three"] { try await write(text, on: phone) }
        world.advance(days: 1)
        let tablet = try await world.device(of: phone.peer.person)
        try await tablet.data.register([note])
        let arrived = Mutex<[(String, Arrival)]>([])
        let stream = await tablet.engine.messages()
        let watcher = Task {
            for await message in stream {
                if case .value(let text) = note.decode(message.payload) { arrived.withLock { $0.append((text, message.arrival)) } }
            }
        }
        await tablet.engine.catchUp()
        #expect(try await eventually { arrived.withLock { $0.count } == 3 })
        try await write("four", on: phone)
        #expect(try await eventually { arrived.withLock { $0.count } == 4 })
        #expect(arrived.withLock { $0.map(\.0) } == ["one", "two", "three", "four"])
        #expect(arrived.withLock { $0.map(\.1) } == [.backfill, .backfill, .backfill, .live])
        #expect(await states(tablet).isEmpty)
        watcher.cancel()
    }

    @Test func aLaterEntryWaitsForTheEarlierOnesAndTheGapIsWaitingThenFetchedThenGone() async throws {
        let (_, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        for text in ["39", "40", "41"] { try await write(text, on: phone) }
        let all = try await entries(of: phone, in: scope)
        let members = await laptop.engine.membership.devices(in: scope)
        #expect(try await laptop.engine.receive(all[2], devices: members) == scope)
        await laptop.engine.refreshHistory()
        #expect(await states(laptop) == [.waitingForSource])
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 0)
        await laptop.engine.catchUp()
        #expect(try await eventually { await states(laptop).isEmpty })
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 3)
    }

    @Test func aGapIsMissingOnlyWhenEveryDeviceThatCouldHaveItSaysItDoesNot() async throws {
        let (world, devices) = try await person(devices: 3)
        let (phone, laptop, tablet) = (devices[0], devices[1], devices[2])
        let scope = LogScope.own(phone.peer.person)
        await tablet.setOnline(false)
        for text in ["a", "b", "c"] { try await write(text, on: phone) }
        let last = try await entries(of: phone, in: scope)[2]
        await phone.setOnline(false)
        _ = try await laptop.engine.receive(last, devices: laptop.engine.membership.devices(in: scope))
        world.remove(phone, pinned: [scope: 3])
        await laptop.engine.refreshHistory()
        #expect(await states(laptop) == [.waitingForSource])
        await tablet.setOnline(true)
        await laptop.engine.catchUp()
        #expect(try await eventually { await states(laptop) == [.missing(.noDeviceKeptIt)] })
    }

    @Test func prunedHistoryIsMissingPastRetentionAndHolderCopiesGo() async throws {
        let (world, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        try await write("old one", on: phone)
        try await write("old two", on: phone)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 2 })
        world.advance(days: 8)
        try await write("recent", on: phone)
        try await phone.engine.applyRetention(now: Date(timeIntervalSince1970: Double(world.state.withLock { $0.now }) / 1000))
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 4 })
        #expect(try await laptop.engine.database { db in try db.storedEntry(scope, phone.peer.device, 1) } == nil)
        #expect(await states(laptop).isEmpty)
        let tablet = try await world.device(of: phone.peer.person)
        try await tablet.data.register([note])
        await tablet.engine.catchUp()
        #expect(try await eventually { await states(tablet) == [.missing(.pastRetention)] })
        #expect(await MainActor.run { tablet.history.gaps.first?.sequences } == 1...2)
    }

    @Test func twoEntriesWithOneNumberStopTheLogAsAFork() async throws {
        let (world, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        try await write("real", on: phone)
        try await write("after", on: phone)
        let real = try await entries(of: phone, in: scope)
        let key = world.state.withLock { $0.members[phone.peer.device]!.key }
        let forged = try SignedEntry(EntryBody(scope: scope, author: phone.peer.device, sequence: 1, previous: nil, basis: nil, time: real[0].decoded()!.time, content: .message(note.payload("other"))), signedBy: key)
        let members = await laptop.engine.membership.devices(in: scope)
        _ = try await laptop.engine.receive(real[0], devices: members)
        _ = try await laptop.engine.receive(forged, devices: members)
        _ = try await laptop.engine.receive(real[1], devices: members)
        let position = try await laptop.engine.database { db in try db.log(scope, phone.peer.device) }
        #expect(position.forked)
        #expect(position.contiguous == 1)
        #expect(try await laptop.engine.forkedLogs().map { "\($0.scope.key)\($0.author)" } == ["\(scope.key)\(phone.peer.device)"])
    }

    @Test func aRemovedDeviceIsNeitherServedNorBelievedPastItsLastEntry() async throws {
        let (world, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        try await write("before", on: phone)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 1 })
        world.remove(phone, pinned: try await laptop.engine.positions(of: phone.peer.device))
        await laptop.engine.membershipChanged()
        try await write("after removal", on: phone)
        try await write("from laptop", on: laptop)
        await phone.engine.catchUp()
        let late = try await entries(of: phone, in: scope)[1]
        #expect(try await laptop.engine.receive(late, devices: laptop.engine.membership.devices(in: scope)) == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 1)
        #expect(try await phone.engine.database { db in try db.log(scope, laptop.peer.device).contiguous } == 0)
    }

    @Test func recordsForFriendsReachANewFriendThroughThePairScope() async throws {
        let world = World()
        let shown = GrowingSet<String>("shown", readers: .ownAndFriends, maximumBytes: 64)
        let me = try await world.device(of: world.person())
        let friend = try await world.device(of: world.person())
        try await me.data.register([shown])
        try await friend.data.register([shown])
        try await me.data.insert("trophy", into: shown)
        world.befriend(me.peer.person, friend.peer.person)
        await me.engine.membershipChanged()
        await friend.engine.catchUp()
        let slot = RecordSlot(kind: "shown", rule: .growOnlySet, scope: LogScope(.pair(friend.peer.person), me: me.peer.person), person: me.peer.person)
        #expect(try await eventually { try await friend.engine.database { db in try Records.state(of: slot, db) } == .set([try Wire.encode("trophy")]) })
    }

    @Test func aParcelCarriesEntriesToTheOneDeviceItIsSealedFor() async throws {
        let (world, devices) = try await person(devices: 3)
        let (phone, laptop, tablet) = (devices[0], devices[1], devices[2])
        let scope = LogScope.own(phone.peer.person)
        try await write("by mail", on: phone)
        try await write("also by mail", on: phone)
        let parcel = try #require(try await phone.engine.parcel(for: laptop.peer))
        await tablet.engine.receive(parcel)
        #expect(try await tablet.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 0)
        await laptop.engine.receive(parcel)
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 3)
        world.state.withLock { $0.members[tablet.peer.device]?.receivingKeyIsStale = true }
        #expect(try await phone.engine.parcel(for: tablet.peer) == nil)
    }

    @Test func onlyThePartOfAPrunedRangeThisDeviceNeverHadIsMissing() async throws {
        let (world, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        try await write("seen", on: phone)
        try await write("never seen", on: phone)
        let early = try await entries(of: phone, in: scope)
        try await laptop.deliver([early[0]])
        world.advance(days: 8)
        try await write("recent", on: phone)
        try await phone.engine.applyRetention(now: Date(timeIntervalSince1970: Double(world.state.withLock { $0.now }) / 1000))
        try await laptop.deliver(entries(of: phone, in: scope))
        await laptop.engine.refreshHistory()
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 4)
        #expect(await MainActor.run { laptop.history.gaps.map(\.sequences) } == [2...2])
    }

    @Test func repeatedParcelsContinueWhereTheLastStoppedAndCarryReceiptsBack() async throws {
        let (_, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        let big = MessageKind<Data>("big", version: 1, maximumBytes: 100_000, retention: .days(90))
        for device in devices { try await device.data.register([big]) }
        for number in 0..<24 {
            _ = try await phone.engine.append(big.payload(Data(repeating: UInt8(number), count: 96_000)), to: scope)
        }
        var positions: [UInt64] = []
        for _ in 0..<3 {
            if let parcel = try await phone.engine.parcel(for: laptop.peer) { await laptop.engine.receive(parcel) }
            positions.append(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous })
            if positions.count == 1 { #expect(await states(laptop) == [.waitingForSource]) }
        }
        #expect(positions.first.map { $0 < 25 } == true)
        #expect(positions.last == 25)
        #expect(await states(laptop).isEmpty)
        let receipt = try #require(try await laptop.engine.parcel(for: phone.peer))
        await phone.engine.receive(receipt)
        #expect(try await phone.engine.database { db in try db.reports(scope, phone.peer.device)[laptop.peer.device]?.contiguous } == 25)
        let answer = try #require(try await phone.engine.parcel(for: laptop.peer))
        await laptop.engine.receive(answer)
        #expect(try await laptop.engine.parcel(for: phone.peer) == nil)
        #expect(try await phone.engine.parcel(for: laptop.peer) == nil)
    }

    @Test func aBacklogLargerThanOneSendArrivesPagedByAcknowledgements() async throws {
        let (_, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        let big = MessageKind<Data>("big", version: 1, maximumBytes: 100_000)
        for device in devices { try await device.data.register([big]) }
        for number in 0..<24 {
            _ = try await phone.engine.append(big.payload(Data(repeating: UInt8(number), count: 96_000)), to: scope)
        }
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 24 })
    }

    @Test func aRestartedDeviceLinksAgainAndCatchesUp() async throws {
        let (_, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(phone.peer.person)
        try await write("before", on: phone)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 1 })
        let restarted = try await laptop.restarted()
        try await restarted.data.register([note])
        try await write("after", on: phone)
        await restarted.engine.catchUp()
        #expect(try await eventually(.seconds(5)) { try await restarted.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 2 })
    }

    @Test func messagesMissedWhileOfflineArriveAsLiveOnReturn() async throws {
        let (world, devices) = try await person(devices: 2)
        let (phone, laptop) = (devices[0], devices[1])
        let arrived = Mutex<[(String, Arrival)]>([])
        let stream = await laptop.engine.messages()
        let watcher = Task {
            for await message in stream {
                if case .value(let text) = note.decode(message.payload) { arrived.withLock { $0.append((text, message.arrival)) } }
            }
        }
        await laptop.engine.catchUp()
        try await write("while online", on: phone)
        #expect(try await eventually { arrived.withLock { $0.count } == 1 })
        await laptop.setOnline(false)
        world.advance(days: 1)
        try await write("missed", on: phone)
        world.advance(days: 5)
        await laptop.setOnline(true)
        #expect(try await eventually { arrived.withLock { $0.count } == 2 })
        #expect(arrived.withLock { $0.map(\.1) } == [.live, .live])
        watcher.cancel()
    }

    @Test func historyOfADeviceRemovedWithAnUnknownEndStillReachesANewDevice() async throws {
        let (world, devices) = try await person(devices: 2)
        let (lost, laptop) = (devices[0], devices[1])
        let scope = LogScope.own(lost.peer.person)
        try await write("from the lost phone", on: lost)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, lost.peer.device).contiguous } == 1 })
        await lost.setOnline(false)
        world.state.withLock { $0.members[lost.peer.device]?.lastSequences = [:] }
        let recovered = try await world.device(of: lost.peer.person)
        try await recovered.data.register([note])
        await recovered.engine.catchUp()
        #expect(try await eventually { try await recovered.engine.database { db in try db.log(scope, lost.peer.device).contiguous } == 1 })
        #expect(try await eventually { await states(recovered).isEmpty })
    }

    @Test func entriesRefusedUnderAnEarlierEndComeBackWhenTheEndRises() async throws {
        let (world, devices) = try await person(devices: 3)
        let (phone, laptop, tablet) = (devices[0], devices[1], devices[2])
        let scope = LogScope.own(phone.peer.person)
        await laptop.setOnline(false)
        for text in ["one", "two", "three"] { try await write(text, on: phone) }
        await tablet.engine.catchUp()
        #expect(try await eventually { try await tablet.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 3 })
        try await laptop.deliver([entries(of: phone, in: scope)[0]])
        await phone.setOnline(false)
        world.remove(phone, pinned: [scope: 1])
        await laptop.setOnline(true)
        await laptop.engine.membershipChanged()
        await tablet.engine.membershipChanged()
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 1)
        world.remove(phone, pinned: [scope: 3])
        await laptop.engine.membershipChanged()
        #expect(try await eventually { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 3 })
    }
}
