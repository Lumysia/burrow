import Foundation
import BurrowKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct OwnDevice: Equatable, Sendable, Identifiable {
    public var device: String
    public var label: String
    public var added: UInt64
    public var this: Bool
    public var keeper: Bool
    public var lastSeen: UInt64 = 0
    public var color: String?
    public var presence: Presence = .offline
    public var compat: Compat?

    public init(device: String, label: String, added: UInt64, this: Bool, keeper: Bool, lastSeen: UInt64 = 0, color: String? = nil,
                presence: Presence = .offline, compat: Compat? = nil) {
        self.device = device
        self.label = label
        self.added = added
        self.this = this
        self.keeper = keeper
        self.lastSeen = lastSeen
        self.color = color
        self.presence = presence
        self.compat = compat
    }

    init(_ info: DeviceInfo) {
        self.init(device: info.device, label: info.label, added: info.added, this: info.this, keeper: info.keeper, lastSeen: info.lastSeen,
                  color: info.color, presence: info.presence, compat: info.compat)
    }

    public var id: String { device }
}

extension Friends {
    public enum Seen: Equatable, Sendable { case now, at(Date), never }

    public static func seen(_ device: OwnDevice, now: Date = Date()) -> Seen {
        guard device.lastSeen > 0 else { return .never }
        let date = Date(timeIntervalSince1970: TimeInterval(device.lastSeen))
        return now.timeIntervalSince(date) < 60 ? .now : .at(date)
    }

    public static var deviceLabel: String {
        #if canImport(AppKit)
        Host.current().localizedName ?? "Mac"
        #elseif canImport(UIKit)
        UIDevice.current.model
        #else
        "Device"
        #endif
    }

    static let placeholderLabel = "Device"
    static let wantedLabelKey = "p2p.wantedLabel"

    public static func uniqueLabel(_ base: String, taken: [String]) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? deviceLabel : trimmed
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(base.lowercased()) else { return base }
        var n = 2
        while used.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    public func create(name: String? = nil) async {
        guard let setup else { log("friends", "create: ignored, \(phase == .ready ? "a person is already open" : "setup is not ready (\(phase))")"); return }
        await work {
            let done = try await setup.create(label: Self.deviceLabel)
            self.recoveryPhrase = done.recoveryPhrase
            self.adopt(done.burrow)
            let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let madeUp = self.look.madeUpName()
            let name = chosen.isEmpty ? madeUp.name : chosen
            let preset = chosen.isEmpty ? madeUp.preset : self.look.preset(forKey: self.me?.id ?? name)
            _ = try await done.burrow.setProfile(name: name, fields: [self.look.fields.preset: preset])
            self.refresh()
        }
    }

    public func recover(phrase: String) async {
        guard let setup else { log("friends", "recover: ignored, setup is not ready (\(phase))"); return }
        await work {
            let done = try await setup.recover(phrase: phrase, label: Self.deviceLabel)
            self.recoveryPhrase = done.recoveryPhrase
            self.adopt(done.burrow)
            if (try? done.burrow.me())?.profile == nil {
                let madeUp = self.look.madeUpName()
                _ = try await done.burrow.setProfile(name: madeUp.name, fields: [self.look.fields.preset: madeUp.preset])
                self.refresh()
            }
        }
    }

    public func linkThisDevice(name: String = "") async {
        guard let setup else { log("friends", "link this device: ignored, setup is not ready (\(phase))"); return }
        let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(chosen.isEmpty ? Self.deviceLabel : chosen, forKey: Self.wantedLabelKey)
        linking = Linking()
        await work {
            let burrow = try await setup.linkThisDevice(ui: self.linkUi)
            self.linking = nil
            self.adopt(burrow)
        }
        linking = nil
    }

    public func addDevice(code: String, label: String = "", asKeeper: Bool = false) async {
        guard let burrow = opened("addDevice") else { return }
        linking = Linking(code: code)
        await work {
            try await burrow.addDevice(code: code, label: label.isEmpty ? Self.placeholderLabel : label, asKeeper: asKeeper, ui: self.linkUi,
                                       color: self.look.ring(avoiding: self.devices.map(\.color)))
            self.justLinked = true
        }
        linking = nil
        refresh()
    }

    public func answerLink(_ same: Bool) {
        if same, linking != nil { linking?.confirmed = true }
        linkAnswer?.resume(returning: same)
        linkAnswer = nil
    }

    public func cancelLink() {
        answerLink(false)
        linking = nil
    }

    public func dismissRecoveryPhrase() { recoveryPhrase = nil }

    public func restoreRoot(phrase: String) async {
        guard let burrow = opened("restoreRoot") else { return }
        await work { try await burrow.restoreRoot(phrase: phrase) }
        refresh()
    }

    public func removeDevice(_ device: String) async {
        guard let burrow = opened("removeDevice") else { return }
        await work { try await burrow.removeDevice(device: device) }
        refresh()
    }

    public func renameDevice(_ device: String, label: String) async {
        guard let burrow = opened("renameDevice") else { return }
        await work { try await burrow.renameDevice(device: device, label: label) }
        refresh()
    }

    public func setRing(_ device: OwnDevice, color: String) async {
        guard let burrow = opened("setRing") else { return }
        await work { try burrow.setDeviceColor(device: device.device, color: color) }
        refresh()
    }

    func ringThisDevice() {
        guard let mine = devices.first(where: \.this), let burrow else { return }
        let plan = look.rings(filling: devices.map { ($0.device, $0.added, $0.color) })
            .filter { (mine.keeper || $0.key == mine.device) && !ringsAsked.contains($0.key) }
        guard !plan.isEmpty else { return }
        ringsAsked.formUnion(plan.keys)
        Task {
            for (device, ring) in plan { _ = try? burrow.setDeviceColor(device: device, color: ring) }
            self.refresh()
        }
    }

    func nameThisDevice(_ known: [(device: String, label: String, this: Bool)]) {
        guard let mine = known.first(where: \.this) else { return }
        let wanted = defaults.string(forKey: Self.wantedLabelKey)
        guard mine.label.isEmpty || mine.label == Self.placeholderLabel || wanted != nil else { return }
        let label = Self.uniqueLabel(wanted ?? Self.deviceLabel, taken: known.filter { !$0.this }.map(\.label))
        guard label != mine.label else {
            defaults.removeObject(forKey: Self.wantedLabelKey)
            return
        }
        guard let burrow, !namingThisDevice else { return }
        namingThisDevice = true
        Task {
            do {
                try await burrow.renameDevice(device: mine.device, label: label)
                self.defaults.removeObject(forKey: Self.wantedLabelKey)
                self.namingThisDevice = false
                self.refresh()
            } catch {
                self.namingThisDevice = false
                self.log("friends", "naming this device \(label): \(Self.reason(error)); trying again on the next change")
            }
        }
    }
}
