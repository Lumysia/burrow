import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package struct MailHost: Hashable, Sendable, Codable {
    package enum Security: Hashable, Sendable, Codable {
        case tls
        case startTLS
        case plain
    }

    package let host: String
    package let port: UInt16
    package let security: Security

    package init(host: String, port: UInt16, security: Security) {
        self.host = host
        self.port = port
        self.security = security
    }
}

package struct MailLogin: Hashable, Sendable, Codable {
    package let address: String
    package let login: String
    package let password: String
    package let imap: MailHost
    package let smtp: MailHost

    package init(address: String, login: String, password: String, imap: MailHost, smtp: MailHost) {
        self.address = address
        self.login = login
        self.password = password
        self.imap = imap
        self.smtp = smtp
    }
}

package struct ReceivedMail: Hashable, Sendable {
    package let uid: UInt32
    package let from: String
    package let raw: Data
}

package struct MailPage: Hashable, Sendable {
    package let mails: [ReceivedMail]
    package let skipped: [UInt32]
}

package enum MailError: Error, Equatable {
    case unreachable
    case invalid
    case tooLarge(limit: Int)
}

package final class MailTransport: Sendable {
    package static let mailLimit = Int(BurrowShim.mailLimit())
    package let login: MailLogin
    private let way: Mutex<Way>
    private let proxy: URL?

    private struct Way {
        let mailbox: Mailbox
        let bridge: ProxyBridge?
    }

    package init(login: MailLogin, proxy: URL? = nil) async throws(MailError) {
        way = Mutex(try await Self.opened(login, proxy))
        self.proxy = proxy
        self.login = login
    }

    package func renew() async {
        guard proxy != nil, let next = try? await Self.opened(login, proxy) else { return }
        way.withLock { $0 = next }
    }

    private static func opened(_ login: MailLogin, _ proxy: URL?) async throws(MailError) -> Way {
        do {
            let bridge = try await ProxyBridge.started(for: proxy)
            return Way(mailbox: try Mailbox(account: MailAccount(login), proxy: bridge?.url()), bridge: bridge)
        } catch {
            throw .invalid
        }
    }

    private var mailbox: Mailbox { way.withLock { $0.mailbox } }

    package var bridge: ProxyBridge? { way.withLock { $0.bridge } }

    package static func createChatmailAccount(on relay: String, proxy: URL? = nil) async throws(MailError) -> MailLogin {
        do {
            let bridge = try await ProxyBridge.started(for: proxy)
            defer { bridge?.stop() }
            return MailLogin(try await BurrowShim.createChatmailAccount(relay: relay, proxy: bridge?.url()))
        } catch {
            throw .unreachable
        }
    }

    package func send(_ payload: Data, to address: String, key: Data) async throws(MailError) {
        let sealed: Data
        do {
            sealed = try sealMail(from: login.address, to: address, key: key, payload: payload, now: UInt64(Date.now.timeIntervalSince1970))
        } catch {
            throw .invalid
        }
        do {
            try await mailbox.send(to: address, mail: sealed)
        } catch ShimError.TooLarge {
            throw .tooLarge(limit: Self.mailLimit)
        } catch {
            throw .unreachable
        }
    }

    package func inbox() async throws(MailError) -> MailInbox {
        do {
            return MailInbox(try await mailbox.open())
        } catch {
            throw .unreachable
        }
    }

    package static func open(_ mail: ReceivedMail, key: Data) -> Data? {
        openMail(raw: mail.raw, key: key)
    }
}

package final class MailInbox: Sendable {
    private let inbox: Inbox

    init(_ inbox: Inbox) {
        self.inbox = inbox
    }

    package func fetch(limit: Int = 64) async throws(MailError) -> MailPage {
        do {
            let page = try await inbox.fetch(limit: UInt32(clamping: limit))
            return MailPage(mails: page.mails.map { ReceivedMail(uid: $0.uid, from: $0.from, raw: $0.raw) }, skipped: page.skipped)
        } catch {
            throw .unreachable
        }
    }

    package func delete(_ uids: [UInt32]) async throws(MailError) {
        do {
            try await inbox.delete(uids: uids)
        } catch {
            throw .unreachable
        }
    }

    package func close() async {
        await inbox.close()
    }
}

extension MailLogin {
    init(_ account: MailAccount) {
        self.init(address: account.address, login: account.login, password: account.password, imap: MailHost(account.imap), smtp: MailHost(account.smtp))
    }
}

extension MailHost {
    init(_ server: MailServer) {
        let security: Security = switch server.security {
        case .tls: .tls
        case .startTls: .startTLS
        case .plain: .plain
        }
        self.init(host: server.host, port: server.port, security: security)
    }

    var shim: MailServer {
        let security: MailSecurity = switch self.security {
        case .tls: .tls
        case .startTLS: .startTls
        case .plain: .plain
        }
        return MailServer(host: host, port: port, security: security)
    }
}

extension MailAccount {
    init(_ login: MailLogin) {
        self.init(address: login.address, login: login.login, password: login.password, imap: login.imap.shim, smtp: login.smtp.shim)
    }
}
