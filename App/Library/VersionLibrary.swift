import CryptoKit
import Foundation
import Observation

struct CatalogVersion: Decodable, Identifiable, Sendable {
    let id: String
    let type: String
    let releaseTime: String
    let url: URL
    let sha1: String

    var typeTitle: String {
        switch type {
        case "release": "正式版"
        case "snapshot": "快照"
        case "old_beta": "历史 Beta"
        case "old_alpha": "历史 Alpha"
        default: type
        }
    }
}

struct InstalledVersion: Identifiable, Sendable {
    let id: String
    let type: String
    let bytes: Int64
    let metadataURL: URL
    let clientURL: URL
}

private struct VersionManifest: Decodable {
    struct Latest: Decodable {
        let release: String
        let snapshot: String
    }

    let latest: Latest
    let versions: [CatalogVersion]
}

private struct ClientMetadata: Decodable {
    struct Downloads: Decodable {
        struct Artifact: Decodable {
            let sha1: String
            let size: Int64
            let url: URL
        }
        let client: Artifact
    }

    let id: String
    let downloads: Downloads
}

private struct VersionReceipt: Codable {
    let id: String
    let type: String
    let metadataHash: String
    let clientHash: String
    let clientSize: Int64
}

enum VersionLibraryError: LocalizedError {
    case invalidVersion
    case invalidResponse(Int)
    case invalidFile
    case verificationFailed
    case notInstalled

    var errorDescription: String? {
        switch self {
        case .invalidVersion: "版本标识或下载地址无效。"
        case .invalidResponse(let code): "Mojang 服务返回 HTTP \(code)，请稍后重试。"
        case .invalidFile: "版本文件不完整，或缺少客户端下载信息。"
        case .verificationFailed: "文件大小或 SHA-1 与发布清单不一致。请重新下载。"
        case .notInstalled: "尚未下载这个版本的客户端文件。"
        }
    }
}

private final class ClientDownloader: NSObject, URLSessionDownloadDelegate, Sendable {
    let destination: URL
    let events: AsyncThrowingStream<Int64, Error>.Continuation

    init(destination: URL, events: AsyncThrowingStream<Int64, Error>.Continuation) {
        self.destination = destination
        self.events = events
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        events.yield(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response else { throw VersionLibraryError.invalidFile }
            try VersionFiles.check(response)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch { events.finish(throwing: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { events.finish(throwing: error) } else { events.finish() }
    }
}

private struct VersionFiles: Sendable {
    let root: URL
    let session: URLSession

    var manifestURL: URL { root.appending(path: "manifest-v2.json") }
    var versionsFolder: URL { root.appending(path: "versions", directoryHint: .isDirectory) }

    static func isSafeID(_ id: String) -> Bool {
        let allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+- "
        return !id.isEmpty && !id.hasPrefix(".") && id.utf8.count <= 128 && id.allSatisfy(allowed.contains)
    }

    static func trusted(_ url: URL) -> Bool {
        let hosts = ["piston-meta.mojang.com", "piston-data.mojang.com", "launcher.mojang.com", "launchermeta.mojang.com"]
        return url.scheme == "https" && hosts.contains(url.host ?? "") && url.port == nil && url.user == nil && url.password == nil
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, let url = http.url, trusted(url) else {
            throw VersionLibraryError.invalidVersion
        }
        guard http.statusCode == 200 else { throw VersionLibraryError.invalidResponse(http.statusCode) }
    }

    func decodeCatalog(_ data: Data) throws -> VersionManifest {
        let manifest = try JSONDecoder().decode(VersionManifest.self, from: data)
        guard !manifest.versions.isEmpty, Set(manifest.versions.map(\.id)).count == manifest.versions.count,
              manifest.versions.allSatisfy({ Self.isSafeID($0.id) && Self.trusted($0.url) }) else {
            throw VersionLibraryError.invalidFile
        }
        return manifest
    }

    func fetchCatalog() async throws -> VersionManifest {
        let url = URL(string: "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        let manifest = try decodeCatalog(data)
        try createRoot()
        try data.write(to: manifestURL, options: .atomic)
        return manifest
    }

    private func createRoot() throws {
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? folder.setResourceValues(flags)
    }

    func folder(for id: String) throws -> URL {
        guard Self.isSafeID(id) else { throw VersionLibraryError.invalidVersion }
        return versionsFolder.appending(path: id, directoryHint: .isDirectory)
    }

    private func receipt(in folder: URL) throws -> VersionReceipt {
        let data = try Data(contentsOf: folder.appending(path: "receipt.json"))
        return try JSONDecoder().decode(VersionReceipt.self, from: data)
    }

    func installed() -> [InstalledVersion] {
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: versionsFolder, includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder in
            guard let receipt = try? receipt(in: folder), Self.isSafeID(receipt.id),
                  folder.lastPathComponent == receipt.id else { return nil }
            let metadata = folder.appending(path: "version.json")
            let client = folder.appending(path: "client.jar")
            guard let metaBytes = try? metadata.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  let clientBytes = try? client.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(clientBytes) == receipt.clientSize else { return nil }
            return InstalledVersion(id: receipt.id, type: receipt.type, bytes: Int64(metaBytes + clientBytes),
                                    metadataURL: metadata, clientURL: client)
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedDescending }
    }

    private static func hex(_ digest: Insecure.SHA1.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private func verifyClient(_ file: URL, hash: String, size: Int64) throws {
        let attributes = try file.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = attributes.fileSize, Int64(fileSize) == size else {
            throw VersionLibraryError.verificationFailed
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var sha = Insecure.SHA1()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
        }
        guard Self.hex(sha.finalize()) == hash else { throw VersionLibraryError.verificationFailed }
    }

    @concurrent func verify(_ id: String) async throws {
        let directory = try folder(for: id)
        let receipt = try receipt(in: directory)
        let metadata = try Data(contentsOf: directory.appending(path: "version.json"))
        guard receipt.id == id, Self.hex(Insecure.SHA1.hash(data: metadata)) == receipt.metadataHash else {
            throw VersionLibraryError.verificationFailed
        }
        try verifyClient(directory.appending(path: "client.jar"), hash: receipt.clientHash, size: receipt.clientSize)
    }

    @concurrent func install(_ version: CatalogVersion, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let destination = try folder(for: version.id)
        guard Self.trusted(version.url) else { throw VersionLibraryError.invalidVersion }
        let (metadata, metaResponse) = try await session.data(from: version.url)
        try Self.check(metaResponse)
        guard Self.hex(Insecure.SHA1.hash(data: metadata)) == version.sha1 else {
            throw VersionLibraryError.verificationFailed
        }
        let detail = try JSONDecoder().decode(ClientMetadata.self, from: metadata)
        let client = detail.downloads.client
        guard detail.id == version.id, Self.trusted(client.url), client.size > 0 else {
            throw VersionLibraryError.invalidFile
        }
        progress(0, client.size)
        let request = URLRequest(url: client.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        let manager = FileManager.default
        try createRoot()
        try manager.createDirectory(at: versionsFolder, withIntermediateDirectories: true)
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: staging) }
        let prepared = staging.appending(path: "prepared", directoryHint: .isDirectory)
        try manager.createDirectory(at: prepared, withIntermediateDirectories: false)
        let clientFile = prepared.appending(path: "client.jar")
        let (events, continuation) = AsyncThrowingStream<Int64, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let delegate = ClientDownloader(destination: clientFile, events: continuation)
        let transfer = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        continuation.onTermination = { _ in transfer.invalidateAndCancel() }
        transfer.downloadTask(with: request).resume()
        for try await received in events { progress(received, client.size) }
        try Task.checkCancellation()
        try verifyClient(clientFile, hash: client.sha1, size: client.size)
        progress(client.size, client.size)
        try metadata.write(to: prepared.appending(path: "version.json"))
        let receipt = VersionReceipt(id: version.id, type: version.type, metadataHash: version.sha1,
                                     clientHash: client.sha1, clientSize: client.size)
        try JSONEncoder().encode(receipt).write(to: prepared.appending(path: "receipt.json"))
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: prepared)
        } else {
            try manager.moveItem(at: prepared, to: destination)
        }
    }
}

@MainActor @Observable
final class VersionLibrary {
    private let files: VersionFiles
    @ObservationIgnored private var operation: Task<Void, Error>?
    private(set) var versions: [CatalogVersion] = []
    private(set) var installed: [InstalledVersion] = []
    private(set) var latestRelease = ""
    private(set) var latestSnapshot = ""
    private(set) var isRefreshing = false
    private(set) var activeID: String?
    private(set) var received: Int64 = 0
    private(set) var expected: Int64 = 0
    var errorMessage: String?
    var selectedID: String? {
        didSet {
            if let selectionKey { UserDefaults.standard.set(selectedID, forKey: selectionKey) }
        }
    }
    private let selectionKey: String?

