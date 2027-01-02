import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct MailTests {
    static let key = Data(repeating: 21, count: 32)

    @Test func sealedMailArrivesOpensWithItsKeyAndIsDeleted() async throws {
        let server = try await TestMail.start()
        let alice = try await MailTransport(login: server.login(for: "alice@test.example"))
        let bob = try await MailTransport(login: server.login(for: "bob@test.example"))
        try await alice.send(Data("entries for bob".utf8), to: "bob@test.example", key: Self.key)
        let inbox = try await bob.inbox()
        let mails = try await inbox.fetch().mails
        #expect(mails.map(\.from) == ["alice@test.example"])
        let mail = try #require(mails.first)
        #expect(!mail.raw.contains(Data("entries for bob".utf8)))
        #expect(MailTransport.open(mail, key: Self.key) == Data("entries for bob".utf8))
        #expect(MailTransport.open(mail, key: Data(repeating: 22, count: 32)) == nil)
        try await inbox.delete(mails.map(\.uid))
        #expect(try await inbox.fetch().mails.isEmpty)
        await inbox.close()
        #expect(server.held(for: "bob@test.example") == 0)
        server.stop()
    }

    @Test func aWrongPasswordCannotFetch() async throws {
        let server = try await TestMail.start()
        let real = server.login(for: "carol@test.example")
        let wrong = MailLogin(address: real.address, login: real.login, password: "not it", imap: real.imap, smtp: real.smtp)
        await #expect(throws: MailError.unreachable) { try await MailTransport(login: wrong).inbox() }
        _ = try await MailTransport(login: real).inbox()
        server.stop()
    }

    @Test func mailGoesThroughTheProxy() async throws {
        let server = try await TestMail.start()
        let proxy = try await TestProxy.start()
        let alice = try await MailTransport(login: server.login(for: "alice@test.example"), proxy: proxy.url)
        try await alice.send(Data("hi".utf8), to: "dan@test.example", key: Self.key)
        #expect(server.held(for: "dan@test.example") == 1)
        #expect(proxy.tunnels >= 1)
        try #require(alice.bridge).stop()
        try await Task.sleep(for: .milliseconds(100))
        await #expect(throws: MailError.unreachable) { try await alice.send(Data("asleep".utf8), to: "dan@test.example", key: Self.key) }
        await alice.renew()
        try await alice.send(Data("awake".utf8), to: "dan@test.example", key: Self.key)
        #expect(server.held(for: "dan@test.example") == 2)
        proxy.stop()
        await #expect(throws: MailError.unreachable) { try await alice.send(Data("again".utf8), to: "dan@test.example", key: Self.key) }
        server.stop()
    }

    @Test func mailTooLargeForAReaderIsRefusedBeforeSending() async throws {
        let server = try await TestMail.start()
        let alice = try await MailTransport(login: server.login(for: "alice@test.example"))
        await #expect(throws: MailError.tooLarge(limit: MailTransport.mailLimit)) {
            try await alice.send(Data(count: MailTransport.mailLimit), to: "erin@test.example", key: Self.key)
        }
        #expect(server.held(for: "erin@test.example") == 0)
        server.stop()
    }

    @Test func aReaderMovesPastMailTooLargeToRead() async throws {
        let server = try await TestMail.start()
        let alice = try await MailTransport(login: server.login(for: "alice@test.example"))
        let frank = try await MailTransport(login: server.login(for: "frank@test.example"))
        server.deliver(Data(count: MailTransport.mailLimit + 1), to: "frank@test.example")
        try await alice.send(Data("small".utf8), to: "frank@test.example", key: Self.key)
        let inbox = try await frank.inbox()
        let page = try await inbox.fetch(limit: 1)
        #expect(page.mails.map(\.from) == ["alice@test.example"])
        #expect(page.skipped.count == 1)
        try await inbox.delete(page.skipped + page.mails.map(\.uid))
        await inbox.close()
        #expect(server.held(for: "frank@test.example") == 0)
        server.stop()
    }
}
