import Foundation
import BurrowKit

extension Friends {
    public func loadMailboxes() async {
        guard let burrow else { return }
        mailboxes = burrow.mailboxes()
        volunteerLink = burrow.volunteering() == nil ? nil : await burrow.volunteerLink()
    }

    @discardableResult
    public func addMailbox(_ link: String) async -> Bool {
        let link = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty, let burrow = opened("addMailbox") else { return false }
        var added = false
        await work {
            try await burrow.addMailbox(link: link)
            added = true
        }
        await loadMailboxes()
        return added
    }

    public func removeMailbox(_ link: String) async {
        guard let burrow = opened("removeMailbox") else { return }
        await work { try await burrow.removeMailbox(link: link) }
        await loadMailboxes()
    }

    public func volunteerMailbox() async {
        guard let burrow = opened("volunteerMailbox") else { return }
        await work { _ = try await burrow.volunteerMailbox(limits: defaultMailboxLimits()) }
        await loadMailboxes()
    }

    public func stopVolunteering() async {
        guard let burrow = opened("stopVolunteering") else { return }
        await burrow.stopVolunteering()
        await loadMailboxes()
    }
}
