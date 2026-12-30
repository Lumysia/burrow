import BurrowCore
import Foundation

extension FakeBurrow {
    @discardableResult
    public func receive(_ content: MessageContent, from person: PersonID, in scope: Scope? = nil, attachments: [Attachment] = []) -> Message {
        let scope = scope ?? .pair(person)
        let fromMe = person == me
        let message = Message(
            id: MessageID(scope: scope, author: .random(), sequence: 1),
            sender: person,
            sentAt: Date(),
            content: content,
            attachments: attachments,
            delivery: fromMe ? .received : nil,
            isRead: fromMe
        )
        store(message)
        hub.publish(isReadByApp(message) ? .appMessageReceived(message, isFromMe: fromMe) : .messageReceived(message, isMuted: directory.isMuted(scope), isFromMe: fromMe))
        return message
    }

    public func bell(for message: Message) -> Data? {
        let group: GroupID? = if case .group(let id) = message.id.scope { id } else { nil }
        let letter = BellLetter(group: group, author: message.id.author, sequence: message.id.sequence, time: message.sentAt.milliseconds, content: message.content, attachments: message.attachments.map(\.mediaType))
        return BellKey(of: bellSecret, for: message.sender).seal(letter)
    }

    @discardableResult
    public func requestFriendship(from profile: Profile) -> PersonID {
        let person = PersonID.random()
        directory.update(Person(id: person, profile: profile, relation: .requestReceived))
        hub.publish(.friendRequestReceived(Introduction(person: person, profile: profile)))
        return person
    }

    public func acceptOutgoingRequest(of person: PersonID) throws(BurrowError) {
        var entry = try self.person(person)
        guard entry.relation == .requestSent else { throw .notAllowed }
        entry.relation = .friend
        directory.update(entry)
        hub.publish(.friendAccepted(person))
    }

    public func setPresence(_ presence: Presence, of person: PersonID) throws(BurrowError) {
        var entry = try self.person(person)
        entry.presence = presence
        directory.update(entry)
        hub.publish(.presenceChanged(person, presence))
    }

    public func changeIdentity(of person: PersonID, conflicting: Bool = false) throws(BurrowError) {
        var entry = try self.person(person)
        let new = PersonID.random()
        entry.identity = conflicting ? .conflicting : .changed(to: new)
        directory.update(entry)
        hub.publish(conflicting ? .identityConflict(person) : .identityChanged(person))
        guard !conflicting else { return }
        for var group in directory.groups.values {
            guard let index = group.members.firstIndex(where: { $0.person == person }) else { continue }
            group.members[index] = GroupMember(person: new, role: group.members[index].role)
            group.updateManageable(by: me)
            directory.update(group)
            hub.publish(.groupChanged(group.id))
        }
    }

    @discardableResult
    public func requestDevice(named name: String) -> DeviceRequest {
        let request = DeviceRequest(name: name, via: deviceEntries.first { !$0.isThisDevice }?.id ?? thisDevice)
        devices.update(requests: devices.requests + [request])
        hub.publish(.deviceRequested(request))
        return request
    }

    public func knock(on room: RoomID, from guest: PeerDevice) async throws(BurrowError) {
        guard let room = rooms[room] else { throw .notFound }
        _ = try await room.knock(guest)
    }

    @discardableResult
    public func listPublicRoom(topics: [RoomTopic], details: Data, guests: Int = 1, guestLimit: Int? = 8) -> PublicRoom {
        let listing = PublicRoom(id: .random(), topics: topics, details: details, guests: guests, guestLimit: guestLimit, expires: Date().addingTimeInterval(600), ticket: RoomTicket(bytes: Randomness.bytes(48)))
        list(listing)
        return listing
    }

    func retire(_ ticket: RoomTicket) {
        retiredTickets.append(ticket)
    }

    public nonisolated func setFilesOnlyByRelay(_ relayOnly: Bool) {
        relayOnlyFiles.withLock { $0 = relayOnly }
    }

    public func setHistory(overall: BackfillState, gaps: [HistoryGap]) {
        historyStatus.update(overall: overall, gaps: gaps)
        hub.publish(.historyChanged)
    }

