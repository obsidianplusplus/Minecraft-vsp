import AVFAudio
import Foundation
import Observation

struct NativePack {
    let version: String
    let gameDirectory: String

    let payload: URL
    let bundle: URL
    let imageNames: [String: String]
    var isSecondary: Bool { !imageNames.isEmpty }
    var container: URL { URL.documentsDirectory.appending(path: "Instances/" + version, directoryHint: .isDirectory) }

    static func installed(in bundle: URL = Bundle.main.bundleURL) -> [Self] {
        ["26.3", "26.2"].compactMap { inspect($0, in: bundle) }
    }

    private static func inspect(_ id: String, in bundle: URL) -> Self? {
        let files = FileManager.default
        let secondary = id == "26.3"
        let payload = bundle.appending(path: secondary ? "klepton-payload-26.3" : "klepton-payload")
        var images: [String: String] = [:]
        if secondary {
            guard let data = try? Data(contentsOf: bundle.appending(path: "runtime-26.3.json")),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data),
                  decoded["libminecraft.dylib"] != nil,
                  decoded["libklsdl.dylib"] != nil,
                  Set(decoded.values).count == decoded.count,
                  decoded.allSatisfy({ safeLibrary($0.key) && safeLibrary($0.value)
                      && files.fileExists(atPath: bundle.appending(path: "Frameworks/" + $0.value).path) }) else { return nil }
            images = decoded
        }
        let library = images["libminecraft.dylib"] ?? "libminecraft.dylib"
        guard files.fileExists(atPath: bundle.appending(path: "Frameworks/" + library).path),
              files.fileExists(atPath: payload.appending(path: "baked.cp").path),
              let launch = try? String(contentsOf: payload.appending(path: "launch.txt"), encoding: .utf8) else { return nil }
        let args = launch.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        func value(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let version = value("--version"), version == id,
              let directory = value("--gameDir"), directory.hasPrefix("@ROOT@/") else { return nil }
        let relative = String(directory.dropFirst(7))
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        return Self(version: version, gameDirectory: relative, payload: payload, bundle: bundle, imageNames: images)
    }
    private static func safeLibrary(_ name: String) -> Bool {
        name.range(of: #"^[a-zA-Z0-9_+-]+\.dylib$"#, options: .regularExpression) != nil
    }

    // Select the matching downloaded Mojang client in the game's real classpath.
    // Prepare a private classpath copy to match the AOT image and preserve the original download.
    @concurrent func prepareClasspath(download: InstalledVersion?) async throws {
        let root = container.appending(path: "vivecraft")
        let source = try String(contentsOf: payload.appending(path: "baked.cp"), encoding: .utf8)
        let destination = root.appending(path: "baked.cp")
        let launch = try String(contentsOf: payload.appending(path: "launch.txt"), encoding: .utf8)
        let launchDestination = root.appending(path: "launch.txt")
        func saveIfChanged(_ value: String, to url: URL) throws {
            if (try? String(contentsOf: url, encoding: .utf8)) != value {
                try value.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        guard let download else {
            try saveIfChanged(source, to: destination)
            try saveIfChanged(launch, to: launchDestination)
            return
        }
        let data = try Data(contentsOf: download.clientURL, options: .mappedIfSafe)
        guard download.id == version else { throw LocalGameError("客户端版本与本机镜像不匹配。") }
        let entries = source.components(separatedBy: .newlines)
        let original = "inst-\(version)/vanilla/client-\(version).jar"
        guard entries.contains(original) else { throw LocalGameError("镜像的游戏类路径无效。") }
        let file = "downloaded-client-" + version + ".jar"
        let link = root.appending(path: "root/" + file)
        try PreparedClient.materialize(source: data, version: version, to: link)
        let selected = entries.map { $0 == original ? file : $0 }.joined(separator: "\n")
        try saveIfChanged(selected, to: destination)
        let selectedLaunch = launch.replacingOccurrences(of: "-Dfabric.gameJarPath=@ROOT@/" + original,
                                                          with: "-Dfabric.gameJarPath=@ROOT@/" + file)
        try saveIfChanged(selectedLaunch, to: launchDestination)
    }

    @concurrent func prepareFiles(download: InstalledVersion?, playerID: String, offline: Bool) async throws -> (libraries: URL, worldRoot: URL) {
        try KleptonPayload.materialize(from: payload, into: container)
        try await prepareClasspath(download: download)
        let libraries = try libraryRoot()
        let player = try GameDirectories.prepare(profileID: playerID, pack: self)
        if offline { try GameDirectories.configureLocalVoice(in: player) }
        return (libraries, player)
    }

    // All executable bytes stay in the signed app. LWJGL requires the original library
    // basenames, so each version sees aliases that resolve back into the same signed bundle.
    func libraryRoot() throws -> URL {
        guard isSecondary else { return bundle }
        let root = container.appending(path: "RuntimePaths", directoryHint: .isDirectory)
        let directory = root.appending(path: "Frameworks", directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var links = imageNames
        for name in ["libEGL.framework", "libGLESv2.framework"] { links[name] = name }
        for (name, embedded) in links {
            let link = directory.appending(path: name)
            let original = bundle.appending(path: "Frameworks/" + embedded)
            if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
                if destination == original.path { continue }
                try files.removeItem(at: link)
            }
            try files.createSymbolicLink(at: link, withDestinationURL: original)
        }
        return root
    }

}

struct LocalGameError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

@MainActor @Observable
final class LocalGame {
    enum Phase: Equatable { case idle, authorizing, loading, playing, restartNeeded }
    private(set) var phase: Phase = .idle
    private(set) var loadingStatus = ""
    private(set) var lastError: String?
    let packs = NativePack.installed()
    private(set) var loadedVersion: String?
    private(set) var isCheckingRuntime = false
    private var audioLibrary: URL?
    private var watchFrames: Task<Void, Never>?

    var isBusy: Bool { isCheckingRuntime || [.authorizing, .loading, .playing].contains(phase) }

    func checkRuntime(version: String) async -> String {
        let label = ["26.2", "26.3"].contains(version) ? version : "unknown"
        func finish(_ status: String, _ message: String) -> String {
            vsp_log_runtime_check(label, status)
            return message
        }
        guard phase != .restartNeeded else {
            return finish("restart-required", "请关闭并重新打开 Minecraft，再检查本机运行库。")
        }
        guard !isBusy else {
            return finish("busy", "本机引擎正在使用中，请稍后再试。")
        }
        guard let pack = packs.first(where: { $0.version == version }) else {
            return finish("pack-unavailable", "当前安装包缺少这个版本的本机运行库。")
        }
        if let loadedVersion, loadedVersion != version {
            return finish("version-switch-required", "已载入 \(loadedVersion)。请关闭并重新打开 Minecraft，再检查 \(version)。")
        }
        isCheckingRuntime = true
        defer { isCheckingRuntime = false }
        let signedName = pack.imageNames["libminecraft.dylib"] ?? "libminecraft.dylib"
        let signedImage = pack.bundle.appending(path: "Frameworks/" + signedName).resolvingSymlinksInPath()
        guard let root = try? pack.libraryRoot(),
              root.appending(path: "Frameworks/libminecraft.dylib").resolvingSymlinksInPath().path == signedImage.path else {
            return finish("path-unavailable", "无法定位已签名的本机运行库。")
        }
        vsp_log_runtime_check(label, "begin reserve_mib=4096")
        let result = await Self.probeImage(path: signedImage.path)
        if result.image_loaded != 0 { loadedVersion = version }
        let code = result.error_code
        switch result.status {
        case VSP_RUNTIME_READY:
            return finish("ready reserve_mib=4096 growth_mib=\(result.virtual_growth_mib) released_mib=\(result.virtual_release_mib)",
                          "\(version) 本机运行库检查通过，已完成 4 GiB 虚拟地址空间的预留和释放。")
        case VSP_RUNTIME_API_MISSING:
            return finish("api-missing", "\(version) 本机运行库缺少 Java 初始化接口。")
        case VSP_RUNTIME_CREATE_FAILED:
            return finish("create-failed code=\(code)", "\(version) Java 初始化失败（\(code)），未能完成 4 GiB 检查。")
        case VSP_RUNTIME_TEARDOWN_FAILED:
            phase = .restartNeeded
            return finish("teardown-failed code=\(code)", "\(version) Java 虚拟机释放失败（\(code)）。请关闭并重新打开 Minecraft。")
        default:
            return finish("open-failed", "\(version) 本机运行库加载失败。请检查应用签名和安装包。")
        }
    }

    // Graal creates and tears down the isolate on the same OS thread.
    @concurrent private static func probeImage(path: String) async -> vsp_runtime_check_result_t {
        vsp_check_runtime(path)
    }

    func play(version: String, account: AccountStore, library: VersionLibrary, destination: GameDestination,
              mode: LaunchMode = .offline) async {
        guard phase == .idle, !isCheckingRuntime else { return }
        lastError = nil
        guard let pack = packs.first(where: { $0.version == version }) else {
            lastError = "当前安装包缺少 \(version) 的 visionOS 本机游戏镜像。"
            return
        }
        if let loadedVersion, loadedVersion != version {
            lastError = "请关闭并重新打开 Minecraft 以切换本机引擎。已选版本会保留。"
            return
        }
        loadingStatus = mode == .microsoft ? "正在验证 Microsoft 游戏会话" : "正在读取离线玩家档案"
        phase = mode == .microsoft ? .authorizing : .loading
        do {
            let storageID: String
            switch mode {
            case .offline:
                await account.restore() // local Keychain read, including first launch without connectivity
                let player = account.offlineProfile
                let demo = account.offlineIsDemo
                switch destination {
                case .server: throw LocalGameError("连接服务器需要使用 Microsoft 在线模式。")
                case .world(let name) where demo && name != "Demo_World":
                    throw LocalGameError("试玩模式仅支持 Minecraft 原版试玩世界。")
                default: break
                }
                guard let id = account.storageID(for: .offline),
                      vsp_set_offline_session(player.name, player.id, demo ? 1 : 0) == 1 else {
                    throw LocalGameError("本机玩家档案无效。")
                }
                storageID = id
            case .microsoft:
                let session = try await account.launchSession()
                guard vsp_set_session(session.username, session.uuid, session.xuid,
                                      session.accessToken, session.clientID) == 1 else {
                    throw LocalGameError("登录会话格式有误，请重新登录。")
                }
                storageID = session.uuid
            }
            defer { vsp_clear_session() }
            let launchArguments = try destination.arguments()
            phase = .loading
            let downloaded: InstalledVersion?
            if library.installed.contains(where: { $0.id == version }) {
                loadingStatus = "正在校验已下载的客户端"
                downloaded = try await library.verifiedInstallation(id: version)
            } else {
                downloaded = nil
            }
            loadingStatus = "正在准备游戏资源和存档"
            let (resources, gameDir) = try await pack.prepareFiles(download: downloaded, playerID: storageID, offline: mode == .offline)
            let libraryName = pack.imageNames["libopenal.dylib"] ?? "libopenal.dylib"
            audioLibrary = pack.bundle.appending(path: "Frameworks/" + libraryName)
            setenv("KL_ANGLE_DIR", pack.bundle.appending(path: "Frameworks").path, 1)
            setenv("KL_TARGET", "vivecraft", 1)
            setenv("KL_IMMERSIVE", "0", 1)
            setenv("KL_MC_GAMEDIR", gameDir.path, 1)
            // Graal otherwise reserves 32 GiB of virtual address space for a 3 GiB heap.
            // Preserve any explicit reservation supplied by a developer.
            let reservation = "-XX:ReservedAddressSpaceSize="
            let jvmArguments = getenv("KL_MC_JVM_ARGS").map { String(cString: $0) } ?? ""
            if !jvmArguments.split(whereSeparator: \.isWhitespace).contains(where: { $0.hasPrefix(reservation) }) {
                let separator = jvmArguments.isEmpty ? "" : " "
                setenv("KL_MC_JVM_ARGS", jvmArguments + separator + reservation + "4g", 1)
            }
            if let launchArguments { setenv("KL_MC_LAUNCH_ARGV", launchArguments, 1) }
            else { unsetenv("KL_MC_LAUNCH_ARGV") }

            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .default)
            try audio.setActive(true)
            defer { try? audio.setActive(false, options: .notifyOthersOnDeactivation) }
            watchFrames = Task {
                while !Task.isCancelled {
                    if kl_app_native_windowed_ready() != 0 { phase = .playing; return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { watchFrames?.cancel(); watchFrames = nil }
            loadedVersion = version
            loadingStatus = "正在启动 Java 和 Metal 图形引擎"
            let result = await Self.runGame(resources: resources.path, container: pack.container.path)
            if let error = result.error { lastError = error }
            phase = result.restart ? .restartNeeded : .idle
        } catch {
            lastError = error.localizedDescription
            phase = .idle
        }
    }

    private struct Result: Sendable { let error: String?; let restart: Bool }

    // The game owns its rendering loop until Save and Quit. Give it a dedicated OS thread.
    private nonisolated static func runGame(resources: String, container: String) async -> Result {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let rerun = kl_app_native_runs() > 0
                var code = rerun ? kl_app_native_rerun() : kl_app_configure(resources, container)
                if code == 0 && !rerun { code = kl_app_boot() }
                if code == 0 {
                    vsp_register_angle_cache()
                    code = kl_app_lifecycle(1)
                    vsp_report_angle_cache()
                }
                let gameCode = kl_app_native_rc()
                let failed = code != 0 || gameCode != 0
                let message = failed ? "游戏已停止（\(code == 0 ? gameCode : code)）。\(String(cString: kl_app_status()))" : nil
                let restart = kl_app_native_rerun_ok() == 0
                continuation.resume(returning: Result(error: message, restart: restart))
            }
        }
    }

    func sceneChanged(active: Bool) {
        guard phase == .playing else { return }
        guard let audioLibrary else { return }
        if !active {
            if kl_app_native_windowed_cursor_mode() == 0x34003 {
                kl_app_native_windowed_key(256, 1)
                kl_app_native_windowed_key(256, 0)
            }
            kl_app_native_windowed_release_all()
        }
        if active { try? AVAudioSession.sharedInstance().setActive(true) }
        _ = mc_openal_audio_control(audioLibrary.path, Int32(active ? MC_AUDIO_RESET : MC_AUDIO_PAUSE))
    }
}

enum GameDestination {
    case title
    case world(String)
    case server(String)

    func arguments() throws -> String? {
        switch self {
        case .title: return nil
        case .world(let name):
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw LocalGameError("存档文件夹名称无效。")
            }
            return "--quickPlaySingleplayer\n" + name
        case .server(let address):
            let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let denied = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            guard !host.isEmpty, host.count <= 255, !host.hasPrefix("-"),
                  !host.contains("/"), !host.unicodeScalars.contains(where: denied.contains) else {
                throw LocalGameError("请输入 Java 版服务器地址，例如 play.example.com:25565。")
            }
            return "--quickPlayMultiplayer\n" + host
        }
    }
}

enum GameDirectories {
    /// The bundled voice mod starts capture on joining the integrated server, even when muted.
    /// Disable its local server, leaving game audio and remote-server voice settings intact.
    static func configureLocalVoice(in profile: URL) throws {
        let directory = profile.appending(path: "config/voicechat", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "voicechat-client.properties")
        let text = FileManager.default.fileExists(atPath: file.path)
            ? try String(contentsOf: file, encoding: .utf8) : ""
        let key = "run_local_server"
        let setting = key + "=false"
        var found = false
        var lines = text.components(separatedBy: "\n").map { line in
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let field = value.prefix { $0 != "=" && $0 != ":" && !$0.isWhitespace }
            guard field == key else { return line }
            found = true
            return setting
        }
        if !found {
            if lines.last == "" { lines.removeLast() }
            lines.append(contentsOf: [setting, ""])
        }
        let updated = lines.joined(separator: "\n")
        if updated != text { try updated.write(to: file, atomically: true, encoding: .utf8) }
    }

    static func directory(profileID: String, version: String) -> URL? {
        let isDemo = profileID.hasPrefix("demo-")
        let raw = isDemo ? String(profileID.dropFirst("demo-".count)) : profileID
        let normalized = raw.replacingOccurrences(of: "-", with: "").lowercased()
        guard normalized.utf8.count == 32, normalized.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ["26.2", "26.3"].contains(version) else { return nil }
        let root = isDemo ? "OfflinePlayers" : "Players"
        return URL.documentsDirectory.appending(path: "\(root)/\(normalized)/\(version)", directoryHint: .isDirectory)
    }

    static func prepare(profileID: String, pack: NativePack) throws -> URL {
        guard let profile = directory(profileID: profileID, version: pack.version) else {
            throw LocalGameError("Minecraft 玩家 UUID 无效。")
        }
        let files = FileManager.default
        let base = pack.container.appending(path: "vivecraft/root").appending(path: pack.gameDirectory)
        guard files.fileExists(atPath: base.path) else { throw LocalGameError("游戏资源初始化失败。") }
        try files.createDirectory(at: profile, withIntermediateDirectories: true)
        // Seed mutable defaults only on first use. Use relative links so app updates preserve profiles.
        for item in ["config", "options.txt", "keyboardtheme.txt", "data"] {
            let source = base.appending(path: item)
            let target = profile.appending(path: item)
            if files.fileExists(atPath: source.path), !files.fileExists(atPath: target.path) {
                try files.copyItem(at: source, to: target)
            }
        }
        for item in KleptonPayload.sharedGameDir {
            let source = base.appending(path: item)
            guard files.fileExists(atPath: source.path) else { continue }
            let target = profile.appending(path: item)
            let relative = "../../../Instances/" + pack.version + "/vivecraft/root/" + pack.gameDirectory + "/" + item
            if let old = try? files.destinationOfSymbolicLink(atPath: target.path) {
                if old == relative { continue }
                try files.removeItem(at: target)
            } else if files.fileExists(atPath: target.path) { continue }
            try files.createSymbolicLink(atPath: target.path, withDestinationPath: relative)
        }
        return profile
    }

    static func worlds(profileID: String?, version: String) -> [String] {
        guard let profileID, let directory = directory(profileID: profileID, version: version) else { return [] }
        let saves = directory.appending(path: "saves")
        let folders = (try? FileManager.default.contentsOfDirectory(at: saves, includingPropertiesForKeys: [],
                                                                      options: .skipsHiddenFiles)) ?? []
        return folders.filter { FileManager.default.fileExists(atPath: $0.appending(path: "level.dat").path) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map(\.lastPathComponent)
    }
}
