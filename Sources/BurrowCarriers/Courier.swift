import BurrowCore
import BurrowSync
import Foundation

package actor Courier {
    private struct Errand: Hashable {
        let route: CarrierRoute
        let device: PeerDevice
    }

    static let parcelsPerErrand = 64

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: any Membership
    private let carriers: [CarrierRoute: any Carrier]
    private let marks: HeldMarks
    private let doorbell: Doorbell?
    private var waiting: [Errand: Task<Void, Never>] = [:]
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
        for route in carriers.keys { await offerEverything(on: route) }
    }

    package func catchUp() async {
        let start = ContinuousClock.now
        await withTaskGroup { group in
            for carrier in carriers.values { group.addTask { await carrier.collect() } }
        }
        Trace(.delivery).note("carriers collected: \(carriers.count) carriers in \(start.millisecondsSince) ms")
    }

    package func close() {
        for task in watchers + waiting.values { task.cancel() }
        watchers = []
        waiting = [:]
    }

    private func offer(_ scope: LogScope) async {
        for device in await recipients(in: scope) {
            for route in carriers.keys { schedule(Errand(route: route, device: device)) }
        }
    }

    private func offerEverything(on route: CarrierRoute) async {
        var devices = Set<PeerDevice>()
        for scope in await membership.scopes() { devices.formUnion(await recipients(in: scope)) }
        for device in devices { schedule(Errand(route: route, device: device)) }
    }

    private func recipients(in scope: LogScope) async -> [PeerDevice] {
        await membership.devices(in: scope).filter { $0.isActive && $0.peer != me }.map(\.peer)
    }

    private func schedule(_ errand: Errand) {
        guard let carrier = carriers[errand.route], waiting[errand] == nil else { return }
        waiting[errand] = Task { [weak self] in
            try? await Task.sleep(for: carrier.delay)
            guard !Task.isCancelled else { return }
            await self?.run(errand, on: carrier)
        }
    }

    private func run(_ errand: Errand, on carrier: any Carrier) async {
        waiting[errand] = nil
        for _ in 0..<Self.parcelsPerErrand {
            guard let draft = try? await engine.draft(for: errand.device, route: errand.route) else { return }
            let handover = await carrier.carry(draft.sealed, to: errand.device)
            guard handover != .notTaken else { return }
            await engine.taken(draft)
            if case .held(let holder) = handover {
                await marks.mark(draft, heldBy: holder)
                await doorbell?.ring(errand.device)
            }
        }
    }
}
