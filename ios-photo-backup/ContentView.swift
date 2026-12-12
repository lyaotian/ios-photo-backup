import SwiftUI
import SwiftData
import Photos
import UIKit
import AVKit

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \BackupRecord.creationDate) private var records: [BackupRecord]
    @Query private var servers: [ServerConfiguration]
    @State private var selection = 0
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assetCount = 0
    @State private var videoCount = 0
    @State private var isScanning = false
    @State private var showingDeleteConfirmation = false
    @State private var alertMessage: String?
    @State private var showSettingsAlert = false

    private var completedRecords: [BackupRecord] { records.filter { $0.status == .completed } }
    private var pendingCount: Int { max(0, assetCount - records.filter { $0.status == .completed || $0.status == .deletedLocally }.count) }
    private var hasFullAccess: Bool { authorization == .authorized }

    var body: some View {
        Group {
            if hasFullAccess {
                TabView(selection: $selection) {
                    backupHome.tag(0).tabItem { Label("备份", systemImage: "arrow.up.circle") }
                    cleanupPage.tag(1).tabItem { Label("清理", systemImage: "trash") }
                    settingsPage.tag(2).tabItem { Label("设置", systemImage: "gearshape") }
                }
            } else {
                permissionPage
            }
        }
        .task { await refreshAuthorization(); scanLibrary() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshAuthorization(); scanLibrary() } }
        }
        .alert("清理已备份照片", isPresented: $showingDeleteConfirmation) {
            Button("取消", role: .cancel) {}
            Button("继续", role: .destructive) { deleteCompletedAssets() }
        } message: {
            Text("请注意：若您的设备开启了‘iCloud 照片’同步，删除本地文件将会同步移除 iCloud 云端及其他同一 Apple ID 设备上的对应照片（进入‘最近删除’保留 30 天）。请确认远程 PC 备份完整无误后再执行清理。")
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
    }

    private var backupHome: some View {
        NavigationStack {
            List {
                Section("远程电脑") {
                    if let server = servers.first {
                        HStack {
                            Image(systemName: "externaldrive.connected.to.line.below").foregroundStyle(.tint)
                            VStack(alignment: .leading) {
                                Text(server.name).font(.headline)
                                Text(server.host.isEmpty ? "尚未填写主机地址" : "SFTP · \(server.host):\(server.port)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("配置") { selection = 2 }.buttonStyle(.borderless)
                        }
                    } else {
                        Button("添加远程电脑") { selection = 2 }
                    }
                }
                Section("图库状态") {
                    NavigationLink {
                        GalleryPreviewView(backedUpIdentifiers: Set(records.filter { $0.status == .completed }.map(\.localIdentifier)))
                    } label: {
                        LabeledContent("照片与视频", value: isScanning ? "扫描中…" : "\(assetCount) 项")
                    }
                    LabeledContent("其中视频", value: "\(videoCount) 项")
                    LabeledContent("已备份", value: "\(records.filter { $0.status == .completed || $0.status == .deletedLocally }.count) 项")
                    LabeledContent("待备份", value: "\(pendingCount) 项")
                }
                Section {
                    Button { alertMessage = "SFTP 连接配置和目录读写测试已实现，照片上传与备份队列尚未接入。" } label: {
                        Label("开始备份", systemImage: "arrow.up.to.line").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(assetCount == 0)
                    Text("SFTP 连接已支持；照片上传与备份队列尚未接入，当前不会上传或标记照片。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("照片备份")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("刷新") { scanLibrary() } } }
        }
    }

    private var cleanupPage: some View {
        NavigationStack {
            List {
                Section {
                    Text("删除会同步影响开启 iCloud 照片的设备。请先确认远程备份完整无误。")
                        .font(.callout).foregroundStyle(.orange)
                    LabeledContent("已备份项目", value: "\(completedRecords.count) 项")
                    LabeledContent("可释放空间", value: ByteCountFormatter.string(fromByteCount: completedRecords.reduce(0) { $0 + $1.totalBytes }, countStyle: .file))
                }
                Section("已备份文件") {
                    if completedRecords.isEmpty {
                        ContentUnavailableView("暂无可清理项目", systemImage: "checkmark.icloud", description: Text("备份成功的照片会显示在这里"))
                    } else {
                        ForEach(completedRecords) { record in
                            HStack {
                                Image(systemName: record.mediaType == PHAssetMediaType.video.rawValue ? "video" : "photo")
                                VStack(alignment: .leading) {
                                    Text(record.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "日期未知")
                                    Text(record.localIdentifier).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
                if !completedRecords.isEmpty {
                    Section {
                        Button("删除全部已备份照片与视频", role: .destructive) { showingDeleteConfirmation = true }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("已备份与清理")
        }
    }

    private var settingsPage: some View {
        NavigationStack {
            List {
                Section("远程电脑连接") {
                    if let server = servers.first {
                        ServerEditor(server: server)
                    } else {
                        ServerEditor(server: nil) { config in modelContext.insert(config) }
                    }
                }
                Section("图库") {
                    LabeledContent("照片权限", value: hasFullAccess ? "所有照片" : "需要完整权限")
                    Button("重新扫描图库") { scanLibrary() }
                    Button("打开系统设置") { openSettings() }
                }
                Section("备份选项") {
                    Label("前台运行时保持屏幕常亮", systemImage: "sun.max")
                        .foregroundStyle(.secondary)
                    Label("自定义相簿不会单独扫描", systemImage: "photo.on.rectangle.angled")
                        .foregroundStyle(.secondary)
                }
                Section("传输安全") {
                    Text("当前仅提供 SFTP。密码使用 iOS 钥匙串保存；暂不支持 SSH 私钥登录。连接时会加密传输，但目前尚未固定校验服务器主机密钥，请只连接可信的服务器。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
        }
    }

    private var permissionPage: some View {
        VStack(spacing: 20) {
            Image(systemName: "photo.stack").font(.system(size: 52)).foregroundStyle(.tint)
            Text("需要访问所有照片").font(.title2.bold())
            Text("需要所有照片读写权限才能执行全量备份与一键清理已备份文件。请在系统设置中将照片访问权限改为“完全访问”。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("打开系统设置", action: openSettings).buttonStyle(.borderedProminent)
            if authorization == .notDetermined {
                Button("请求照片权限") { Task { await requestAuthorization() } }.buttonStyle(.bordered)
            }
        }
        .padding(28)
    }

    @MainActor private func refreshAuthorization() async {
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if authorization == .notDetermined { await requestAuthorization() }
    }

    @MainActor private func requestAuthorization() async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if authorization == .authorized { scanLibrary() }
    }

    private func scanLibrary() {
        guard authorization == .authorized else { return }
        isScanning = true
        Task {
            let scanResult = await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(with: options)
            var photos = 0
            var videos = 0
            var discovered: [(String, Int, Date?)] = []
            assets.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .video || asset.mediaType == .image else { return }
                if asset.mediaType == .video { videos += 1 } else { photos += 1 }
                discovered.append((asset.localIdentifier, asset.mediaType.rawValue, asset.creationDate))
            }
                return (photos, videos, discovered)
            }.value
            await MainActor.run {
                assetCount = scanResult.0 + scanResult.1
                videoCount = scanResult.1
                let existing = (try? modelContext.fetch(FetchDescriptor<BackupRecord>())) ?? []
                let known = Set(existing.map(\.localIdentifier))
                for (identifier, mediaType, date) in scanResult.2 where !known.contains(identifier) {
                    modelContext.insert(BackupRecord(localIdentifier: identifier, mediaType: mediaType, creationDate: date))
                }
                try? modelContext.save()
                isScanning = false
            }
        }
    }

    private func deleteCompletedAssets() {
        let identifiers = completedRecords.map(\.localIdentifier)
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(result)
        } completionHandler: { success, error in
            Task { @MainActor in
                guard success else { alertMessage = error?.localizedDescription ?? "删除未获允许，项目状态保持不变。"; return }
                for record in completedRecords {
                    record.status = .deletedLocally
                    record.deletedAt = Date()
                }
                try? modelContext.save()
                scanLibrary()
                alertMessage = "已请求系统删除确认。已备份记录已更新。"
            }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct GalleryEntry: Identifiable {
    let asset: PHAsset
    let isBackedUp: Bool
    var id: String { asset.localIdentifier }
}

private struct GalleryPreviewView: View {
    let backedUpIdentifiers: Set<String>
    @State private var entries: [GalleryEntry] = []
    @State private var selectedEntry: GalleryEntry?
    @State private var isLoading = true
    private let columns = [GridItem(.adaptive(minimum: 105), spacing: 3)]

    var body: some View {
        Group {
            if isLoading {
                ProgressView("正在读取照片与视频…")
            } else if entries.isEmpty {
                ContentUnavailableView("图库为空", systemImage: "photo.on.rectangle.angled")
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 3) {
                        ForEach(entries) { entry in
                            Button { selectedEntry = entry } label: {
                                GalleryThumbnail(asset: entry.asset)
                                    .aspectRatio(1, contentMode: .fill)
                                    .frame(maxWidth: .infinity)
                                    .clipped()
                                    .overlay(alignment: .bottomTrailing) {
                                        if entry.isBackedUp {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 23, weight: .semibold))
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .green)
                                                .shadow(color: .black.opacity(0.35), radius: 2)
                                                .padding(6)
                                                .accessibilityLabel("已备份")
                                        }
                                    }
                                    .overlay(alignment: .bottomLeading) {
                                        if entry.asset.mediaType == .video {
                                            Label(String(format: "%d:%02d", Int(entry.asset.duration) / 60, Int(entry.asset.duration) % 60), systemImage: "video.fill")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .padding(5)
                                                .shadow(color: .black.opacity(0.7), radius: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(entry.isBackedUp ? "已备份的\(entry.asset.mediaType == .video ? "视频" : "照片")" : "未备份的\(entry.asset.mediaType == .video ? "视频" : "照片")")
                        }
                    }
                    .padding(3)
                }
            }
        }
        .navigationTitle("照片与视频（\(entries.count)）")
        .navigationBarTitleDisplayMode(.inline)
        .task { loadAssets() }
        .sheet(item: $selectedEntry) { entry in
            GalleryDetailView(entry: entry)
        }
    }

    private func loadAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let fetched = PHAsset.fetchAssets(with: options)
        var result: [GalleryEntry] = []
        fetched.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            result.append(GalleryEntry(asset: asset, isBackedUp: backedUpIdentifiers.contains(asset.localIdentifier)))
        }
        entries = result
        isLoading = false
    }
}

private struct GalleryThumbnail: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private let manager = PHCachingImageManager()

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay { Image(systemName: asset.mediaType == .video ? "video" : "photo").foregroundStyle(.secondary) }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .onAppear {
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                requestID = manager.requestImage(for: asset, targetSize: CGSize(width: 320, height: 320), contentMode: .aspectFill, options: options) { result, _ in
                    if let result { image = result }
                }
            }
            .onDisappear { manager.cancelImageRequest(requestID) }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct GalleryDetailView: View {
    let entry: GalleryEntry
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if entry.asset.mediaType == .video, let player {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("关闭") { dismiss() }.tint(.white) }
                ToolbarItem(placement: .principal) {
                    Label("已备份", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        .opacity(entry.isBackedUp ? 1 : 0)
                }
            }
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .task { loadPreview() }
            .onDisappear { player?.pause() }
        }
    }

    private func loadPreview() {
        if entry.asset.mediaType == .video {
            PHImageManager.default().requestPlayerItem(forVideo: entry.asset, options: nil) { item, _ in
                DispatchQueue.main.async {
                    if let item { player = AVPlayer(playerItem: item) }
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(for: entry.asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: options) { result, _ in
                if let result { image = result }
            }
        }
    }
}

private struct ServerEditor: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var server: ServerConfiguration
    private let onCreate: ((ServerConfiguration) -> Void)?
    @State private var password = ""
    @State private var isTesting = false
    @State private var connectionResult: String?
    @State private var hasLoadedPassword = false
    @State private var isNewConfiguration: Bool

    init(server: ServerConfiguration?, onCreate: ((ServerConfiguration) -> Void)? = nil) {
        self.onCreate = onCreate
        self.server = server ?? ServerConfiguration()
        self._isNewConfiguration = State(initialValue: server == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("配置名称", text: $server.name)
            TextField("主机地址（IP 或域名）", text: $server.host)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("端口", value: $server.port, format: .number).keyboardType(.numberPad)
            TextField("目标目录", text: $server.basePath)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("用户名", text: $server.username)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField(hasLoadedPassword ? "密码（留空则保持不变）" : "SFTP 密码", text: $password)

            Button("保存 SFTP 配置") { saveConfiguration() }
                .disabled(server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button {
                Task { await testConnection() }
            } label: {
                if isTesting {
                    HStack { ProgressView(); Text("正在测试连接…") }
                } else {
                    Label("测试连接与目录读写", systemImage: "network")
                }
            }
            .disabled(isTesting || server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if let connectionResult {
                Text(connectionResult)
                    .font(.footnote)
                    .foregroundStyle(connectionResult.hasPrefix("连接成功") ? .green : .red)
                    .textSelection(.enabled)
            }
            Text("端口默认 22。测试会在目标目录创建一个临时文件、回读校验后删除。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { loadSavedPassword() }
    }

    private func loadSavedPassword() {
        guard !hasLoadedPassword else { return }
        if !isNew {
            password = (try? KeychainCredentialStore.password(account: server.credentialIdentifier)) ?? ""
        }
        hasLoadedPassword = true
    }

    private var isNew: Bool { isNewConfiguration }

    private func saveConfiguration() {
        do {
            if !password.isEmpty {
                try KeychainCredentialStore.save(password: password, account: server.credentialIdentifier)
            }
            if isNew {
                onCreate?(server)
                isNewConfiguration = false
            }
            try modelContext.save()
            connectionResult = "配置已安全保存。"
        } catch {
            connectionResult = "保存失败：\(error.localizedDescription)"
        }
    }

    @MainActor private func testConnection() async {
        isTesting = true
        connectionResult = nil
        do {
            if !password.isEmpty {
                try KeychainCredentialStore.save(password: password, account: server.credentialIdentifier)
            }
            if isNew {
                onCreate?(server)
                isNewConfiguration = false
            }
            try modelContext.save()
            let secret = password.isEmpty
                ? try KeychainCredentialStore.password(account: server.credentialIdentifier)
                : password
            guard let secret, !secret.isEmpty else { throw SFTPConnectionService.SFTPConnectionError.missingCredentials }
            let details = SFTPConnectionDetails(
                host: server.host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: server.port,
                username: server.username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: secret,
                basePath: server.basePath
            )
            connectionResult = try await SFTPConnectionService.test(details: details)
        } catch {
            connectionResult = "连接失败：\(error.localizedDescription)"
        }
        isTesting = false
    }
}
