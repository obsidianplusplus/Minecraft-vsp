import CryptoKit
import Foundation
import Security

struct MinecraftProfile: Codable, Sendable, Equatable {
    let id: String
    let name: String
}

struct MinecraftSession: Sendable {
    let username: String
    let uuid: String
    let accessToken: String
    let xuid: String
    let clientID: String
    let expiresAt: Date
}

struct DeviceChallenge: Sendable {
    let code: String
    let verificationURL: URL
    let expiresAt: Date
    fileprivate let deviceCode: String
    fileprivate let pollInterval: Int
}

enum AccountError: LocalizedError {
    case message(String)
    case noJavaEntitlement
    case oauth(String)
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        case .noJavaEntitlement:
            return "此账户没有有效的 Minecraft Java 版游戏授权。请确认购买记录或 PC Game Pass 订阅状态。"
        case .keychain(let status):
            return "无法访问系统钥匙串（\(status)）。请解锁设备后重试。"
        case .oauth(let code):
            switch code {
            case "authorization_declined", "access_denied":
                return "你已取消 Microsoft 授权。"
            case "expired_token", "bad_verification_code", "code_expired":
                return "登录代码已失效，请重新获取。"
            case "invalid_grant", "interaction_required":
                return "Microsoft 要求重新授权，请重新登录。"
            case "invalid_client", "unauthorized_client", "invalid_request", "invalid_scope":
                return "Microsoft 拒绝了此应用的授权请求（\(code)）。请核对客户端 ID、个人账户和公共客户端设置。"
            default:
                return "Microsoft 无法完成登录（\(code)）。"
            }
        }
    }
}

private final class AuthRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Each instance binds one browser callback and one token exchange to the initiating request.
struct MicrosoftBrowserAuthorization {
    static let scheme = "mcvspauth"
    static let redirect = "mcvspauth://oauth/callback"
    let url: URL
    let verifier: String
    let state: String

    init(clientID: String) throws {
        verifier = try Self.nonce()
        state = try Self.nonce()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var link = URLComponents(string: "https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize")!
        link.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirect),
            URLQueryItem(name: "scope", value: MicrosoftLogin.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "prompt", value: "select_account")
        ]
        guard let target = link.url else { throw URLError(.badURL) }
        url = target
    }

    func code(from callback: URL) throws -> String {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == Self.scheme, parts.host?.lowercased() == "oauth",
              parts.path == "/callback", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil else {
            throw AccountError.message("Microsoft 登录回调地址不匹配，请重新登录。")
        }
        let items = parts.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states[0].value == state else {
            throw AccountError.message("登录请求已失效，请重新登录。")
        }
        if let error = items.first(where: { $0.name == "error" }) {
            throw AccountError.oauth(error.value ?? "access_denied")
        }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes[0].value, !code.isEmpty else {
            throw AccountError.message("Microsoft 未返回有效授权码，请重试。")
        }
        return code
    }

    private static func nonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw AccountError.message("系统无法创建安全登录请求。") }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

