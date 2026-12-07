import SwiftUI
import GameController
import UIKit

enum LauncherRoute: Equatable {
    case offline(String)
    case check(String)

    init?(_ url: URL) {
        switch url.absoluteString {
        case "minecraft-vsp://play/offline/26.2": self = .offline("26.2")
        case "minecraft-vsp://play/offline/26.3": self = .offline("26.3")
        case "minecraft-vsp://check/26.2": self = .check("26.2")
        case "minecraft-vsp://check/26.3": self = .check("26.3")
        default: return nil
        }
    }
}

struct LauncherView: View {
    let account: AccountStore
    let library: VersionLibrary
    let game: LocalGame

    @AppStorage("MinecraftVSP.LaunchMode") private var mode: LaunchMode = .offline
    @State private var tab = Section.play
    @State private var serverAddress = ""
    @State private var target = Target.title
    @State private var worlds: [String] = []
    @State private var showRequirements = false
    @State private var transferringWorld = false
    @State private var startingGame = false
    @State private var controllerName: String?
    @State private var checkingRuntime = false
    @State private var runtimeResult: String?

    @State private var padFocus: LauncherControl = .play
    @State private var showPadFocus = false
    @State private var checkFocus = 0

    private enum LauncherControl: Hashable { case version, runtime, mode, destination, play }
    private enum Section: CaseIterable { case play, library, worlds, account, controller }
    private enum Target: Hashable { case title, world(String), server }
    private var playableVersions: Set<String> { Set(game.packs.map(\.version)) }
    private var version: String {
        if let id = library.selectedID, playableVersions.contains(id) { return id }
        return game.packs.first?.version ?? "26.2"
    }
    private var ready: Bool { playableVersions.contains(version) }
    private var demo: Bool { mode == .offline && account.offlineIsDemo }
    private var playerID: String? { account.storageID(for: mode) }
    private var playerName: String {
        mode == .offline ? account.offlineProfile.name : account.profile?.name ?? "尚未登录 Microsoft"
    }
    private var selectionContext: String { [mode.rawValue, playerID ?? "", version].joined(separator: "/") }
    private var playButtonTitle: String {
        if !ready { return "查看运行条件" }
        if demo { return worlds.contains("Demo_World") ? "继续离线试玩" : "开始离线试玩" }
        if mode == .offline { return "开始离线单人游戏" }
        if account.profile != nil { return "启动在线游戏" }
        return account.isConfigured ? "登录 Microsoft" : "设置 Microsoft 登录"
    }

