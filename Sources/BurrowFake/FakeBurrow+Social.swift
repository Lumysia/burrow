import BurrowCore
import Foundation

extension FakeBurrow: Identity {
    public func owner(of device: DeviceID) async -> PersonID? {
        deviceEntries.contains { $0.id == device } ? me : nil
    }

    public func myProfile() -> Profile {
        profile
    }

    public func updateProfile(_ profile: Profile) async throws(BurrowError) {
        self.profile = profile
        hub.publish(.profileChanged(me))
    }

    public nonisolated func addDevice(scanned code: LinkCode) -> any Linking {
        FakeLinking(showsCode: nil) { [weak self] in
            await self?.addLinkedDevice(named: "New Device")
        }
    }

    func addLinkedDevice(named name: String) -> LinkingStep {
        let device = Device(id: .random(), name: name, isThisDevice: false, isKeeper: false)
        deviceEntries.append(device)
        devices.update(deviceEntries)
        hub.publish(.devicesChanged)
        return .linked(device)
    }

    public func approve(_ request: DeviceRequest) async throws(BurrowError) {
        _ = addLinkedDevice(named: request.name)
        forget(request)
    }

    public func deny(_ request: DeviceRequest) async {
        forget(request)
    }

    private func forget(_ request: DeviceRequest) {
        devices.update(requests: devices.requests.filter { $0.id != request.id })
    }

    public func removeDevice(_ device: DeviceID) async throws(BurrowError) {
        guard let entry = deviceEntries.first(where: { $0.id == device }), !entry.isThisDevice else { throw .notAllowed }
        deviceEntries.removeAll { $0.id == device }
        devices.update(deviceEntries)
        hub.publish(.devicesChanged)
    }

    public func handOverKeeper(to device: DeviceID) async throws(BurrowError) {
        guard unsavedPhrase == nil else { throw .notAllowed }
        guard deviceEntries.contains(where: { $0.id == device }) else { throw .notFound }
        for index in deviceEntries.indices { deviceEntries[index].isKeeper = deviceEntries[index].id == device }
        devices.update(deviceEntries)
        hub.publish(.devicesChanged)
    }

    public func takeOverKeeper(with phrase: RecoveryPhrase) async throws(BurrowError) {
        try await handOverKeeper(to: thisDevice)
    }

    public func renameDevice(_ device: DeviceID, to name: String, color: String?) async throws(BurrowError) {
        guard let index = deviceEntries.firstIndex(where: { $0.id == device }) else { throw .notFound }
        deviceEntries[index].name = name
        deviceEntries[index].color = color
        devices.update(deviceEntries)
        hub.publish(.devicesChanged)
    }

    public func replaceRootKey() async throws(BurrowError) -> RecoveryPhrase {
        phrase = RecoveryPhrase(root: Randomness.bytes(RecoveryPhrase.rootByteCount))
        unsavedPhrase = phrase
        return phrase
    }

    func keep(_ phrase: RecoveryPhrase) {
        self.phrase = phrase
    }

    public func recoveryPhrase() async throws(BurrowError) -> RecoveryPhrase {
        guard deviceEntries.contains(where: { $0.id == thisDevice && $0.isKeeper }) else { throw .notAllowed }
        return phrase
    }

    public func unsavedRecoveryPhrase() async throws(BurrowError) -> RecoveryPhrase? { unsavedPhrase }

    public func confirmRecoveryPhraseSaved() async throws(BurrowError) { unsavedPhrase = nil }

    public func safetyCode(with person: PersonID) async throws(BurrowError) -> SafetyCode {
        let transcript = Data([me, person].sorted().flatMap(\.bytes))
        return SafetyCode(words: Suite.one.comparisonWords(for: transcript, count: 8), scannable: transcript)
    }

    public func confirmIdentity(of person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        entry.identity = .trusted
        directory.update(entry)
    }

    public func forgetThisDevice() async throws(BurrowError) -> Bool {
        await close()
        return true
    }
}

extension FakeBurrow: Friends {
    public func invites() async -> [Invite] {
        openInvites.filter { $0.expires > Date() && $0.usesLeft != 0 }
    }

    public func makeInvite(uses: Int?, validFor: Duration) async throws(BurrowError) -> Invite {
        let id = Randomness.bytes(16)
        let invite = Invite(
            id: id,
            link: URL(string: "https://burrow.invalid/invite#\(PersonID.random())")!,
            usesLeft: uses,
            expires: Date().addingTimeInterval(TimeInterval(validFor.components.seconds))
        )
        openInvites.append(invite)
        return invite
    }

    public func revokeInvite(_ invite: Invite) async throws(BurrowError) {
        openInvites.removeAll { $0.id == invite.id }
    }

    public func lookUp(invite link: URL) async throws(BurrowError) -> Introduction {
        Introduction(person: .random(), profile: Profile(name: "Invited Friend"))
    }

    public func lookUp(code: FriendCode) async throws(BurrowError) -> Introduction {
        guard let known = directory.people.values.first(where: { Self.friendCode(of: $0.id) == code }) else { throw .notFound }
        return Introduction(person: known.id, profile: known.profile)
    }

