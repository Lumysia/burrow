import Foundation
import BurrowKit

@MainActor public final class Relays: ObservableObject {
    public enum Kind: String, CaseIterable, Sendable { case relay, board, pkarr }

    @Published public private(set) var saved: Saved

    public struct Saved: Codable, Equatable, Sendable {
        public var relays: [String]?
        public var boards: [String]?
        public var pkarr: [String]?

        public init(relays: [String]? = nil, boards: [String]? = nil, pkarr: [String]? = nil) {
            self.relays = relays
            self.boards = boards
            self.pkarr = pkarr
        }
    }

    private let file: URL
    private let defaultLists: [Kind: [String]]

    public init(file: URL, defaults: [Kind: [String]]? = nil) {
        self.file = file
        defaultLists = defaults ?? [.relay: BurrowKit.defaultRelays(), .board: BurrowKit.defaultBoards(), .pkarr: BurrowKit.defaultPkarrRelays()]
        saved = Self.read(file)
    }

    public func defaults(_ kind: Kind) -> [String] { defaultLists[kind] ?? [] }

    public func list(_ kind: Kind) -> [String] { chosen(kind) ?? defaults(kind) }

    public func isDefault(_ url: String, _ kind: Kind) -> Bool {
        defaults(kind).contains { Self.same($0, url) }
    }

    public func usesDefaults(_ kind: Kind) -> Bool { chosen(kind) == nil }

    public var network: BurrowNetwork { BurrowNetwork(relays: saved.relays, nostr: saved.boards, pkarr: saved.pkarr) }

    public static func address(_ text: String, _ kind: Kind) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              scheme == (kind == .board ? "wss" : "https") else { return nil }
        return trimmed
    }

    public func canRemove(_ kind: Kind) -> Bool { kind != .relay || list(.relay).count > 1 }

    public func contains(_ url: String, _ kind: Kind) -> Bool { list(kind).contains { Self.same($0, url) } }

    public func set(_ list: [String], _ kind: Kind) {
        let same = list.count == defaults(kind).count && zip(list, defaults(kind)).allSatisfy { Self.same($0, $1) }
        let value = same ? nil : list
        switch kind {
        case .relay: saved.relays = value
        case .board: saved.boards = value
        case .pkarr: saved.pkarr = value
        }
        write()
    }

    private func chosen(_ kind: Kind) -> [String]? {
        switch kind {
        case .relay: saved.relays
        case .board: saved.boards
        case .pkarr: saved.pkarr
        }
    }

    private func write() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if saved == Saved() {
            try? FileManager.default.removeItem(at: file)
        } else if let data = try? encoder.encode(saved) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func read(_ file: URL) -> Saved {
        guard let data = try? Data(contentsOf: file), let found = try? JSONDecoder().decode(Saved.self, from: data) else { return Saved() }
        func valid(_ list: [String]?, _ kind: Kind) -> [String]? {
            list.flatMap { list in list.allSatisfy { address($0, kind) != nil } ? list : nil }
        }
        return Saved(relays: valid(found.relays, .relay), boards: valid(found.boards, .board), pkarr: valid(found.pkarr, .pkarr))
    }

    public static func same(_ a: String, _ b: String) -> Bool { key(a) == key(b) }

    private static func key(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}
