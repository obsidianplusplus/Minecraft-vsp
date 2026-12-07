import SwiftUI

@main
struct MinecraftApp: App {
    @State private var account = AccountStore()
    @State private var library = VersionLibrary()
    @State private var game = LocalGame()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LauncherView(account: account, library: library, game: game)
                .task { await account.restore() }
        }
        .defaultSize(width: 1100, height: 720)
        .onChange(of: scenePhase) { _, phase in game.sceneChanged(active: phase == .active) }
    }
}
