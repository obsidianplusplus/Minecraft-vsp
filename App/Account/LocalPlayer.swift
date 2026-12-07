import Foundation

enum LaunchMode: String { case offline, microsoft }

/// A stable name and UUID for the built-in Java demo. These defaults carry no
/// ownership information; only the verified Keychain record can enable offline singleplayer.
enum LocalPlayer {
    static func load(from defaults: UserDefaults = .standard) -> MinecraftProfile {
        let key = "MinecraftVSP.demo.playerUUID"
        let identifier: UUID
        if let stored = defaults.string(forKey: key), let saved = UUID(uuidString: stored) {
            identifier = saved
        } else {
            identifier = UUID()
            defaults.set(identifier.uuidString, forKey: key)
        }
        let uuid = identifier.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return MinecraftProfile(id: uuid, name: "Player_" + uuid.prefix(6))
    }
}