    var body: some View {
        Group {
            if game.phase == .playing {
                ShellWindow()
            } else {
                TabView(selection: $tab) {
                    Tab("游玩", systemImage: "play.fill", value: Section.play) {
                        playPage.disabled(transferringWorld)
                    }
                    Tab("版本库", systemImage: "square.stack.3d.up", value: Section.library) {
                        LibraryView(library: library, playableVersions: playableVersions) { id in
                            library.selectedID = id
                            tab = .play
                        }.disabled(transferringWorld)
                    }
                    Tab("存档", systemImage: "folder", value: Section.worlds) {
                        WorldsView(profileID: playerID, playerName: playerName, version: version, demoOnly: demo) { name in
                            beginPlay(version: version, mode: mode, target: .world(name))
                        } onTransferChange: { active in
                            transferringWorld = active
                            if !active { refreshWorlds() }
                        }
                    }
                    Tab("账户", systemImage: "person.crop.circle", value: Section.account) {
                        AccountView(store: account).padding(20).disabled(transferringWorld)
                    }
                    Tab("手柄", systemImage: "gamecontroller", value: Section.controller) {
                        ControllerGuide(name: controllerName)
                    }
                }
                .modifier(LauncherPadInput(active: !game.isBusy && !startingGame && !account.isSigningIn
                                           && !transferringWorld && !showRequirements, exclusive: tab == .play,
                                           perform: launcherAction))
                .disabled(game.isBusy || startingGame)
                .overlay {
                    if (game.isBusy || startingGame) && !checkingRuntime {
                        VStack(spacing: 15) {
                            ProgressView()
                            Text(game.loadingStatus.isEmpty ? "正在启动 Minecraft \(version)" : game.loadingStatus)
                        }
                        .padding(32).glassBackgroundEffect()
                    }
                }
            }
        }
        .onAppear {
            if let first = game.packs.first?.version, !playableVersions.contains(library.selectedID ?? "") { library.selectedID = first }
            updateController()
        }
        .task(id: selectionContext) { refreshWorlds() }
        .onChange(of: tab) { _, newTab in if newTab == .play { refreshWorlds() } }
        .onChange(of: game.phase) { _, phase in if phase == .idle || phase == .restartNeeded { refreshWorlds() } }
        .onOpenURL(perform: open)
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in updateController() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in updateController() }
        .sheet(isPresented: $showRequirements) { runtimeDetails }
    }

    private var playPage: some View {
        ScrollViewReader { scroll in
            ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ZStack(alignment: .bottomLeading) {
                    TerrainHeader().frame(height: 155)
                    LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .bottomLeading, endPoint: .topTrailing)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Minecraft").font(.system(size: 48, weight: .heavy, design: .rounded))
                        Text("Java Edition").font(.title3.weight(.medium))
                    }
                    .shadow(radius: 5).padding(22)
                }
                .clipShape(RoundedRectangle(cornerRadius: 22))
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("游戏版本").font(.caption).foregroundStyle(.secondary)
                        Text(version).font(.title.bold()).monospacedDigit()
                    }
                    Spacer()
                    if game.packs.count > 1 {
                        Menu("切换版本", systemImage: "square.stack.3d.up") {
                            ForEach(game.packs, id: \.version) { pack in
                                Button(pack.version) { library.selectedID = pack.version }
                            }
                        }.modifier(PadOutline(active: highlighted(.version))).id(LauncherControl.version)
                    }
                    Button("运行检查", systemImage: "stethoscope") { showRequirements = true }
                        .modifier(PadOutline(active: highlighted(.runtime))).id(LauncherControl.runtime)
                }
                Picker("游玩方式", selection: $mode) {
                    Text(account.offlineIsDemo ? "离线试玩" : "离线单人").tag(LaunchMode.offline)
                    Text("Microsoft 在线").tag(LaunchMode.microsoft)
                }.pickerStyle(.segmented)
                    .modifier(PadOutline(active: highlighted(.mode))).id(LauncherControl.mode)
                HStack {
                    Label(playerName, systemImage: "person.crop.circle")
                    Spacer()
                    Label(controllerName ?? "未连接手柄", systemImage: "gamecontroller")
                }.font(.subheadline).foregroundStyle(.secondary)
                if controllerName != nil {
                    Text("上下选择 · 左右调整 · A 执行 · LB / RB 切换栏目")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !ready {
                    Text("此安装包缺少本机游戏镜像。版本库可用于下载和校验客户端。").foregroundStyle(.secondary)
                } else if demo {
                    Text(worlds.contains("Demo_World") ? "继续原版 Java 试玩世界。游戏会保留进度和剩余试玩时间。"
                         : "无需登录。进入游戏菜单后，选择「开始试玩世界」（Play Demo World）。")
                        .foregroundStyle(.secondary)
                } else if playerID != nil {
                    HStack {
                        Text("启动位置").font(.headline)
                        Picker("启动位置", selection: $target) {
                            Text("游戏主菜单").tag(Target.title)
                            ForEach(worlds, id: \.self) { Text($0).tag(Target.world($0)) }
                            if mode == .microsoft { Text("加入服务器").tag(Target.server) }
                        }.pickerStyle(.menu)
                            .modifier(PadOutline(active: highlighted(.destination))).id(LauncherControl.destination)
                    }
                    if target == .server && mode == .microsoft {
                        TextField("Java 版服务器地址和端口", text: $serverAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    } else if target == .title {
                        Text("要新建世界，请在游戏主菜单选择「单人游戏 → 创建新的世界」。").foregroundStyle(.secondary)
                    }
                }
                if let message = game.lastError { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
                if game.phase == .restartNeeded { Text("请关闭并重新打开 Minecraft，然后再次启动游戏。") }
                Button(action: playSelection) {
                    Label(playButtonTitle, systemImage: ready ? "play.fill" : "info.circle")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.24, green: 0.55, blue: 0.29))
                .disabled(game.phase == .restartNeeded || account.isSigningIn || library.activeID == version)
                .modifier(PadOutline(active: highlighted(.play))).id(LauncherControl.play)
            }.padding(28)
            }
            .onChange(of: padFocus) { _, control in if showPadFocus { scroll.scrollTo(control) } }
        }
    }

    private var padControls: [LauncherControl] {
        var controls: [LauncherControl] = game.packs.count > 1 ? [.version] : []
        controls += [.runtime, .mode]
        if ready && !demo && playerID != nil { controls.append(.destination) }
        controls.append(.play)
        return controls
    }

    private func highlighted(_ control: LauncherControl) -> Bool {
        showPadFocus && padFocus == control
    }

    private func playSelection() {
        guard game.phase != .restartNeeded, library.activeID != version else { return }
        if !ready { showRequirements = true }
        else { beginPlay(version: version, mode: mode, target: target) }
    }

    private func launcherAction(_ action: MCPadMenuAction) {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard !windows.contains(where: { $0.rootViewController?.presentedViewController != nil }) else { return }
        if action == .previous || action == .next {
            tab = shifted(tab, in: Section.allCases, by: action == .next ? 1 : -1)
            return
        }
        if action == .back { tab = .play; padFocus = .play; showPadFocus = true; return }
        guard tab == .play else { return }
        showPadFocus = true
        if !padControls.contains(padFocus) { padFocus = .play }
        switch action {
        case .move(.up), .move(.down):
            padFocus = shifted(padFocus, in: padControls, by: action == .move(.down) ? 1 : -1)
        case .move(.left), .move(.right), .select:
            let delta = action == .move(.left) ? -1 : 1
            switch padFocus {
            case .play: if action == .select { playSelection() }
            case .runtime: if action == .select { checkFocus = game.packs.count; showRequirements = true }
            case .version: library.selectedID = shifted(version, in: game.packs.map(\.version), by: delta)
            case .mode: mode = mode == .offline ? .microsoft : .offline
            case .destination:
                let options: [Target] = [.title] + worlds.map(Target.world) + (mode == .microsoft ? [.server] : [])
                target = shifted(target, in: options, by: delta)
            }
        default: break
        }
    }

    private func shifted<T: Equatable>(_ current: T, in values: [T], by delta: Int) -> T {
        guard let index = values.firstIndex(of: current) else { return values.first ?? current }
        return values[(index + delta + values.count) % values.count]
    }

    private func open(_ url: URL) {
        guard let route = LauncherRoute(url), !game.isBusy, !startingGame, !checkingRuntime,
              !transferringWorld, !account.isSigningIn, !showRequirements else { return }
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        if windows.contains(where: { $0.rootViewController?.presentedViewController != nil }) { return }
        switch route {
        case .offline(let id):
            beginPlay(version: id, mode: .offline)
        case .check(let id):
            showRequirements = true
            checkRuntime(id)
        }
    }

    private func beginPlay(version id: String, mode requestedMode: LaunchMode, target requested: Target? = nil) {
        guard !startingGame, !game.isBusy, !checkingRuntime, !transferringWorld, !account.isSigningIn else { return }
        tab = .play
        guard playableVersions.contains(id) else {
            runtimeResult = "此安装包缺少 Java \(id) 的本机游戏镜像。"
            showRequirements = true
            return
        }
        mode = requestedMode
        library.selectedID = id
        guard game.phase == .idle, library.activeID != id else { return }
        startingGame = true
        Task {
            defer { startingGame = false }
            await account.restore()
            guard let storage = account.storageID(for: requestedMode) else { tab = .account; return }
            let names = GameDirectories.worlds(profileID: storage, version: id)
            let key = lastWorldKey(storage: storage, version: id)
            let destination: GameDestination
            if requestedMode == .offline && account.offlineIsDemo {
                destination = names.contains("Demo_World") ? .world("Demo_World") : .title
            } else {
                let preferred = UserDefaults.standard.string(forKey: key).map(Target.world) ?? .title
                switch requested ?? preferred {
                case .world(let name) where names.contains(name):
                    destination = .world(name)
                    UserDefaults.standard.set(name, forKey: key)
                case .server where requestedMode == .microsoft:
                    destination = .server(serverAddress)
                default:
                    destination = .title
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            await game.play(version: id, account: account, library: library, destination: destination, mode: requestedMode)
        }
    }

    private func lastWorldKey(storage: String, version: String) -> String {
        "MinecraftVSP.LastWorld.\(storage).\(version)"
    }

    private func refreshWorlds() {
        worlds = GameDirectories.worlds(profileID: playerID, version: version)
        if demo { worlds = worlds.filter { $0 == "Demo_World" } }
        let key = playerID.map { lastWorldKey(storage: $0, version: version) }
        if let key, let name = UserDefaults.standard.string(forKey: key), worlds.contains(name) {
            target = .world(name)
        } else { target = .title }
    }

    private var runtimeDetails: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("本机运行条件").font(.title.bold())
            Text("Java 版需要与版本匹配的 visionOS 游戏镜像、图形库和游戏资源。当前工程适配 Java 26.2 和 26.3 的预编译镜像。")
            if game.packs.isEmpty {
                Text("此安装包缺少镜像。开发者可按工程 README 的步骤生成并导入对应运行包，再构建到头显。")
            } else {
                Text("可在登录前检查原生引擎能否在当前设备上创建和释放游戏所需的虚拟地址空间。")
                HStack {
                    ForEach(Array(game.packs.enumerated()), id: \.element.version) { index, pack in
                        Button("检查 \(pack.version)") { checkRuntime(pack.version) }
                            .modifier(PadOutline(active: showPadFocus && checkFocus == index))
                    }
                }
                .disabled(checkingRuntime || game.isBusy || transferringWorld)
                if checkingRuntime {
                    ProgressView("正在初始化引擎…")
                } else if let runtimeResult {
                    Text(runtimeResult).textSelection(.enabled)
                }
            }
            Button("完成") { showRequirements = false }
                .disabled(checkingRuntime)
                .modifier(PadOutline(active: showPadFocus && checkFocus == game.packs.count))
        }.padding(32).frame(width: 560).interactiveDismissDisabled(checkingRuntime)
        .modifier(LauncherPadInput(active: !checkingRuntime, exclusive: true) { action in
            showPadFocus = true
            let choices = Array(0...game.packs.count)
            switch action {
            case .back: showRequirements = false
            case .move(let direction): checkFocus = shifted(checkFocus, in: choices, by: direction == .up || direction == .left ? -1 : 1)
            case .select:
                if checkFocus < game.packs.count { checkRuntime(game.packs[checkFocus].version) }
                else { showRequirements = false }
            default: break
            }
        })
    }

    private func checkRuntime(_ id: String) {
        guard !checkingRuntime else { return }
        checkingRuntime = true
        runtimeResult = nil
        Task {
            runtimeResult = await game.checkRuntime(version: id)
            checkingRuntime = false
        }
    }

    private func updateController() {
        let pad = GCController.controllers().first { $0.extendedGamepad != nil && $0.productCategory != GCProductCategorySpatialController }
        controllerName = pad.map { $0.vendorName ?? "游戏手柄" }
        showPadFocus = pad != nil
    }
}

