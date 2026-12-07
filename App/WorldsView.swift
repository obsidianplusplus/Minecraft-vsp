import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum WorldTransferError: LocalizedError {
    case invalidWorld, unsafeEntry, invalidDestination, invalidName, accessChanged

    var errorDescription: String? {
        switch self {
        case .invalidWorld: "请选择一个根目录包含 Java 版 level.dat 的世界文件夹。"
        case .unsafeEntry: "世界文件夹中含有链接或特殊文件。请使用仅包含普通文件和文件夹的存档副本。"
        case .invalidDestination: "请选择世界文件夹以外的位置保存备份。"
        case .invalidName: "无法使用这个世界文件夹名称，请重命名后重试。"
        case .accessChanged: "当前玩家或版本发生了变化，请重新选择文件夹。"
        }
    }
}

enum WorldFolderTransfer {
    /// Copy the complete save without following links. Publish it in a single exclusive rename
    /// on the destination volume, so partial files and duplicate names cannot replace a world.
    @concurrent static func copyWorld(from source: URL, into parent: URL, selectedURL: URL) async throws -> URL {
        let scoped = selectedURL.startAccessingSecurityScopedResource()
        defer { if scoped { selectedURL.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let manager = FileManager.default
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges,
                               writingItemAt: parent, options: .forMerging, error: &coordinationError) { from, to in
            result = Result {
                let name = from.lastPathComponent
                guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"),
                      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw WorldTransferError.invalidName
                }
                try validate(from)
                var relationship = FileManager.URLRelationship.other
                try manager.getRelationship(&relationship, ofDirectoryAt: from.resolvingSymlinksInPath(),
                                            toItemAt: to.resolvingSymlinksInPath())
                guard relationship == .other else { throw WorldTransferError.invalidDestination }

                let temporary = to.appending(path: ".world-copy-" + UUID().uuidString, directoryHint: .isDirectory)
                try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
                defer { try? manager.removeItem(at: temporary) }
                let prepared = temporary.appending(path: "world", directoryHint: .isDirectory)
                try manager.copyItem(at: from, to: prepared)
                try validate(prepared)
                var number = 1
                while true {
                    try Task.checkCancellation()
                    let suffix = number == 1 ? "" : " (\(number))"
                    var stem = name
                    while stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
                    let destination = to.appending(path: stem + suffix, directoryHint: .isDirectory)
                    let status = renameatx_np(AT_FDCWD, prepared.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL))
                    if status == 0 { return destination }
                    let code = errno
                    if code == EEXIST || code == ENOTEMPTY { number += 1; continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private static func validate(_ directory: URL) throws {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let root = try directory.resourceValues(forKeys: keys)
        guard root.isSymbolicLink != true, root.isDirectory == true else { throw WorldTransferError.invalidWorld }
        let level = directory.appending(path: "level.dat")
        guard let info = try? level.resourceValues(forKeys: keys), info.isRegularFile == true,
              info.isSymbolicLink != true else { throw WorldTransferError.invalidWorld }
        let stream = try FileHandle(forReadingFrom: level)
        defer { try? stream.close() }
        // Java Edition stores level.dat as gzip-compressed NBT.
        guard try stream.read(upToCount: 3) == Data([0x1f, 0x8b, 0x08]) else { throw WorldTransferError.invalidWorld }

        var readError: Error?
        guard let items = manager.enumerator(at: directory, includingPropertiesForKeys: Array(keys), options: [],
                                              errorHandler: { _, error in readError = error; return false }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        for case let item as URL in items {
            try Task.checkCancellation()
            let value = try item.resourceValues(forKeys: keys)
            guard value.isSymbolicLink != true, value.isDirectory == true || value.isRegularFile == true else {
                throw WorldTransferError.unsafeEntry
            }
        }
        if let readError { throw readError }
    }
}

struct WorldsView: View {
    let profileID: String?
    let playerName: String
    let version: String
    let demoOnly: Bool
    let onPlay: (String) -> Void
    let onTransferChange: (Bool) -> Void

    @State private var names: [String] = []
    @State private var isPicking = false
    @State private var pickerDirectory: URL?
    @State private var sourceName: String?
    @State private var busy = false
    @State private var status: String?
    @State private var isError = false

    private var saves: URL? {
        guard let profileID, let profile = GameDirectories.directory(profileID: profileID, version: version) else { return nil }
        // Rebase on the resolved documents directory to allow the system's container alias
        // while rejecting user-created links from this player's saves to another location.
        let documents = URL.documentsDirectory.standardizedFileURL
        let relative = profile.standardizedFileURL.pathComponents.dropFirst(documents.pathComponents.count)
        let expected = relative.reduce(documents.resolvingSymlinksInPath()) { $0.appending(path: $1) }.appending(path: "saves")
        let folder = profile.appending(path: "saves", directoryHint: .isDirectory)
        return folder.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path ? folder : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("我的世界存档").font(.largeTitle.bold())
                    Text("\(playerName) · Java \(version)").foregroundStyle(.secondary)
                }
                Spacer()
                if saves != nil && !demoOnly {
                    Button("导入世界文件夹", systemImage: "folder.badge.plus") { pickFolder(for: nil) }
                        .disabled(busy)
                }
            }
            if busy {
                ProgressView(sourceName == nil ? "正在导入世界…" : "正在备份世界…")
            } else if let status {
                Label(status, systemImage: isError ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.callout)
            }
            if profileID == nil {
                ContentUnavailableView("登录后管理个人存档", systemImage: "person.crop.circle",
                                       description: Text("在「账户」中登录拥有 Java 版的 Microsoft 账户。"))
            } else if saves == nil {
                ContentUnavailableView("当前版本没有本机存档目录", systemImage: "folder",
                                       description: Text("请选择启动器支持的本机 Java 版本。"))
            } else if names.isEmpty {
                ContentUnavailableView(demoOnly ? "还没有试玩世界" : "还没有世界", systemImage: "globe",
                                       description: Text(demoOnly ? "在「游玩」中开始离线试玩，然后在游戏菜单中选择 Play Demo World。"
                                                         : "可以在游戏中创建世界，也可以导入包含 level.dat 的 Java 世界文件夹。"))
            } else {
                Text(demoOnly ? "试玩世界保留原版试玩进度。备份时请选择目标文件夹。"
                              : "备份时请选择目标文件夹。导入或备份遇到同名世界时，会保留两个副本。")
                    .font(.callout).foregroundStyle(.secondary)
                List(names, id: \.self) { name in
                    HStack {
                        Label(name, systemImage: "globe.europe.africa")
                        Spacer()
                        Button("进入世界", systemImage: "play.fill") { onPlay(name) }
                            .accessibilityLabel("进入 \(name)")
                        Button("备份到文件", systemImage: "square.and.arrow.up") { pickFolder(for: name) }
                            .accessibilityLabel("备份 \(name)")
                    }
                }.disabled(busy)
            }
        }
        .padding(28)
        .task(id: saves) { reload(); status = nil }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            do {
                guard let selected = try result.get().first else { onTransferChange(false); return }
                guard let directory = pickerDirectory, directory == saves else { throw WorldTransferError.accessChanged }
                let world = sourceName
                let source = world.map { directory.appending(path: $0, directoryHint: .isDirectory) } ?? selected
                let parent = world == nil ? directory : selected
                busy = true
                status = nil
                Task {
                    defer { busy = false; onTransferChange(false); reload() }
                    do {
                        guard saves == directory else { throw WorldTransferError.accessChanged }
                        let copied = try await WorldFolderTransfer.copyWorld(from: source, into: parent, selectedURL: selected)
                        status = (world == nil ? "已导入 " : "已备份 ") + copied.lastPathComponent
                        isError = false
                    } catch { report(error) }
                }
            } catch {
                onTransferChange(false)
                if (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    report(error)
                }
            }
        } onCancellation: {
            onTransferChange(false)
        }
    }

    private func pickFolder(for name: String?) {
        guard let saves else { return }
        pickerDirectory = saves
        sourceName = name
        onTransferChange(true)
        isPicking = true
    }
    private func reload() {
        names = saves == nil ? [] : GameDirectories.worlds(profileID: profileID, version: version)
        if demoOnly { names = names.filter { $0 == "Demo_World" } }
    }
    private func report(_ error: Error) { isError = true; status = error.localizedDescription }
}
