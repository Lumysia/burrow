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
    package static let retryPace = LinkKeeper.Pace(sweep: .seconds(5), longest: .seconds(600))

    package typealias AccountMaker = @Sendable (URL?) async throws(MailError) -> MailLogin

    private struct State {
        var enabled: Bool
        var account: MailAccount?
        var transport: MailTransport?
        var receive: ParcelReceiver?
        var settling: Task<BurrowError?, Never>?
        var unsettled = 0
        var retry: Task<Void, Never>?
        var failures = 0
        var isClosed = false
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
    private let retryPace: LinkKeeper.Pace
    private let makeAccount: AccountMaker
    private let state: Mutex<State>

    package init(me: PeerDevice, engine: SyncEngine, membership: PeopleMembership, secrets: any SecretStore, enabled: Bool, proxy: URL? = nil, delay: Duration = .seconds(10), retryPace: LinkKeeper.Pace = Mailing.retryPace, makeAccount: @escaping AccountMaker = Mailing.chatmailAccount) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.secrets = secrets
        self.proxy = proxy
        self.delay = delay
        self.retryPace = retryPace
        self.makeAccount = makeAccount
        state = Mutex(State(enabled: enabled))
        (openings, opened) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package static func chatmailAccount(proxy: URL?) async throws(MailError) -> MailLogin {
        try await account(onOneOf: chatmailRelays) { relay async throws(MailError) in try await MailTransport.createChatmailAccount(on: relay, proxy: proxy) }
    }

    static func account(onOneOf relays: [String], make: (String) async throws(MailError) -> MailLogin) async throws(MailError) -> MailLogin {
        var failure = MailError.unreachable
        for relay in relays.shuffled() where !Task.isCancelled {
            do { return try await make(relay) } catch { failure = error }
        }
        throw failure
    }

    package var address: String? { state.withLock { $0.enabled ? $0.account?.login.address : nil } }

    package func start(receiving: @escaping ParcelReceiver) async {
        state.withLock { $0.receive = receiving }
        _ = queueSettling()
    }

    package func close() {
        state.withLock { state in
            state.isClosed = true
            state.retry?.cancel()
            state.settling?.cancel()
        }
        opened.finish()
    }

    package func renew() async {
        await state.withLock { $0.transport }?.renew()
    }

    package func setEnabled(_ enabled: Bool) async throws(BurrowError) {
        state.withLock { $0.enabled = enabled }
        try await settled()
    }

    package func replaceAccount() async throws(BurrowError) -> String {
        try await settled(replacing: true)
        guard let address else { throw .unreachable }
        return address
    }

    private func settled(replacing: Bool = false) async throws(BurrowError) {
        if let error = await queueSettling(replacing: replacing).value { throw error }
    }

    private func queueSettling(replacing: Bool = false) -> Task<BurrowError?, Never> {
        state.withLock { state in
            let previous = state.settling
            state.unsettled += 1
            let next = Task { () async -> BurrowError? in
                _ = await previous?.value
                defer { self.state.withLock { $0.unsettled -= 1 } }
                do throws(BurrowError) {
                    try await self.settle(replacing: replacing)
                    return nil
                } catch {
                    self.retryLater()
                    return error
                }
            }
            state.settling = next
            return next
        }
    }

    private func retryLater() {
        state.withLock { state in
            guard state.enabled, !state.isClosed, state.retry == nil else { return }
            state.failures += 1
            state.retry = Task { [weak self, wait = retryPace.wait(afterFailures: state.failures)] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled else { return }
                self?.retryNow()
            }
        }
    }

    private func retryNow() {
        let isIdle = state.withLock { state in
            state.retry?.cancel()
            state.retry = nil
            return state.enabled && !state.isClosed && state.unsettled == 0
        }
        if isIdle { _ = queueSettling() }
    }

    private func checkOpen() throws(BurrowError) {
        guard !state.withLock({ $0.isClosed }) else { throw .closed }
    }

    private func settle(replacing: Bool) async throws(BurrowError) {
        try checkOpen()
        guard state.withLock({ $0.enabled }) else {
            state.withLock { $0.transport = nil }
            return try await publish(nil)
        }
        let account = try await account(replacing: replacing)
        if state.withLock({ $0.transport == nil }) {
            guard let transport = try? await MailTransport(login: account.login, proxy: proxy) else { throw .unreachable }
            state.withLock { $0.transport = transport }
        }
        try checkOpen()
        try await publish(MailAddress(address: account.login.address, key: account.key))
        opened.yield()
    }

    private func account(replacing: Bool) async throws(BurrowError) -> MailAccount {
        if !replacing {
            if let account = state.withLock({ $0.account }) { return account }
            if let account = try savedAccount() {
                state.withLock { $0.account = account }
                return account
            }
        }
        let login: MailLogin
        do { login = try await makeAccount(proxy) } catch { throw .unreachable }
        try checkOpen()
        let account = MailAccount(login: login, key: Randomness.bytes(32))
        let bytes = try Wire.encode(account)
        try secrets.writing(bytes, as: Self.secretName)
        state.withLock { state in
            state.account = account
            state.transport = nil
        }
        return account
    }

    private func savedAccount() throws(BurrowError) -> MailAccount? {
        try secrets.reading(Self.secretName).flatMap { try? Wire.decode(MailAccount.self, from: $0, limit: 64 * 1024) }
    }

    private func publish(_ address: MailAddress?) async throws(BurrowError) {
        let value = address.flatMap { try? Wire.encode($0) } ?? Data()
        if case .perDevice(let current) = try await engine.state(of: MailAddress.kind.name), (current[me.device] ?? Data()) == value { return }
        try await engine.apply(.setOwn(value), to: MailAddress.kind.name)
    }

    package func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover {
        guard let transport = await transport() else { return .notTaken }
        guard let address = await address(of: device), let bytes = try? Wire.encode(parcel) else { return .notTaken }
        do {
            try await transport.send(bytes, to: address.address, key: address.key)
            state.withLock { $0.failures = 0 }
            return .held(.mail)
        } catch {
            if error == .unreachable { retryLater() }
            return .notTaken
        }
    }

    private func transport() async -> MailTransport? {
        if let transport = state.withLock({ $0.transport }) { return transport }
        retryNow()
        let settling = state.withLock { $0.enabled && !$0.isClosed ? $0.settling : nil }
        guard let settling, await settling.value == nil else { return nil }
        return state.withLock { $0.transport }
    }

    package func collect() async {
        state.withLock { $0.failures = 0 }
        guard let (transport, key, receive) = state.withLock({ state in
            state.transport.flatMap { transport in state.account.flatMap { account in state.receive.map { (transport, account.key, $0) } } }
        }) else { return retryNow() }
        guard let inbox = try? await transport.inbox() else { return }
        await take(from: inbox, key: key, receive)
        await inbox.close()
    }

    private func take(from inbox: MailInbox, key: Data, _ receive: ParcelReceiver) async {
        for _ in 0..<Self.pagesPerCollect {
            guard let page = try? await inbox.fetch(), !(page.mails.isEmpty && page.skipped.isEmpty) else { return }
            var finished = page.skipped
            for mail in page.mails {
                if let parcel = MailTransport.open(mail, key: key).flatMap({ try? Wire.decode(SealedParcel.self, from: $0, limit: SealedParcel.maximumBytes) }),
                   (try? await receive(parcel)) == nil {
                    try? await inbox.delete(finished)
                    return
                }
                finished.append(mail.uid)
            }
            guard (try? await inbox.delete(finished)) != nil else { return }
        }
    }

    private func address(of device: PeerDevice) async -> MailAddress? {
        guard let bytes = await membership.record(MailAddress.kind, of: device), !bytes.isEmpty else { return nil }
        return try? Wire.decode(MailAddress.self, from: bytes, limit: MailAddress.kind.maximumBytes)
    }
}
