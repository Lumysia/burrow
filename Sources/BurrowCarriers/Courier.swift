import BurrowCore
import BurrowSync
import Foundation

package actor Courier {
    private struct Errand: Hashable {
        let route: CarrierRoute
        let device: PeerDevice
    }

    private struct Attempt {
        var through: [LogScope: UInt64]
        let start: ContinuousClock.Instant
    }

    static let parcelsPerErrand = 64
    static let leavingWaitsFor: Duration = .seconds(3)

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: any Membership
    private let carriers: [CarrierRoute: any Carrier]
    private let marks: HeldMarks
    private let doorbell: Doorbell?
    private var waiting: [Errand: Task<Void, Never>] = [:]
    private var running: [Errand: Task<Void, Never>] = [:]
    private var ringing: [PeerDevice: Task<Void, Never>] = [:]
    private var tried: [Errand: Attempt] = [:]
    private var before: [LogScope: UInt64] = [:]
    private var isClosed = false
    private var watchers: [Task<Void, Never>] = []

    package init(me: PeerDevice, engine: SyncEngine, membership: any Membership, carriers: [any Carrier], doorbell: Doorbell? = nil) {
        self.me = me
        self.doorbell = doorbell
        self.engine = engine
        self.membership = membership
        self.carriers = Dictionary(carriers.map { ($0.route, $0) }, uniquingKeysWith: { first, _ in first })
        marks = HeldMarks(me: me, engine: engine, membership: membership)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(CarrierKinds.all)
        before = try await engine.positions(of: me.device)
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
        for route in carriers.keys { await offerEverything(on: route) }
    }

    package func handOver() async {
        let fresh = await unoffered()
        for errand in fresh { waiting.removeValue(forKey: errand)?.cancel() }
        let recent = running.filter { errand, _ in tried[errand].map { $0.start.duration(to: .now) < Self.leavingWaitsFor } ?? true }.values
        await withTaskGroup { group in
            for errand in fresh { group.addTask { await self.run(errand) } }
            for task in recent { group.addTask { await task.value } }
        }
        for ring in ringing.values { await ring.value }
    }

    private func unoffered() async -> Set<Errand> {
        var errands = Set<Errand>()
        for (scope, sequence) in (try? await engine.onlyHere()) ?? [:] where sequence > before[scope] ?? 0 {
            for device in await recipients(in: scope) {
                for route in carriers.keys {
                    let errand = Errand(route: route, device: device)
                    if sequence > tried[errand]?.through[scope] ?? 0 { errands.insert(errand) }
                }
            }
        }
        for errand in waiting.keys where await engine.owesReceipt(to: errand.device.device) { errands.insert(errand) }
        return errands
    }

    package func close() {
        isClosed = true
        for task in watchers + waiting.values + running.values + ringing.values { task.cancel() }
        watchers = []
        waiting = [:]
    }

    private func offer(_ scope: LogScope) async {
        for device in await recipients(in: scope) {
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
            tried[errand] = Attempt(through: (tried[errand]?.through ?? [:]).merging(draft.through.compactMapValues { $0[me.device] }, uniquingKeysWith: max), start: .now)
            let handover = await carrier.carry(draft.sealed, to: errand.device)
            guard handover != .notTaken else { return }
            await engine.taken(draft)
            if case .held(let holder) = handover {
                await marks.mark(draft, heldBy: holder)
                ring(errand.device)
            }
        }
    }

    private func ring(_ device: PeerDevice) {
        guard !isClosed, let doorbell, ringing[device] == nil else { return }
        ringing[device] = Task {
            await doorbell.ring(device)
            ringing[device] = nil
        }
    }
}
