import BurrowCore
import BurrowSync
import Foundation

package actor Courier {
    private struct Errand: Hashable {
        let route: CarrierRoute
        let device: PeerDevice
    }

    static let parcelsPerErrand = 64
    package static let grace = Duration.seconds(5)
    static let partingGrace = Duration.seconds(1)

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: any Membership
    private let carriers: [CarrierRoute: any Carrier]
    private let marks: HeldMarks
    private let doorbell: Doorbell?
    private let grace: Duration
    private var waiting: [Errand: Task<Void, Never>] = [:]
    private var running: [Errand: Task<Void, Never>] = [:]
    private var ringing: [PeerDevice: Task<Void, Never>] = [:]
    private var wanted: [PeerDevice: RingReason] = [:]
    private var unread: [PeerDevice: Task<Void, Never>] = [:]
    private var watchers: [Task<Void, Never>] = []

    package init(me: PeerDevice, engine: SyncEngine, membership: any Membership, carriers: [any Carrier], doorbell: Doorbell? = nil, grace: Duration = Courier.grace) {
        self.me = me
        self.grace = grace
        self.doorbell = doorbell
        self.engine = engine
        self.membership = membership
        self.carriers = Dictionary(carriers.map { ($0.route, $0) }, uniquingKeysWith: { first, _ in first })
        marks = HeldMarks(me: me, engine: engine, membership: membership)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(CarrierKinds.all)
        let engine = engine
        for carrier in carriers.values {
            await carrier.start { sealed async throws(BurrowError) in try await engine.receive(sealed) }
            let openings = carrier.openings
            let route = carrier.route
            watchers.append(Task { [weak self] in
                for await _ in openings { await self?.offerEverything(on: route) }
            })
        }
        let grown = await engine.grown()
        watchers.append(Task { [weak self] in
            for await scope in grown { await self?.offer(scope) }
        })
        await offerEverything()
    }

    package func catchUp() async {
        let start = ContinuousClock.now
        await withTaskGroup { group in
            for carrier in carriers.values { group.addTask { await carrier.collect() } }
        }
        Trace(.delivery).note("carriers collected: \(carriers.count) carriers in \(start.millisecondsSince) ms")
        await offerEverything()
    }

    package func offerEverything() async {
        await doorbell?.bells.handKeys()
        for device in await everyone() { ringUnread(device) }
        for route in carriers.keys { await offerEverything(on: route) }
    }

    package func handOver() async {
        for wait in waiting.values { wait.cancel() }
        waiting = [:]
        let devices = await everyone()
        async let told: Void = ringOwed(devices)
        await withTaskGroup { group in
            for route in carriers.keys {
                for device in devices { group.addTask { await self.run(Errand(route: route, device: device)) } }
            }
        }
        await told
        for ring in ringing.values { await ring.value }
    }

    package func close() {
        for task in watchers + waiting.values + running.values + ringing.values + unread.values { task.cancel() }
        watchers = []
        waiting = [:]
        unread = [:]
        wanted = [:]
    }

    private func offer(_ scope: LogScope) async {
        await doorbell?.bells.handKey(in: scope)
        for device in await recipients(in: scope) {
            ringUnread(device)
            for route in carriers.keys { schedule(Errand(route: route, device: device)) }
        }
    }

    private func offerEverything(on route: CarrierRoute) async {
        for device in await everyone() { schedule(Errand(route: route, device: device)) }
    }

    private func everyone() async -> Set<PeerDevice> {
        var devices = Set<PeerDevice>()
        for scope in await membership.scopes() { devices.formUnion(await recipients(in: scope)) }
        return devices
    }

    private func recipients(in scope: LogScope) async -> [PeerDevice] {
        await membership.devices(in: scope).filter { $0.isActive && $0.peer != me }.map(\.peer)
    }

    private func schedule(_ errand: Errand) {
        guard let carrier = carriers[errand.route], waiting[errand] == nil else { return }
        waiting[errand] = Task { [weak self] in
            try? await Task.sleep(for: carrier.delay)
            guard !Task.isCancelled else { return }
            await self?.runWaited(errand)
        }
    }

    private func runWaited(_ errand: Errand) async {
        waiting[errand] = nil
        await run(errand)
    }

    private func run(_ errand: Errand) async {
        while let current = running[errand] { await current.value }
        guard let carrier = carriers[errand.route] else { return }
        let task = Task {
            await deliver(errand, on: carrier)
            running[errand] = nil
        }
        running[errand] = task
        await task.value
    }

    private func deliver(_ errand: Errand, on carrier: any Carrier) async {
        for _ in 0..<Self.parcelsPerErrand {
            guard !Task.isCancelled, let draft = try? await engine.draft(for: errand.device, route: errand.route) else { return }
            let handover = await carrier.carry(draft.sealed, to: errand.device)
            guard handover != .notTaken else { return }
            await engine.taken(draft)
            if case .held(let holder) = handover {
                await marks.mark(draft, heldBy: holder)
                ring(errand.device, for: .waiting)
            }
        }
    }

    private func ringUnread(_ device: PeerDevice) {
        guard doorbell != nil, unread[device] == nil else { return }
        unread[device] = Task { [weak self, grace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            await self?.ringWaited(device)
        }
    }

    private func ringWaited(_ device: PeerDevice) {
        unread[device] = nil
        ring(device, for: .unread)
    }

    private func ringOwed(_ devices: Set<PeerDevice>) async {
        guard let doorbell else { return }
        for wait in unread.values { wait.cancel() }
        unread = [:]
        var owed: [PeerDevice] = []
        for device in devices where await doorbell.owes(device) { owed.append(device) }
        guard !owed.isEmpty else { return }
        try? await Task.sleep(for: min(grace, Self.partingGrace))
        for device in owed { ring(device, for: .unread) }
    }

    private func ring(_ device: PeerDevice, for reason: RingReason) {
        guard let doorbell else { return }
        wanted[device] = max(wanted[device] ?? reason, reason)
        guard ringing[device] == nil else { return }
        ringing[device] = Task {
            while let reason = wanted.removeValue(forKey: device) { await doorbell.ring(device, for: reason) }
            ringing[device] = nil
        }
    }
}
