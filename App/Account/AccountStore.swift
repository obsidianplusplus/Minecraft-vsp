import Foundation
import Observation
import Security

private struct SavedAccount: Codable {
    let refreshToken: String
    let clientID: String
    let profile: MinecraftProfile
}

private enum AccountKeychain {
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Minecraft-vsp") + ".microsoft",
         kSecAttrAccount as String: "active-account"]
    }

    static func read() throws -> SavedAccount? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccountError.keychain(status) }
        return try JSONDecoder().decode(SavedAccount.self, from: data)
    }

    static func save(_ account: SavedAccount) throws {
        let data = try JSONEncoder().encode(account)
        let changes: [String: Any] = [kSecValueData as String: data,
                                      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let updated = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if updated == errSecItemNotFound {
            let inserted = SecItemAdd(query.merging(changes) { _, new in new } as CFDictionary, nil)
            guard inserted == errSecSuccess else { throw AccountError.keychain(inserted) }
        } else if updated != errSecSuccess {
            throw AccountError.keychain(updated)
        }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountError.keychain(status) }
    }
}

@MainActor
@Observable
final class AccountStore {
    private(set) var profile: MinecraftProfile?
    private var verifiedOfflineProfile: MinecraftProfile?
    @ObservationIgnored private let demoPlayer = LocalPlayer.load()
    var offlineProfile: MinecraftProfile { verifiedOfflineProfile ?? demoPlayer }
    var offlineIsDemo: Bool { verifiedOfflineProfile == nil }

    // The same verified player can resume their world online or offline.
    // Demo directories are kept outside Players, even if UUIDs ever coincide.
    func storageID(for mode: LaunchMode) -> String? {
        switch mode {
        case .microsoft: profile?.id
        case .offline: verifiedOfflineProfile?.id ?? ("demo-" + demoPlayer.id)
        }
    }
    private(set) var challenge: DeviceChallenge?
    private(set) var isSigningIn = false
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private(set) var clientID: String
    var isConfigured: Bool { UUID(uuidString: clientID) != nil }

    @ObservationIgnored private let api = MicrosoftLogin()
    @ObservationIgnored private var cachedSession: MinecraftSession?
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<MinecraftSession, Error>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var restored = false
    private static let setting = "MinecraftVSP.microsoftClientID"

    init() {
        clientID = UserDefaults.standard.string(forKey: Self.setting)
            ?? (Bundle.main.object(forInfoDictionaryKey: "MicrosoftClientID") as? String ?? "")
    }

    func restore() async {
        guard !restored else { return }
        do {
            if let account = try AccountKeychain.read(),
               !account.refreshToken.isEmpty, UUID(uuidString: account.clientID) != nil {
                // Previous versions wrote this record only after both a Java
                // entitlement and a live Java profile had been verified.
                verifiedOfflineProfile = account.profile
                if account.clientID.caseInsensitiveCompare(clientID) == .orderedSame {
                    profile = account.profile
                }
            }
            restored = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func configure(clientID rawValue: String) -> Bool {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: value) != nil else {
            errorMessage = "请填写 Microsoft Entra 应用注册中的客户端 ID（UUID）。"
            return false
        }
        guard value != clientID.lowercased() else { return true }
        guard signOut() else { return false }
        clientID = value
        UserDefaults.standard.set(value, forKey: Self.setting)
        return true
    }

    func signIn(presentBrowser: (@MainActor (URL) async throws -> URL)? = nil) {
        guard isConfigured else {
            errorMessage = "请先配置此启动器在 Microsoft 注册的客户端 ID。"
            return
        }
        cancel()
        let requestID = generation
        let clientID = self.clientID
        errorMessage = nil
        isSigningIn = true
        statusMessage = presentBrowser == nil ? "正在获取登录代码…" : "正在打开 Microsoft 登录页…"
        signInTask = Task {
            defer {
                if generation == requestID {
                    isSigningIn = false
                    challenge = nil
                    statusMessage = nil
                    signInTask = nil
                }
            }
            do {
                let token: MicrosoftLogin.MicrosoftToken
                if let presentBrowser {
                    let authorization = try MicrosoftBrowserAuthorization(clientID: clientID)
                    let callback = try await presentBrowser(authorization.url)
                    try checkOperation(requestID)
                    token = try await api.exchange(authorization, callback: callback, clientID: clientID)
                } else {
                    let code = try await api.requestDeviceCode(clientID: clientID)
                    try checkOperation(requestID)
                    challenge = code
                    statusMessage = "正在等待 Microsoft 授权…"
                    token = try await api.waitForConsent(code, clientID: clientID)
                }
                try checkOperation(requestID)
                challenge = nil
                statusMessage = "正在验证 Xbox 身份与 Java 版授权…"
                guard let refreshToken = token.refresh_token, !refreshToken.isEmpty else {
                    throw AccountError.message("Microsoft 未返回续期凭据，请重新授权。")
                }
                let session = try await api.gameSession(token, clientID: clientID)
                try checkOperation(requestID)
                let player = MinecraftProfile(id: session.uuid, name: session.username)
                try AccountKeychain.save(SavedAccount(refreshToken: refreshToken, clientID: clientID, profile: player))
                cachedSession = session
                profile = player
                verifiedOfflineProfile = player
                restored = true
            } catch {
                if generation == requestID && !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    func cancel() {
        generation = UUID()
        signInTask?.cancel()
        signInTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        isSigningIn = false
        challenge = nil
        statusMessage = nil
    }

    @discardableResult
    func signOut() -> Bool {
        cancel()
        do {
            try AccountKeychain.remove()
            cachedSession = nil
            profile = nil
            verifiedOfflineProfile = nil
            errorMessage = nil
            restored = true
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func launchSession() async throws -> MinecraftSession {
        guard !isSigningIn else { throw AccountError.message("请先完成 Microsoft 登录。") }
        if let session = cachedSession, session.expiresAt.timeIntervalSinceNow > 120 { return session }
        if let refreshTask { return try await refreshTask.value }
        guard let saved = try AccountKeychain.read(), saved.clientID.caseInsensitiveCompare(clientID) == .orderedSame else {
            throw AccountError.message("启动游戏前，请先登录拥有 Minecraft Java 版的 Microsoft 账户。")
        }
        let requestID = generation
        let task = Task<MinecraftSession, Error> {
            let token = try await api.refresh(saved.refreshToken, clientID: saved.clientID)
            try checkOperation(requestID)
            let refreshToken = token.refresh_token ?? saved.refreshToken
            if refreshToken != saved.refreshToken {
                try AccountKeychain.save(SavedAccount(refreshToken: refreshToken, clientID: saved.clientID, profile: saved.profile))
            }
            let session = try await api.gameSession(token, clientID: saved.clientID)
            try checkOperation(requestID)
            let player = MinecraftProfile(id: session.uuid, name: session.username)
            try AccountKeychain.save(SavedAccount(refreshToken: refreshToken, clientID: saved.clientID, profile: player))
            profile = player
            verifiedOfflineProfile = player
            cachedSession = session
            return session
        }
        refreshTask = task
        defer { if generation == requestID { refreshTask = nil } }
        do {
            return try await task.value
        } catch {
            if generation == requestID {
                if case AccountError.noJavaEntitlement = error {
                    _ = signOut()
                }
                errorMessage = error.localizedDescription
            }
            throw error
        }
    }

    private func checkOperation(_ requestID: UUID) throws {
        try Task.checkCancellation()
        guard requestID == generation else { throw CancellationError() }
    }
}
