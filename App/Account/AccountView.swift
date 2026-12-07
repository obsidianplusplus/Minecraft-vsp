import AuthenticationServices
import SwiftUI

struct AccountView: View {
    let store: AccountStore
    @Environment(\.webAuthenticationSession) private var browser
    @State private var clientID = ""
    @State private var editing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("账户").font(.largeTitle.bold())
                if let player = store.profile {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(player.name, systemImage: "person.crop.circle.fill").font(.title.bold())
                        Text("Minecraft Java 版").foregroundStyle(.secondary)
                        Text(player.id).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Button("退出此设备上的账户", role: .destructive) { store.signOut() }
                } else {
                    Text("在 Microsoft 的登录页面授权，然后使用你的 Java 版玩家档案进入游戏。")
                        .foregroundStyle(.secondary)
                }

                if let code = store.challenge {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("在 Microsoft 登录页输入").font(.headline)
                        Text(code.code).font(.system(size: 38, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                        Link(destination: code.verificationURL) {
                            Label("打开 Microsoft 登录页", systemImage: "arrow.up.right.square")
                        }.buttonStyle(.borderedProminent)
                        Text(code.verificationURL.absoluteString).font(.footnote).textSelection(.enabled)
                        Text("有效期至 \(code.expiresAt, style: .time)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if store.isSigningIn {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(store.statusMessage ?? "正在登录…")
                    }
                    Button("取消登录") { store.cancel() }
                } else if store.isConfigured && store.profile == nil {
                    Button("在此设备上使用 Microsoft 登录") {
                        store.signIn { url in
                            do {
                                return try await browser.authenticate(using: url,
                                    callback: .customScheme(MicrosoftBrowserAuthorization.scheme),
                                    additionalHeaderFields: [:])
                            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                                throw AccountError.message("你已取消 Microsoft 登录。")
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("在其他设备输入代码") { store.signIn() }
                }

                if let message = store.errorMessage {
                    Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
                Divider()
                if editing || !store.isConfigured {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("启动器注册").font(.headline)
                        Text("输入此启动器的 Microsoft Entra 应用（客户端）ID。该公共客户端需支持个人账户，并获得 Minecraft Java Edition Game Service 访问权限。请注册下方回调地址；要在其他设备登录，还需在 Entra 中启用设备代码流。")
                            .font(.callout).foregroundStyle(.secondary)
                        Text(MicrosoftBrowserAuthorization.redirect).font(.footnote.monospaced()).textSelection(.enabled)
                        Link("Minecraft 游戏服务应用审核", destination: URL(string: "https://aka.ms/mce-reviewappid")!)
                            .font(.callout)
                        TextField("Microsoft 客户端 ID", text: $clientID)
                            .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("保存客户端 ID") { if store.configure(clientID: clientID) { editing = false } }
                    }
                } else if !store.isSigningIn && store.profile == nil {
                    Button("更改启动器注册") {
                        clientID = store.clientID
                        editing = true
                    }
                }
            }
            .padding(32)
            .frame(maxWidth: 740, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            await store.restore()
            clientID = store.clientID
        }
    }
}
