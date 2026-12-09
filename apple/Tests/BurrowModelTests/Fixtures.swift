import Foundation
import BurrowModel

extension Look {
    static let test = Look(scheme: "burrow-test", fields: Fields(nickname: "test.nickname", favorite: "test.favorite", formerAnimal: "test.preset", formerColor: "test.color"),
                           presets: [Preset("Moth", "🦋"), Preset("Snail", "🐌"), Preset("Crab", "🦀")],
                           backgrounds: ["#AABBCC", "#112233"], rings: ["#FF0000", "#00FF00", "#0000FF"],
                           madeUpName: { ("Quiet Moth", "Moth") })
}

extension Friends {
    convenience init(showing me: Person?) {
        self.init(look: .test, showing: me)
    }
}