private struct PadOutline: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if active {
                Capsule().strokeBorder(.white, lineWidth: 3).padding(-3)
                    .shadow(color: .black.opacity(0.8), radius: 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct ControllerGuide: View {
    let name: String?
    @AppStorage("gamepad.lookScale") private var lookScale: Double = 1
    @AppStorage("gamepad.invertY") private var invertY = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Xbox 手柄").font(.largeTitle.bold())
                Label(name ?? "等待连接", systemImage: "gamecontroller.fill").font(.title3)
                if name == nil { Text("按住手柄上的配对键，然后在 Vision Pro 的「设置 → 蓝牙」中选中手柄。").foregroundStyle(.secondary) }
                Divider()
                Text("Java 版窗口模式").font(.headline)
                LabeledContent("视角灵敏度") {
                    Slider(value: $lookScale, in: 0.25...2, step: 0.05)
                        .accessibilityLabel("视角灵敏度").frame(width: 250)
                    Text(lookScale, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 75)
                }
                Toggle("反转视角 Y 轴", isOn: $invertY)
                Grid(alignment: .leading, horizontalSpacing: 55, verticalSpacing: 12) {
                    row("启动器", "上下选择，左右调整，A 执行，LB / RB 切换栏目")
                    row("原版菜单", "左摇杆或十字键切换焦点，A 确认，B 返回")
                    row("菜单指针", "右摇杆移动圆形光标，RT 点击，LT 右键")
                    row("世界中的摇杆", "左摇杆移动，右摇杆转动视角")
                    row("A / Y", "跳跃 / 打开背包")
                    row("RT / LT", "攻击或挖掘、选择菜单项 / 使用或放置方块")
                    row("LB / RB", "上一个 / 下一个快捷栏物品")
                    row("按下左摇杆 / 右摇杆", "疾跑 / 潜行")
                    row("X", "丢弃手持物品")
                    row("B / 菜单键", "暂停或返回")
                }
            }.padding(32).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ input: String, _ action: String) -> some View {
        GridRow { Text(input).font(.body.bold()); Text(action).foregroundStyle(.secondary) }
    }
}

