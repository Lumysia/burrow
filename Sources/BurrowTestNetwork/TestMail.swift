import BurrowNetwork
import BurrowShim
import Foundation

package final class TestMail: Sendable {
    private let server: LocalMailServer

    private init(server: LocalMailServer) {
        self.server = server
    }

    package static func start() async throws(TestNetworkError) -> TestMail {
        guard let server = try? await LocalMailServer.start() else { throw .mailFailed }
        return TestMail(server: server)
    }

    package func login(for address: String) -> MailLogin {
        let account = server.account(address: address)
        let host = { (server: MailServer) in MailHost(host: server.host, port: server.port, security: .plain) }
        return MailLogin(address: account.address, login: account.login, password: account.password, imap: host(account.imap), smtp: host(account.smtp))
    }

    package func held(for address: String) -> UInt32 {
        server.held(address: address)
    }

    package func deliver(_ raw: Data, to address: String) {
        server.deliver(address: address, raw: raw)
    }

    package func stop() {
        server.stop()
    }
}
