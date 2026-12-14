import BurrowCore
import Foundation

package final class GroupsArea: Groups {
    let service: GroupService

    package init(service: GroupService) {
        self.service = service
    }

    package func create(name: String, members: [GroupMember]) async throws(BurrowError) -> GroupID { try await service.create(name: name, members: members) }
    package func add(_ person: PersonID, as role: GroupRole, to group: GroupID) async throws(BurrowError) { try await service.add(person, as: role, to: group) }
    package func remove(_ person: PersonID, from group: GroupID) async throws(BurrowError) { try await service.remove(person, from: group) }
    package func setRole(_ role: GroupRole, of person: PersonID, in group: GroupID) async throws(BurrowError) { try await service.setRole(role, of: person, in: group) }
    package func rename(_ group: GroupID, to name: String) async throws(BurrowError) { try await service.rename(group, to: name) }
    package func setAvatar(_ avatar: FileRef?, of group: GroupID) async throws(BurrowError) { try await service.setAvatar(avatar, of: group) }
    package func setMuted(_ muted: Bool, _ group: GroupID) async throws(BurrowError) { try await service.setMuted(muted, group) }
    package func leave(_ group: GroupID) async throws(BurrowError) { try await service.leave(group) }
}
