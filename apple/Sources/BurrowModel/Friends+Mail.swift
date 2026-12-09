import Foundation
import BurrowKit

extension Friends {
    public func loadMail() {
        guard let burrow else { return }
        mail = burrow.mailSettings()
        mailStatus = burrow.mailStatus()
    }

    public func setMail(_ settings: MailSettings) async {
        guard let burrow = opened("setMail") else { return }
        await work { try await burrow.setMail(settings: settings) }
        loadMail()
    }
}