// Original stepped terrain artwork drawn at the window's resolution.
private struct TerrainHeader: View {
    private let sky = Color(red: 0.57, green: 0.78, blue: 0.80)
    var body: some View {
        Canvas { context, size in
            let unit = max(5, size.height / 31)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(sky))
            func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                let rect = CGRect(x: x * unit, y: y * unit, width: w * unit + 0.3, height: h * unit + 0.3)
                context.fill(Path(rect), with: .color(color))
            }
            let length = Int(ceil(size.width / unit))
            block(CGFloat(length) * 0.8, 4, 4, 4, .init(red: 1, green: 0.92, blue: 0.69))
            for (layer, color) in [Color(red: 0.36, green: 0.57, blue: 0.56),
                                     Color(red: 0.23, green: 0.44, blue: 0.39),
                                     Color(red: 0.14, green: 0.30, blue: 0.23)].enumerated() {
                for x in 0..<length {
                    let t = Double(x) + Double(layer) * 31
                    let height: Double = 13.0 + Double(layer) * 6.0
                    let wave: Double = sin(t * 0.085) * 3.0 + cos(t * 0.18) * 2.0
                    let ridge = CGFloat(floor(height + wave))
                    block(CGFloat(x), ridge, 1, 34 - ridge, color)
                    if layer == 2 && x % 19 == 1 {
                        block(CGFloat(x), ridge - 6, 1, 6, .init(red: 0.19, green: 0.23, blue: 0.14))
                        block(CGFloat(x - 2), ridge - 8, 5, 4, .init(red: 0.19, green: 0.37, blue: 0.24))
                        block(CGFloat(x - 1), ridge - 9, 3, 1, .init(red: 0.28, green: 0.46, blue: 0.28))
                    }
                }
            }
        }.accessibilityHidden(true)
    }
}
