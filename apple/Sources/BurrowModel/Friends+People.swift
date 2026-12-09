import Foundation
import BurrowKit

extension Friends {
    @discardableResult
    public func sendRequest(invite link: String) async -> Bool {
        await open()
        guard let burrow else { notice = .unreachable; return false }
        guard let read = readInvite(link: link) else { notice = .notAnInvite; return false }
        guard read.person != me?.id else { notice = .ownInvite; return false }
        var sent = false
        await work {
            _ = try await burrow.request(invite: link)
            sent = true
        }
        refresh()
        return sent
    }

    public func perform(_ action: FriendAction, on friend: Person) async {
        guard let burrow = opened("perform") else { return }
        let id = friend.id
        await work {
            switch action {
            case .accept: try await burrow.accept(person: id)
            case .decline: try await burrow.decline(person: id)
            case .remove: try await burrow.remove(person: id)
            case .block: try await burrow.block(person: id)
            case .unblock: try await burrow.unblock(person: id)
            }
        }
        refresh()
    }

    public func renameFriend(_ friend: Person, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let burrow = opened("renameFriend") else { return }
        await work { try burrow.renameFriend(person: friend.id, name: String(name.prefix(32))) }
        refresh()
    }

    public func setMuted(_ muted: Bool, for friend: Person) async {
        guard let burrow = opened("setMuted") else { return }
        await work { try await burrow.mute(person: friend.id, muted: muted) }
        refresh()
    }

    public func setNickname(_ nickname: String, for friend: Person) {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        setNote(look.fields.nickname, trimmed.isEmpty || trimmed == friend.ownName ? nil : String(trimmed.prefix(64)), for: friend, "setNickname")
    }

    public func setFavorite(_ favorite: Bool, for friend: Person) {
        setNote(look.fields.favorite, favorite ? "1" : nil, for: friend, "setFavorite")
    }

    func apply(notes: [String: String], to person: inout Person) {
        person.favorite = notes[look.fields.favorite] == "1"
        person.nickname = notes[look.fields.nickname] ?? ""
    }

    private func setNote(_ key: String, _ value: String?, for friend: Person, _ action: String) {
        guard let burrow = opened(action) else { return }
        do { try burrow.setFriendNote(person: friend.id, key: key, value: value) } catch { notice = .failed(Self.reason(error)) }
        refresh()
    }

    public func setting(_ key: String) -> String? { localSettings.map { $0[key] } ?? burrow?.setting(key: key) }

    public func setSetting(_ key: String, _ value: String?) {
        guard setting(key) != value else { return }
        if localSettings != nil { localSettings?[key] = value; return }
        guard let burrow else { return }
        do { try burrow.setSetting(key: key, value: value) } catch { notice = .failed(Self.reason(error)) }
    }

    public func keepSettingsHere(_ settings: [String: String]) { localSettings = settings }

    public func settingsChangedElsewhere() { settingsSynced() }

    func settingsSynced() { for observer in settingsObservers { observer() } }
}