    public func backfill(_ scope: Scope, from source: PeerDevice, messages count: Int, step: Duration = .milliseconds(300)) async {
        let author = DeviceID.random()
        let oldest = messages[scope]?.first?.sentAt ?? Date()
        let range: ClosedRange<UInt64> = 1...UInt64(max(count, 1))
        setHistory(overall: historyStatus.overall, gaps: historyStatus.gaps + [HistoryGap(scope: scope, author: author, sequences: range, state: .waitingForSource)])
        try? await Task.sleep(for: step)
        for sequence in range {
            let message = Message(
                id: MessageID(scope: scope, author: author, sequence: sequence),
                sender: source.person,
                sentAt: oldest.addingTimeInterval(-Double(count - Int(sequence) + 1) * 60),
                content: .text("Earlier message \(sequence)"),
                isRead: true,
                arrival: .backfill
            )
            store(message)
            setHistory(overall: historyStatus.overall, gaps: historyStatus.gaps.map { gap in
                guard gap.author == author else { return gap }
                var fetching = gap
                fetching.state = .fetching(from: source, received: Int(sequence), total: count)
                return fetching
            })
        }
        setHistory(overall: historyStatus.overall, gaps: historyStatus.gaps.filter { $0.author != author })
    }

    @discardableResult
    public func changeMyRole(to role: GroupRole?, in id: GroupID) throws(BurrowError) {
        var group = try self.group(id)
        group.members.removeAll { $0.person == me }
        if let role { group.members.append(GroupMember(person: me, role: role)) }
        group.myRole = role
        group.updateManageable(by: me)
        directory.update(group)
        hub.publish(.groupChanged(id))
    }

    public func postMoment(_ text: String, payload: AppPayload? = nil, from person: PersonID) -> Moment {
        let moment = Moment(id: .random(), author: person, postedAt: Date(), text: text, payload: payload)
        moments[moment.id] = moment
        feed.apply(moment)
        hub.publish(.momentPosted(moment))
        return moment
    }

    @discardableResult
    public func receiveComment(_ text: String, replyTo: CommentID? = nil, on id: MomentID, from person: PersonID) throws(BurrowError) -> MomentComment {
        guard var moment = moments[id] else { throw .notFound }
        let comment = MomentComment(id: .random(), author: person, postedAt: Date(), text: text, replyTo: replyTo)
        moment.comments.append(comment)
        moments[id] = moment
        feed.apply(moment)
        hub.publish(.momentChanged(id))
        if person != me, moment.concerns(me, comment) { hub.publish(.commentReceived(comment, on: moment, isMuted: directory.isMuted(moment.chat(with: person)))) }
        return comment
    }

    @discardableResult
    public func addMe(toGroupNamed name: String, by person: PersonID) -> GroupID {
        var group = ChatGroup(id: .random(), name: name, members: [GroupMember(person: person, role: .admin), GroupMember(person: me, role: .member)], myRole: .member)
        group.updateManageable(by: me)
        directory.update(group)
        refresh(.group(group.id))
        hub.publish(.groupChanged(group.id))
        hub.publish(.addedToGroup(group.id, by: person))
        return group.id
    }

    public func share<Key, Value>(_ values: [Key: Value], in kind: LatestRecords<Key, Value>, from person: PersonID) throws {
        var entries: [Data: Data] = [:]
        for (key, value) in values { entries[try Wire.identity(key)] = try Wire.encode(value) }
        sharedRecords[kind.descriptor.name, default: [:]][person] = .latest(entries)
        for watcher in sharedWatchers[kind.descriptor.name, default: [:]].values { watcher.yield(person) }
    }

    public func share<Element>(_ elements: Set<Element>, in kind: GrowingSet<Element>, from person: PersonID) throws {
        sharedRecords[kind.descriptor.name, default: [:]][person] = .set(Set(try elements.map { try Wire.identity($0) }))
        for watcher in sharedWatchers[kind.descriptor.name, default: [:]].values { watcher.yield(person) }
    }

    public func setStatus<Value>(_ value: Value?, key: String = "", in kind: StatusKind<Value>, from peer: PeerDevice) throws {
        setStatus(try value.map { try Wire.encode($0) }, key: key, of: kind.descriptor.name, from: peer)
    }

    public func setStatus(_ value: Data?, key: String = "", of kind: KindName, from peer: PeerDevice) {
        statuses[kind, default: [:]]["\(peer.device)/\(key)"] = value.map { StatusEntry(peer: peer, key: key, value: $0, updated: Date()) }
        let entries = Array(statuses[kind, default: [:]].values)
        for watcher in statusWatchers[kind, default: [:]].values { watcher.yield(entries) }
    }
}