    init(directory: URL? = nil, session: URLSession = .shared) {
        let defaultDirectory = URL.applicationSupportDirectory.appending(path: "Minecraft-vsp/VersionLibrary", directoryHint: .isDirectory)
        files = VersionFiles(root: directory ?? defaultDirectory, session: session)
        selectionKey = directory == nil ? "MinecraftVSP.Library.SelectedVersion" : nil
        if let selectionKey { selectedID = UserDefaults.standard.string(forKey: selectionKey) }
        installed = files.installed()
        if let bytes = try? Data(contentsOf: files.manifestURL), let catalog = try? files.decodeCatalog(bytes) {
            apply(catalog)
        }
    }

    private func apply(_ catalog: VersionManifest) {
        versions = catalog.versions
        latestRelease = catalog.latest.release
        latestSnapshot = catalog.latest.snapshot
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let manifest = try await files.fetchCatalog()
            apply(manifest)
        } catch {
            if !Task.isCancelled { errorMessage = "无法刷新版本清单。\(error.localizedDescription)" }
        }
    }

    func install(id: String) async {
        guard operation == nil else { return }
        guard let version = versions.first(where: { $0.id == id }) else {
            errorMessage = VersionLibraryError.invalidVersion.localizedDescription
            return
        }
        errorMessage = nil
        activeID = id
        received = 0
        expected = 0
        let task = Task { [files, weak self] in
            try await files.install(version) { [weak self] bytes, total in
                Task { @MainActor in
                    guard let self, self.activeID == id else { return }
                    self.received = max(self.received, bytes)
                    self.expected = total
                }
            }
        }
        operation = task
        defer {
            operation = nil
            activeID = nil
            installed = files.installed()
        }
        do {
            try await task.value
        } catch {
            if !task.isCancelled { errorMessage = "下载 \(id) 失败。\(error.localizedDescription)" }
        }
    }

    func cancel() { operation?.cancel() }

    func remove(id: String) {
        guard activeID != id else { return }
        do {
            let folder = try files.folder(for: id)
            try FileManager.default.removeItem(at: folder)
            installed = files.installed()
        } catch { errorMessage = "移除失败。\(error.localizedDescription)" }
    }

    func verifiedInstallation(id: String) async throws -> InstalledVersion {
        guard let entry = installed.first(where: { $0.id == id }) else { throw VersionLibraryError.notInstalled }
        try await files.verify(id)
        return entry
    }
}
