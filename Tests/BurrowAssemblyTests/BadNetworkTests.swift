@testable import BurrowAssembly
import BurrowCore
import BurrowNetwork
import BurrowShim
import BurrowTestNetwork
import Foundation
import GRDB
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct BadNetworkTests {
    typealias Place = OpeningTests.Place

    static let notServers: [(ServerList, String)] = [(.nostrRelays, "https://relay.example"), (.relays, "relay.example"), (.pkarrRelays, "ftp://x"), (.relays, "https://relay.example:99999")]

    @Test func whatOpeningCannotUseIsRefusedWhenItIsSet() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        for (list, text) in Self.notServers {
            let url = try #require(URL(string: text))
            await #expect(throws: BurrowError.invalid) { try await ana.network.add(url, to: list, token: nil) }
            #expect(await ana.network.settings().servers[list]?.map(\.url).contains(url) == false)
        }
        let notAProxy = NetworkOptions(proxy: .http(try #require(URL(string: "ftp://nowhere"))), localDiscovery: false, mail: false)
        await #expect(throws: BurrowError.invalid) { try await ana.network.update(notAProxy) }
        #expect(await ana.network.settings().options.proxy == .none)
        await ana.close()
        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        await again.close()
        await place.stop()
    }

    @Test func storedAddressesThatAreNoServersAreSkippedAndReported() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let book = try #require(ana.network as? NetworkArea).book
        for (list, text) in Self.notServers { try book.setServers(try book.servers(list) + [try #require(URL(string: text))], for: list) }
        await ana.close()

        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        let servers = await again.network.check().servers
        for (list, text) in Self.notServers { #expect(servers.first { $0.list == list && $0.url.absoluteString == text }?.state == .invalid) }
        #expect(servers.first { $0.url == place.net.relayURL }?.state == .connected)
        await again.close()
        await place.stop()
    }

    @Test func relayOnlyAppliesAtOnceAndAfterOpeningAgain() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let area = try #require(ana.network as? NetworkArea)
        #expect(!area.network.address.direct.isEmpty)
        var options = await ana.network.settings().options
        options.relayOnly = true
        try await ana.network.update(options)
        #expect(area.network.address.direct.isEmpty)
        #expect(await ana.network.check().isRelayOnly)
        await ana.close()

        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        let opened = try #require(again.network as? NetworkArea)
        #expect(await opened.network.reachable().direct.isEmpty)
        #expect(!opened.boards.boards.contains { $0.kind == .mainlineDHT })
        await again.close()
        await place.stop()
    }

    @Test func relayOnlyIsSetWhileNoMailServerAnswers() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        var options = NetworkOptions(proxy: .http(try #require(URL(string: "http://127.0.0.1:9"))), localDiscovery: false, mail: true)
        try #require(ana.network as? NetworkArea).book.setOptions(options)
        await ana.close()

        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        options.relayOnly = true
        try await again.network.update(options)
        #expect(await again.network.settings().options.relayOnly)
        #expect(await again.network.settings().mailAddress == nil)
        await again.close()
        await place.stop()
    }

    @Test func afterASuspensionTheServersAreReachedThroughTheProxyAgain() async throws {
        let place = try await Place.start()
        let proxy = try await TestProxy.start(.http)
        let ana = try await place.create("Ana", proxy: .http(proxy.url))
        let area = try #require(ana.network as? NetworkArea)
        let slot = BoardSlot(secret: Data(repeating: 7, count: 32))
        try await area.boards.put(Data("before".utf8), sequence: 1, at: slot)
        let closedBySystem = try #require(area.boards.bridge)
        closedBySystem.stop()

        #expect(await area.network.renewAfterSleep(now: .now + .seconds(60)))
        #expect(area.boards.bridge !== closedBySystem)
        try await area.boards.put(Data("after".utf8), sequence: 2, at: slot)
        #expect(await area.boards.read(slot).records.first?.value == Data("after".utf8))
        await ana.close()
        proxy.stop()
        await place.stop()
    }

    @Test func networkSettingsThatDoNotOpenAreResetWithoutOpening() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let me = ana.identity.me
        try #require(ana.network as? NetworkArea).book.setOptions(NetworkOptions(proxy: .http(try #require(URL(string: "ftp://nowhere")))))
        await ana.close()
        await #expect(throws: BurrowError.invalid) { try await place.open("Ana") }

        try Burrow.resetNetwork(place.configuration("Ana"))
        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        #expect(again.identity.me == me)
        #expect(await again.network.settings().options.proxy == .none)
        await again.close()
        await place.stop()
    }

    @Test func aProxysPasswordIsKeptWithTheSecretsNotInTheDatabase() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let book = try #require(ana.network as? NetworkArea).book
        let options = NetworkOptions(proxy: .http(try #require(URL(string: "http://ana:correct-horse@127.0.0.1:9"))), localDiscovery: false, mail: false)
        let bytes = try JSONEncoder().encode(options)
        try book.secrets.delete(NetworkBook.optionsSecret)
        try book.store.write { try $0.execute(sql: "INSERT INTO assembly_options (options) VALUES (?)", arguments: [bytes]) }
        #expect(try book.options() == options)
        #expect(try book.store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM assembly_options") } == 0)
        #expect(try book.options() == options)
        try book.store.write { try $0.execute(sql: "INSERT INTO assembly_options (options) VALUES (?)", arguments: [bytes]) }
        #expect(try book.options() == options)
        #expect(try book.store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM assembly_options") } == 0)
        await ana.close()
        let folder = place.configuration("Ana").identityFolder
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.lastPathComponent.hasPrefix("burrow.sqlite") {
            #expect(try Data(contentsOf: file).range(of: Data("correct-horse".utf8)) == nil, "\(file.lastPathComponent)")
        }
        await place.stop()
    }

    @Test func anIdentityWhoseCreationFailedIsNotKeptWithoutItsPhrase() async throws {
        let place = try await Place.start()
        let notAProxy = Proxy.http(try #require(URL(string: "ftp://nowhere")))
        await #expect(throws: BurrowError.self) { try await place.create("Ana", proxy: notAProxy) }
        guard case .needsSetup(let setup) = try await place.open("Ana") else { Issue.record("an identity nobody has the phrase of was kept"); return }
        let ana = try await setup.create(Profile(name: "Ana"), deviceName: "Ana's Mac").burrow
        #expect(await MainActor.run { ana.identity.devices.all.map(\.name) } == ["Ana's Mac"])
        await ana.close()
        await #expect(throws: BurrowError.notAllowed) { try await setup.create(Profile(name: "Ben"), deviceName: "Ben's Mac") }
        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        #expect(await again.identity.myProfile().name == "Ana")
        await again.close()
        await place.stop()
    }

    @Test func anOpeningThatFailedLeavesNothingRunning() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let before = Set(try #require(ana.network as? NetworkArea).network.address.direct)
        #expect(!before.isEmpty)
        await ana.close()

        let database = try DatabaseQueue(path: place.configuration("Ana").identityFolder.appending(path: "burrow.sqlite").path)
        try await database.write { db in try db.execute(sql: "ALTER TABLE sync_kinds RENAME TO misplaced") }
        await #expect(throws: BurrowError.self) { try await place.open("Ana") }

        try await database.write { db in try db.execute(sql: "ALTER TABLE misplaced RENAME TO sync_kinds") }
        try database.close()
        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready"); return }
        #expect(Set(try #require(again.network as? NetworkArea).network.address.direct) == before)
        await again.close()
        await place.stop()
    }
}
