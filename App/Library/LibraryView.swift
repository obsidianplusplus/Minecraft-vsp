import SwiftUI

struct LibraryView: View {
    @Bindable var library: VersionLibrary
    let playableVersions: Set<String>
    let onSelect: (String) -> Void

    @State private var filter: Filter = .release
    @State private var query = ""
    @State private var removalID: String?
    @State private var detail: CatalogVersion?
    @State private var verifiedID: String?
    @State private var verifyingID: String?

    private enum Filter: String, CaseIterable {
        case release = "正式版"
        case snapshot = "快照"
        case historical = "历史版本"
        case downloaded = "已下载"
    }

    private var filteredVersions: [CatalogVersion] {
        let installedIDs = Set(library.installed.map(\.id))
        return library.versions.filter { version in
            let matchesType: Bool = switch filter {
            case .release: version.type == "release"
            case .snapshot: version.type == "snapshot"
            case .historical: version.type == "old_alpha" || version.type == "old_beta"
            case .downloaded: installedIDs.contains(version.id)
            }
            return matchesType && (query.isEmpty || version.id.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces)))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("版本库").font(.largeTitle.bold())
                    Text(playableVersions.isEmpty ? "此安装包仅支持管理客户端下载。" :
                         "本机可启动 " + playableVersions.sorted().joined(separator: "、") + "。其他版本可下载和校验。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await library.refresh() }
                } label: {
                    if library.isRefreshing { ProgressView().controlSize(.small) }
                    else { Label("刷新", systemImage: "arrow.clockwise") }
                }
                .disabled(library.isRefreshing)
                .accessibilityLabel("刷新版本清单")
            }
            Picker("版本类型", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            TextField("搜索版本号", text: $query).textFieldStyle(.roundedBorder)
            if let error = library.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text(error).font(.callout)
                    Spacer()
                    Button("关闭") { library.errorMessage = nil }
                }
                .accessibilityElement(children: .contain)
            }
            if let active = library.activeID {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("正在下载 \(active)").font(.headline)
                        if library.expected > 0 {
                            ProgressView(value: Double(library.received), total: Double(library.expected))
                            Text("\(library.received.formatted(.byteCount(style: .file))) / \(library.expected.formatted(.byteCount(style: .file)))")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        } else { ProgressView() }
                    }
                    Button("取消下载") { library.cancel() }
                }
            }
            let rows = filteredVersions
            if !rows.isEmpty {
                List(rows) { version in
                    HStack(spacing: 16) {
                        Image(systemName: library.installed.contains(where: { $0.id == version.id }) ? "checkmark.circle.fill" : "shippingbox")
                            .imageScale(.large).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(version.id).font(.headline)
                            Text("\(version.typeTitle) · \(version.releaseTime.prefix(10))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if playableVersions.contains(version.id) {
                            Button {
                                onSelect(version.id)
                            } label: {
                                if library.selectedID == version.id { Label("已选用", systemImage: "checkmark") }
                                else { Text("选用") }
                            }
                        }
                        Button { detail = version } label: { Image(systemName: "ellipsis.circle") }
                            .accessibilityLabel("\(version.id) 文件选项")
                        if !library.installed.contains(where: { $0.id == version.id }) {
                            Button {
                                Task { await library.install(id: version.id) }
                            } label: { Image(systemName: "arrow.down.circle") }
                            .disabled(library.activeID != nil)
                            .accessibilityLabel("下载 \(version.id)")
                        }
                    }
                }
            } else if library.isRefreshing {
                Spacer()
                ProgressView("正在获取版本清单…").frame(maxWidth: .infinity)
                Spacer()
            } else {
                ContentUnavailableView(filter == .downloaded && query.isEmpty ? "还没有下载的客户端" : "没有匹配的版本",
                                       systemImage: filter == .downloaded ? "tray" : "magnifyingglass")
            }
        }
        .padding(26)
        .task {
            if library.versions.isEmpty { await library.refresh() }
        }
        .sheet(item: $detail) { version in
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(version.id).font(.largeTitle.bold())
                    Spacer()
                    Button { detail = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
                Text("\(version.typeTitle) · \(version.releaseTime.prefix(10))")
                if let installed = library.installed.first(where: { $0.id == version.id }) {
                    LabeledContent("客户端与版本描述", value: installed.bytes.formatted(.byteCount(style: .file)))
                    if verifiedID == version.id { Label("文件校验通过", systemImage: "checkmark.seal") }
                    HStack {
                        Button(verifyingID == version.id ? "正在校验…" : "校验文件") {
                            Task {
                                verifyingID = version.id
                                defer { verifyingID = nil }
                                do {
                                    _ = try await library.verifiedInstallation(id: version.id)
                                    verifiedID = version.id
                                } catch {
                                    verifiedID = nil
                                    library.errorMessage = error.localizedDescription
                                    detail = nil
                                }
                            }
                        }.disabled(verifyingID != nil || library.activeID == version.id)
                        Button("重新下载") {
                            verifiedID = nil
                            detail = nil
                            Task { await library.install(id: version.id) }
                        }.disabled(library.activeID != nil || verifyingID != nil)
                        Button("移除", role: .destructive) { removalID = version.id }
                            .disabled(library.activeID == version.id || verifyingID != nil)
                    }
                } else {
                    Text("从 Mojang 下载客户端 JAR 和版本描述，并校验两个文件的 SHA-1。").foregroundStyle(.secondary)
                    Button("下载客户端") {
                        detail = nil
                        Task { await library.install(id: version.id) }
                    }.disabled(library.activeID != nil)
                }
            }
            .padding(32).frame(minWidth: 440)
            .confirmationDialog("移除 \(removalID ?? "") 的客户端文件？", isPresented: Binding(
                get: { removalID != nil }, set: { if !$0 { removalID = nil } }),
                titleVisibility: .visible, presenting: removalID
            ) { id in
                Button("移除客户端文件", role: .destructive) {
                    library.remove(id: id)
                    verifiedID = nil
                    removalID = nil
                    detail = nil
                }
                Button("取消", role: .cancel) { removalID = nil }
            } message: { _ in Text("此操作会移除下载的客户端 JAR 和版本描述。") }
        }
    }
}
