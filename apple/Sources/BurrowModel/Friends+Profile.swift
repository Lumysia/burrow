import Foundation
import BurrowKit

extension Friends {
    public func setName(_ name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let burrow = opened("setName") else { return }
        await work { _ = try await burrow.setProfile(name: String(name.prefix(32)), fields: self.ownFields(burrow)) }
        refresh()
    }

    public func setAvatar(preset: String) async {
        guard let burrow = opened("setAvatar"), look.emoji(preset) != nil else { return }
        await work {
            var fields = self.ownFields(burrow)
            fields[Look.Fields.animal] = preset
            _ = try await burrow.setProfile(name: self.name, fields: fields)
            if (try? burrow.me())?.profile?.picture != nil { _ = try await burrow.setPicture(bytes: nil) }
        }
        refresh()
    }

    public func setProfileField(_ key: String, _ value: String?) async {
        guard let burrow = opened("setProfileField") else { return }
        await work {
            var fields = self.ownFields(burrow)
            fields[key] = value
            _ = try await burrow.setProfile(name: self.name, fields: fields)
        }
        refresh()
    }

    public func setAvatarColor(_ color: String?) async {
        await setProfileField(Look.Fields.color, Look.background(color))
    }

    public var ownColor: String? { burrow.flatMap { try? $0.me() }?.profile?.fields[Look.Fields.color] }

    @discardableResult
    public func setPicture(_ data: Data) async -> Bool {
        guard let burrow = opened("setPicture"), !data.isEmpty, data.count <= Int(maxPicture()) else { return false }
        var done = false
        await work {
            _ = try await burrow.setPicture(bytes: data)
            done = true
        }
        refresh()
        return done
    }

    public func picture(of avatar: Avatar?) -> URL? {
        guard case .picture(let hash) = avatar else { return nil }
        let url = pictures.appendingPathComponent(hash + ".img")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var pictures: URL { folder.appendingPathComponent("avatars", isDirectory: true) }

    @discardableResult
    func keepPicture(_ hash: Data) async -> Bool {
        let url = pictures.appendingPathComponent(hash.hex + ".img")
        guard !FileManager.default.fileExists(atPath: url.path), let burrow,
              let bytes = try? await burrow.picture(hash: hash) else { return false }
        try? FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        guard (try? bytes.write(to: url, options: .atomic)) != nil else { return false }
        objectWillChange.send()
        return true
    }

    func moveFormerAvatarFields() async {
        guard let burrow, let profile = (try? burrow.me())?.profile else { return }
        var fields = profile.fields
        var moved = false
        for case let (former?, shared) in [(look.fields.formerAnimal, Look.Fields.animal), (look.fields.formerColor, Look.Fields.color)] {
            guard let value = fields.removeValue(forKey: former) else { continue }
            if fields[shared] == nil { fields[shared] = value }
            moved = true
        }
        guard moved else { return }
        await work { _ = try await burrow.setProfile(name: profile.name, fields: fields) }
        refresh()
    }

    private func ownFields(_ burrow: Burrow) -> [String: String] { (try? burrow.me())?.profile?.fields ?? [:] }

    public nonisolated static func bytes(hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}
