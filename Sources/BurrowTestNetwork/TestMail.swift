import BurrowNetwork
import BurrowTestShim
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
        let host = { (port: UInt16) in MailHost(host: "127.0.0.1", port: port, security: .plain) }
        return MailLogin(address: address, login: address, password: server.password(), imap: host(server.imapPort()), smtp: host(server.smtpPort()))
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
