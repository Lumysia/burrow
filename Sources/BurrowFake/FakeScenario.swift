import BurrowCore
import Foundation

public struct FakeScenario: Sendable {
    public var me: PersonID
    public var profile: Profile
    public var devices: [Device]
    public var people: [Person]
    public var groups: [ChatGroup]
    public var messages: [Message]
    public var moments: [Moment]

    public init(me: PersonID, profile: Profile, devices: [Device], people: [Person] = [], groups: [ChatGroup] = [], messages: [Message] = [], moments: [Moment] = []) {
        self.me = me
        self.profile = profile
        self.devices = devices
        self.people = people
        self.groups = groups
        self.messages = messages
        self.moments = moments
    }

    public static func fresh(_ name: String, deviceName: String = "This Device") -> FakeScenario {
        FakeScenario(
            me: .random(),
            profile: Profile(name: name),
            devices: [Device(id: .random(), name: deviceName, isThisDevice: true, isKeeper: true)]
        )
    }

    public static var sample: FakeScenario {
        let now = Date()
        let me = PersonID.random()
        let mac = Device(id: .random(), name: "Studio Mac", color: "teal", isThisDevice: true, isKeeper: false, presence: .online(nil))
        let phone = Device(id: .random(), name: "Pocket Phone", color: "orange", isThisDevice: false, isKeeper: true, presence: .offline(lastSeen: now.addingTimeInterval(-300)))
        let mira = Person(id: .random(), profile: Profile(name: "Mira"), relation: .friend, presence: .online(Activity(payload: Data("Racing League".utf8))))
        let tomas = Person(id: .random(), profile: Profile(name: "Tomas"), relation: .friend, nickname: "Tom", presence: .offline(lastSeen: now.addingTimeInterval(-3_600)))
        let juno = Person(id: .random(), profile: Profile(name: "Juno"), relation: .friend, isMuted: true, presence: .online(nil))
        let kai = Person(id: .random(), profile: Profile(name: "Kai"), relation: .requestReceived)
        let sol = Person(id: .random(), profile: Profile(name: "Sol"), relation: .none)
        var night = ChatGroup(
            id: .random(),
            name: "Friday Game Night",
            members: [GroupMember(person: me, role: .admin), GroupMember(person: mira.id, role: .member), GroupMember(person: tomas.id, role: .member), GroupMember(person: sol.id, role: .reader)],
            myRole: .admin
        )
        night.updateManageable(by: me)
        func message(_ scope: Scope, from sender: PersonID, device: DeviceID, _ sequence: UInt64, minutesAgo: Double, _ text: String, read: Bool = true, receipts: MessageReceipts = MessageReceipts()) -> Message {
            Message(
                id: MessageID(scope: scope, author: device, sequence: sequence),
                sender: sender,
                sentAt: now.addingTimeInterval(-minutesAgo * 60),
                content: .text(text),
                delivery: sender == me ? .received : nil,
                receipts: receipts,
                isRead: read
            )
        }
        let miraDevice = DeviceID.random()
        let tomasDevice = DeviceID.random()
        return FakeScenario(
            me: me,
            profile: Profile(name: "Ren"),
            devices: [mac, phone],
            people: [mira, tomas, juno, kai, sol],
            groups: [night],
            messages: [
                message(.pair(mira.id), from: mira.id, device: miraDevice, 1, minutesAgo: 90, "Are you around tonight?"),
                message(.pair(mira.id), from: me, device: mac.id, 1, minutesAgo: 85, "After nine, yes.", receipts: MessageReceipts(read: [mira.id], readAt: [mira.id: now.addingTimeInterval(-80 * 60)], delivered: [mira.id])),
                message(.pair(mira.id), from: mira.id, device: miraDevice, 2, minutesAgo: 4, "Lobby is open, come in when you can.", read: false),
                message(.pair(tomas.id), from: tomas.id, device: tomasDevice, 1, minutesAgo: 600, "Sent you the save I mentioned."),
                message(.group(night.id), from: tomas.id, device: tomasDevice, 1, minutesAgo: 30, "Who's bringing the second controller?", read: false),
                message(.group(night.id), from: mira.id, device: miraDevice, 3, minutesAgo: 20, "I can.", read: false),
                message(.group(night.id), from: me, device: mac.id, 1, minutesAgo: 18, "I'll bring snacks.", receipts: MessageReceipts(
                    read: [mira.id], readAt: [mira.id: now.addingTimeInterval(-15 * 60)], delivered: [mira.id, tomas.id, sol.id], awaited: [tomas.id, sol.id]
                )),
                message(.own, from: me, device: phone.id, 1, minutesAgo: 2_000, "Ideas for the next tournament bracket"),
            ],
            moments: [
                Moment(id: .random(), author: mira.id, postedAt: now.addingTimeInterval(-7_200), text: "Finally beat the last boss.", likes: [tomas.id]),
            ]
        )
    }
}
