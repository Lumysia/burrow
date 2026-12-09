import Foundation

public struct Look: Sendable {
    public struct Preset: Equatable, Sendable {
        public let name: String
        public let emoji: String

        public init(_ name: String, _ emoji: String) {
            self.name = name
            self.emoji = emoji
        }
    }

    public struct Fields: Equatable, Sendable {
        public static let animal = "avatar.animal"
        public static let color = "avatar.color"

        public let nickname: String
        public let favorite: String
        public let formerAnimal: String?
        public let formerColor: String?

        public init(nickname: String, favorite: String, formerAnimal: String? = nil, formerColor: String? = nil) {
            self.nickname = nickname
            self.favorite = favorite
            self.formerAnimal = formerAnimal
            self.formerColor = formerColor
        }
    }

    public static let animals: [Preset] = [
        Preset("Otter", "🦦"), Preset("Panda", "🐼"), Preset("Fox", "🦊"), Preset("Koala", "🐨"), Preset("Penguin", "🐧"),
        Preset("Owl", "🦉"), Preset("Rabbit", "🐰"), Preset("Turtle", "🐢"), Preset("Squid", "🦑"), Preset("Hedgehog", "🦔"),
        Preset("Dolphin", "🐬"), Preset("Cat", "🐱"),
        Preset("Badger", "🦡"), Preset("Squirrel", "🐿️"), Preset("Mouse", "🐭"), Preset("Bear", "🐻"), Preset("Dog", "🐶"),
        Preset("Frog", "🐸"), Preset("Bee", "🐝"), Preset("Butterfly", "🦋"), Preset("Snail", "🐌"), Preset("Whale", "🐳"),
        Preset("Octopus", "🐙"), Preset("Duck", "🦆"), Preset("Chick", "🐥"), Preset("Unicorn", "🦄"), Preset("Lynx", "🐆"),
        Preset("Tiger", "🐯"), Preset("Lion", "🦁"), Preset("Monkey", "🐵"), Preset("Hamster", "🐹"), Preset("Sloth", "🦥"),
        Preset("Raccoon", "🦝"), Preset("Cow", "🐮"), Preset("Pig", "🐷"), Preset("Wolf", "🐺")
    ]

    public static let defaultAnimals = Array(animals.prefix(12))

    public static func animal(forKey id: String) -> String { defaultAnimals[Int(seed(id) % UInt64(defaultAnimals.count))].name }

    public let scheme: String
    public let fields: Fields
    public let presets: [Preset]
    public let backgrounds: [String]
    public let rings: [String]
    public let madeUpName: @Sendable () -> (name: String, preset: String)

    public init(scheme: String, fields: Fields, presets: [Preset], backgrounds: [String], rings: [String],
                madeUpName: @escaping @Sendable () -> (name: String, preset: String)) {
        self.scheme = scheme
        self.fields = fields
        self.presets = presets
        self.backgrounds = backgrounds
        self.rings = rings
        self.madeUpName = madeUpName
    }

    public var presetNames: [String] { presets.map(\.name) }

    public func emoji(_ name: String) -> String? {
        (presets + Self.animals).first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.emoji
    }

    public func emoji(of person: Person) -> String? {
        if case .preset(let name) = person.avatar { return emoji(name) }
        return emoji(Self.animal(forKey: person.id))
    }

    public func ring(avoiding used: [String?]) -> String {
        let worn = used.compactMap { $0?.uppercased() }
        return rings.enumerated().min { a, b in
            let ca = worn.filter { $0 == a.element }.count, cb = worn.filter { $0 == b.element }.count
            return ca != cb ? ca < cb : a.offset < b.offset
        }?.element ?? rings[0]
    }

    public func rings(filling devices: [(device: String, added: UInt64, color: String?)]) -> [String: String] {
        var worn = devices.map(\.color)
        var plan: [String: String] = [:]
        for device in devices.filter({ $0.color == nil }).sorted(by: { ($0.added, $0.device) < ($1.added, $1.device) }) {
            let next = ring(avoiding: worn)
            plan[device.device] = next
            worn.append(next)
        }
        return plan
    }

    public static func background(_ text: String?) -> String? {
        guard let text, text.count == 7, text.hasPrefix("#"), UInt32(text.dropFirst(), radix: 16) != nil else { return nil }
        return text.uppercased()
    }

    public static func color(forKey id: String) -> String { pastel(hue: Double((seed(id) >> 16) % 360) / 360) }

    public static func pastel(hue: Double) -> String {
        let (r, g, b) = rgb(hue: hue, saturation: 0.42, brightness: 0.86)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    static func seed(_ id: String) -> UInt64 {
        id.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    private static func rgb(hue: Double, saturation s: Double, brightness v: Double) -> (Double, Double, Double) {
        let h = hue * 6, i = floor(h), f = h - i
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch Int(i) % 6 {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }
}