    public func sendRequest(to introduction: Introduction) async throws(BurrowError) {
        if let known = directory.person(introduction.person), known.relation == .blocked { throw .notAllowed }
        directory.update(Person(id: introduction.person, profile: introduction.profile, relation: .requestSent))
    }

    public func accept(_ person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        guard entry.relation == .requestReceived else { throw .notAllowed }
        entry.relation = .friend
        directory.update(entry)
        hub.publish(.friendAccepted(person))
    }

    public func decline(_ person: PersonID) async throws(BurrowError) {
        guard try self.person(person).relation == .requestReceived else { throw .notAllowed }
        directory.forget(person)
    }

    public func remove(_ person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        entry.relation = .none
        directory.update(entry)
        hub.publish(.friendRemoved(person))
    }

    public func setBlocked(_ blocked: Bool, _ person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        entry.relation = blocked ? .blocked : .none
        directory.update(entry)
    }

    public func setMuted(_ muted: Bool, _ person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        entry.isMuted = muted
        directory.update(entry)
    }

    public func setNickname(_ nickname: String?, for person: PersonID) async throws(BurrowError) {
        var entry = try self.person(person)
        entry.nickname = nickname
        directory.update(entry)
    }

    public func setFindableByFriendCode(_ findable: Bool) async throws(BurrowError) {
        findableByFriendCode = findable
    }

    public nonisolated static func friendCode(of person: PersonID) -> FriendCode {
        FriendCode(person: person, salt: Data(person.bytes.prefix(FriendCode.saltBytes)))
    }

    public func friendCode() async throws(BurrowError) -> FriendCode {
        FriendCode(person: me, salt: friendCodeSalt)
    }

    public func resetFriendCode() async throws(BurrowError) -> FriendCode {
        friendCodeSalt = Randomness.bytes(FriendCode.saltBytes)
        return try await friendCode()
    }
}

extension FakeBurrow: Groups {
    public func create(name: String, members: [GroupMember]) async throws(BurrowError) -> GroupID {
        guard members.count < Limits.groupMembers else { throw .tooLarge(limit: Limits.groupMembers) }
        for member in members where !isFriend(member.person) { throw .notAllowed }
        var group = ChatGroup(id: .random(), name: name, members: [GroupMember(person: me, role: .admin)] + members, myRole: .admin)
        group.updateManageable(by: me)
        directory.update(group)
        refresh(.group(group.id))
        hub.publish(.groupChanged(group.id))
        return group.id
    }

    public func add(_ person: PersonID, as role: GroupRole, to group: GroupID) async throws(BurrowError) {
        guard isFriend(person) else { throw .notAllowed }
        try changeGroup(group, needs: role <= .member ? .inviter : .admin) { group throws(BurrowError) in
            guard !group.members.contains(where: { $0.person == person }) else { throw .notAllowed }
            guard group.members.count < Limits.groupMembers else { throw .tooLarge(limit: Limits.groupMembers) }
            group.members.append(GroupMember(person: person, role: role))
        }
    }

    public func remove(_ person: PersonID, from group: GroupID) async throws(BurrowError) {
        try changeGroup(group, needs: .admin) { group throws(BurrowError) in
            guard group.manageable.contains(person) else { throw .notAllowed }
            group.members.removeAll { $0.person == person }
        }
    }

    public func setRole(_ role: GroupRole, of person: PersonID, in group: GroupID) async throws(BurrowError) {
        try changeGroup(group, needs: .admin) { group throws(BurrowError) in
            guard group.manageable.contains(person), let index = group.members.firstIndex(where: { $0.person == person }) else { throw .notAllowed }
            group.members[index].role = role
        }
    }

    public func rename(_ group: GroupID, to name: String) async throws(BurrowError) {
        try changeGroup(group, needs: .admin) { $0.name = name }
    }

    public func setAvatar(_ avatar: FileRef?, of group: GroupID) async throws(BurrowError) {
        try changeGroup(group, needs: .admin) { $0.avatar = avatar }
    }

    public func setMuted(_ muted: Bool, _ group: GroupID) async throws(BurrowError) {
        var entry = try self.group(group)
        entry.isMuted = muted
        directory.update(entry)
    }

    public func leave(_ group: GroupID) async throws(BurrowError) {
        var entry = try self.group(group)
        entry.members.removeAll { $0.person == me }
        entry.myRole = nil
        entry.updateManageable(by: me)
        directory.update(entry)
        hub.publish(.groupChanged(group))
    }

    func isFriend(_ person: PersonID) -> Bool {
        directory.person(person)?.relation == .friend
    }

    private func changeGroup(_ id: GroupID, needs role: GroupRole, _ update: (inout ChatGroup) throws(BurrowError) -> Void) throws(BurrowError) {
        var group = try self.group(id)
        guard let mine = group.myRole, mine >= role else { throw .notAllowed }
        try update(&group)
        group.updateManageable(by: me)
        directory.update(group)
        hub.publish(.groupChanged(id))
    }
}

extension ChatGroup {
    mutating func updateManageable(by me: PersonID) {
        manageable = myRole == .admin ? Set(members.map(\.person)).subtracting([me]) : []
    }
}