struct MicrosoftLogin {
    private static let authority = "https://login.microsoftonline.com/consumers/oauth2/v2.0"
    private static let services = "https://api.minecraftservices.com"
    fileprivate static let scope = "XboxLive.signin offline_access"
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.httpShouldSetCookies = false
            self.session = URLSession(configuration: config, delegate: AuthRedirectPolicy(), delegateQueue: nil)
        }
    }

    struct MicrosoftToken: Decodable {
        let access_token: String
        let refresh_token: String?
    }

    private struct DeviceCode: Decodable {
        let device_code: String
        let user_code: String
        let verification_uri: URL
        let expires_in: Int
        let interval: Int?
    }

    private struct XboxToken: Decodable {
        struct Claims: Decodable {
            struct User: Decodable {
                let uhs: String
                let xid: String?
            }
            let xui: [User]
        }
        let Token: String
        let DisplayClaims: Claims
    }

    private struct GameToken: Decodable {
        let access_token: String
        let expires_in: Int
    }

    private struct Entitlements: Decodable {
        struct Item: Decodable { let name: String }
        let items: [Item]
    }

    private struct ServiceError: Decodable {
        let error: String?
        let XErr: Int64?
    }

    func requestDeviceCode(clientID: String) async throws -> DeviceChallenge {
        let reply: DeviceCode = try await request(form("devicecode?mkt=zh-CN", ["client_id": clientID, "scope": Self.scope]))
        let url = reply.verification_uri
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              ["www.microsoft.com", "microsoft.com", "microsoftonline.com", "login.microsoftonline.com", "login.live.com", "aka.ms"].contains(host),
              url.user == nil, url.password == nil, !reply.user_code.isEmpty, !reply.device_code.isEmpty,
              reply.expires_in > 0 else {
            throw AccountError.message("Microsoft 返回了无效的设备登录信息，请重试。")
        }
        return DeviceChallenge(code: reply.user_code, verificationURL: url,
                               expiresAt: Date().addingTimeInterval(Double(reply.expires_in)),
                               deviceCode: reply.device_code, pollInterval: max(1, reply.interval ?? 5))
    }

    func waitForConsent(_ challenge: DeviceChallenge, clientID: String) async throws -> MicrosoftToken {
        var interval = challenge.pollInterval
        while true {
            let remaining = challenge.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { throw AccountError.oauth("expired_token") }
            try await Task.sleep(for: .seconds(min(Double(interval), remaining)))
            guard Date() < challenge.expiresAt else { throw AccountError.oauth("expired_token") }
            do {
                return try await request(form("token", [
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    "client_id": clientID, "device_code": challenge.deviceCode
                ]))
            } catch AccountError.oauth("authorization_pending") {
                continue
            } catch AccountError.oauth("slow_down") {
                interval += 5
            } catch let error as URLError where error.code == .timedOut {
                interval = min(interval * 2, 60)
            }
        }
    }

    func exchange(_ authorization: MicrosoftBrowserAuthorization, callback: URL, clientID: String) async throws -> MicrosoftToken {
        let code = try authorization.code(from: callback)
        return try await request(form("token", [
            "grant_type": "authorization_code", "client_id": clientID, "code": code,
            "redirect_uri": MicrosoftBrowserAuthorization.redirect, "code_verifier": authorization.verifier
        ]))
    }

    func refresh(_ refreshToken: String, clientID: String) async throws -> MicrosoftToken {
        try await request(form("token", [
            "grant_type": "refresh_token", "client_id": clientID, "refresh_token": refreshToken, "scope": Self.scope
        ]))
    }

    func gameSession(_ token: MicrosoftToken, clientID: String) async throws -> MinecraftSession {
        let xbox: XboxToken = try await request(json("https://user.auth.xboxlive.com/user/authenticate", [
            "Properties": ["AuthMethod": "RPS", "SiteName": "user.auth.xboxlive.com", "RpsTicket": "d=" + token.access_token],
            "RelyingParty": "http://auth.xboxlive.com", "TokenType": "JWT"
        ]))
        let xsts: XboxToken = try await request(json("https://xsts.auth.xboxlive.com/xsts/authorize", [
            "Properties": ["SandboxId": "RETAIL", "UserTokens": [xbox.Token]],
            "RelyingParty": "rp://api.minecraftservices.com/", "TokenType": "JWT"
        ]))
        guard let user = xsts.DisplayClaims.xui.first, !user.uhs.isEmpty, !xsts.Token.isEmpty else {
            throw AccountError.message("Xbox Live 未返回玩家身份。")
        }
        let game: GameToken = try await request(json(Self.services + "/authentication/login_with_xbox", [
            "identityToken": "XBL3.0 x=\(user.uhs);\(xsts.Token)"
        ]))
        guard !game.access_token.isEmpty, game.expires_in > 0 else {
            throw AccountError.message("Minecraft 服务返回的会话已失效。")
        }
        let expires = Date().addingTimeInterval(Double(game.expires_in))
        let entitlements: Entitlements = try await request(bearer("/entitlements/mcstore", token: game.access_token))
        let javaEntitlements: Set<String> = ["product_minecraft", "game_minecraft", "product_game_pass_pc"]
        guard entitlements.items.contains(where: { javaEntitlements.contains($0.name) }) else {
            throw AccountError.noJavaEntitlement
        }
        let profile: MinecraftProfile = try await request(bearer("/minecraft/profile", token: game.access_token))
        let uuid = profile.id.replacingOccurrences(of: "-", with: "")
        guard uuid.utf8.count == 32, uuid.allSatisfy(\.isHexDigit), !profile.name.isEmpty else {
            throw AccountError.message("Minecraft 服务返回的玩家档案不完整。")
        }
        return MinecraftSession(username: profile.name, uuid: uuid, accessToken: game.access_token,
                                xuid: user.xid ?? xbox.DisplayClaims.xui.first?.xid ?? "",
                                clientID: clientID, expiresAt: expires)
    }

    private func form(_ path: String, _ values: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.authority + "/" + path)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let pairs = values.sorted(by: { $0.key < $1.key }).map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }
        request.httpBody = Data(pairs.joined(separator: "&").utf8)
        return request
    }

    private func json(_ address: String, _ body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func bearer(_ path: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.services + path)!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func request<Response: Decodable>(_ input: URLRequest) async throws -> Response {
        try Task.checkCancellation()
        var request = input
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            let details = try? JSONDecoder().decode(ServiceError.self, from: data)
            if request.url?.host == "login.microsoftonline.com", let code = details?.error { throw AccountError.oauth(code) }
            switch details?.XErr {
            case 2148916233: throw AccountError.message("请先在 xbox.com 为这个 Microsoft 账户创建 Xbox 玩家档案。")
            case 2148916235: throw AccountError.message("Xbox Live 在此账户所在区域不可用。")
            case 2148916236, 2148916237: throw AccountError.message("Xbox Live 要求完成年龄验证，请前往 xbox.com 处理。")
            case 2148916238: throw AccountError.message("此儿童账户需要监护人在 Microsoft 家庭设置中完成授权。")
            default: break
            }
            if request.url?.path == "/minecraft/profile", http.statusCode == 404 {
                throw AccountError.message("未找到 Java 版玩家档案。请先用官方启动器设置游戏名称，再重新登录。")
            }
            if request.url?.host == "api.minecraftservices.com", http.statusCode == 403 {
                throw AccountError.message("Minecraft 服务拒绝访问（403）。请核对启动器的 Java Edition Game Service API 访问权限与账户权限。")
            }
            throw AccountError.message("\(request.url?.host ?? "登录服务") 未能完成请求（HTTP \(http.statusCode)）。")
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AccountError.message("\(request.url?.host ?? "登录服务") 返回了无法识别的响应。")
        }
    }
}
