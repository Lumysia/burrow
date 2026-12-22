import BurrowCore
import BurrowNetwork
import BurrowPeople
import BurrowSync
import Foundation
import Synchronization

package struct MailAddress: Hashable, Sendable, Codable {
    package let address: String
    package let key: Data

    package static let kind = KindDescriptor(name: "burrow.mail-address", category: .record(.perDevice, .ownFriendsAndGroups), maximumBytes: 1024, retention: .forever)
}

struct MailAccount: Hashable, Sendable, Codable {
    let login: MailLogin
    let key: Data
}

package final class Mailing: Carrier {
    package static let route = CarrierRoute("mail")
    package static let chatmailRelays = ["nine.testrun.org", "chat.adminforge.de", "d.gaufr.es", "chtml.ca"]
    static let secretName = "mail-account"
    static let pagesPerCollect = 16

    package typealias AccountMaker = @Sendable (URL?) async throws(MailError) -> MailLogin

    private struct State {
        var enabled: Bool
        var account: MailAccount?
        var transport: MailTransport?
        var receive: (@Sendable (SealedParcel) async -> Bool)?
        var settling: Task<BurrowError?, Never>?
    }

    package var route: CarrierRoute { Self.route }
    package let delay: Duration
    package let openings: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation
    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: PeopleMembership
    private let secrets: any SecretStore
    private let proxy: URL?
    private let makeAccount: AccountMaker
    private let state: Mutex<State>

    package init(me: PeerDevice, engine: SyncEngine, membership: PeopleMembership, secrets: any SecretStore, enabled: Bool, proxy: URL? = nil, delay: Duration = .seconds(10), makeAccount: @escaping AccountMaker = Mailing.chatmailAccount) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.secrets = secrets
        self.proxy = proxy
        self.delay = delay
        self.makeAccount = makeAccount
        state = Mutex(State(enabled: enabled))
        (openings, opened) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package static func chatmailAccount(proxy: URL?) async throws(MailError) -> MailLogin {
        try await MailTransport.createChatmailAccount(on: chatmailRelays.randomElement() ?? chatmailRelays[0], proxy: proxy)
    }

    package var address: String? { state.withLock { $0.enabled ? $0.account?.login.address : nil } }

    package func start(receiving: @escaping @Sendable (SealedParcel) async -> Bool) async {
        let saved = (try? secrets.read(Self.secretName)).flatMap { try? Wire.decode(MailAccount.self, from: $0, limit: 64 * 1024) }
        state.withLock { state in
            state.receive = receiving
            state.account = saved
        }
        _ = queueSettling()
    }

    package func setEnabled(_ enabled: Bool) async throws(BurrowError) {
        state.withLock { $0.enabled = enabled }
        try await settled()
    }

    package func replaceAccount() async throws(BurrowError) -> String {
        state.withLock { state in
            state.account = nil
            state.transport = nil
        }
        try secret { () throws(SecretError) in try secrets.delete(Self.secretName) }
        try await settled()
        guard let address else { throw .unreachable }
        return address
    }

    private func settled() async throws(BurrowError) {
        if let error = await queueSettling().value { throw error }
    }

    private func queueSettling() -> Task<BurrowError?, Never> {
        state.withLock { state in
            let previous = state.settling
            let next = Task { () async -> BurrowError? in
                _ = await previous?.value
                do throws(BurrowError) {
                    try await self.settle()
                    return nil
                } catch {
                    return error
                }
            }
            state.settling = next
            return next
        }
    }

    private func settle() async throws(BurrowError) {
        guard state.withLock({ $0.enabled }) else {
            state.withLock { $0.transport = nil }
            return try await publish(nil)
        }
        let account = try await currentAccount()
        if state.withLock({ $0.transport == nil }) {
            guard let transport = try? await MailTransport(login: account.login, proxy: proxy) else { throw .unreachable }
            state.withLock { $0.transport = transport }
        }
        try await publish(MailAddress(address: account.login.address, key: account.key))
        opened.yield()
    }

    private func currentAccount() async throws(BurrowError) -> MailAccount {
        if let account = state.withLock({ $0.account }) { return account }
        let login: MailLogin
        do { login = try await makeAccount(proxy) } catch { throw .unreachable }
        let account = MailAccount(login: login, key: Randomness.bytes(32))
        guard let bytes = try? Wire.encode(account) else { throw .invalid }
        try secret { () throws(SecretError) in try secrets.write(bytes, as: Self.secretName) }
        state.withLock { $0.account = account }
        return account
    }

    private func secret(_ body: () throws(SecretError) -> Void) throws(BurrowError) {
        do { try body() } catch { throw .store(.unreadable(String(describing: error))) }
    }

    private func publish(_ address: MailAddress?) async throws(BurrowError) {
        let value = address.flatMap { try? Wire.encode($0) } ?? Data()
        if case .perDevice(let current) = try await engine.state(of: MailAddress.kind.name), (current[me.device] ?? Data()) == value { return }
        try await engine.apply(.setOwn(value), to: MailAddress.kind.name)
    }

    package func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover {
        guard let transport = state.withLock({ $0.transport }),
              let address = await address(of: device),
              let bytes = try? Wire.encode(parcel),
              (try? await transport.send(bytes, to: address.address, key: address.key)) != nil
        else { return .notTaken }
        return .held(.mail)
    }

    package func collect() async {
        guard let (transport, key, receive) = state.withLock({ state in
            state.transport.flatMap { transport in state.account.flatMap { account in state.receive.map { (transport, account.key, $0) } } }
        }) else { return }
        guard let inbox = try? await transport.inbox() else { return }
        await take(from: inbox, key: key, receive)
        await inbox.close()
    }

    private func take(from inbox: MailInbox, key: Data, _ receive: @Sendable (SealedParcel) async -> Bool) async {
        for _ in 0..<Self.pagesPerCollect {
            guard let page = try? await inbox.fetch(), !(page.mails.isEmpty && page.skipped.isEmpty) else { return }
            for mail in page.mails {
                guard let bytes = MailTransport.open(mail, key: key),
                      let parcel = try? Wire.decode(SealedParcel.self, from: bytes, limit: SealedParcel.maximumBytes)
                else { continue }
                _ = await receive(parcel)
            }
            guard (try? await inbox.delete(page.mails.map(\.uid) + page.skipped)) != nil else { return }
        }
    }

    private func address(of device: PeerDevice) async -> MailAddress? {
        guard let bytes = await membership.record(MailAddress.kind, of: device), !bytes.isEmpty else { return nil }
        return try? Wire.decode(MailAddress.self, from: bytes, limit: MailAddress.kind.maximumBytes)
    }
}
