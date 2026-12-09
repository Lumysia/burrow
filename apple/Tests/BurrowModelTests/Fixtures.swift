import Foundation
import BurrowModel

extension Look {
    static let test = Look(scheme: "burrow-test", fields: Fields(preset: "test.preset", color: "test.color", nickname: "test.nickname", favorite: "test.favorite"),
                           presets: [Preset("Moth", "🦋"), Preset("Snail", "🐌"), Preset("Crab", "🦀")], otherPresets: [Preset("Shell", "🐚")],
                           backgrounds: ["#AABBCC", "#112233"], rings: ["#FF0000", "#00FF00", "#0000FF"],
                           madeUpName: { ("Quiet Moth", "Moth") })
}

extension Friends {
    convenience init(showing me: Person?) {
        self.init(look: .test, showing: me)
    }
}
