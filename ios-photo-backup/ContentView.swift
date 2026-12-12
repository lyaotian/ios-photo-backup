import SwiftUI
import SwiftData
import Photos
import UIKit
import AVKit

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var backupCoordinator = BackupCoordinator()
    @Query(sort: \BackupRecord.creationDate) private var records: [BackupRecord]
    @Query(sort: \ServerConfiguration.name) private var servers: [ServerConfiguration]
    @AppStorage("selectedBackupServerID") private var selectedServerID = ""
    @AppStorage("backupICloudFiles") private var backupICloudFiles = false
    @State private var selection = 0
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assetCount = 0
    @State private var videoCount = 0
    @State private var isScanning = false
    @State private var showingDeleteConfirmation = false
    @State private var showingDestinationPicker = false
    @State private var showingBackupProgress = false
    @State private var startsBackupAfterChoosing = false
    @State private var alertMessage: String?

    private var completedRecords: [BackupRecord] { records.filter { $0.status == .completed } }
    private var pendingCount: Int { max(0, assetCount - records.filter { $0.status == .completed || $0.status == .deletedLocally }.count) }
    private var hasFullAccess: Bool { authorization == .authorized }
    private var selectedServer: ServerConfiguration? {
        servers.first(where: { $0.credentialIdentifier == selectedServerID }) ?? servers.first
    }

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
        .task {
            await refreshAuthorization()
            if selectedServerID.isEmpty, let firstServer = servers.first {
                selectedServerID = firstServer.credentialIdentifier
            }
            scanLibrary()
        }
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
        .sheet(isPresented: $showingDestinationPicker) {
            destinationPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showingBackupProgress) {
            BackupProgressView(coordinator: backupCoordinator) {
                showingBackupProgress = false
            }
        }
    }

    private var backupHome: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("照片备份")
                            .font(.largeTitle.bold())
                        Text("把珍贵的照片和视频安全保存到你的电脑")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 10)

                    destinationCard

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("图库概览").font(.title3.bold())
                            Spacer()
                            if isScanning { ProgressView().controlSize(.small) }
                        }
                        HStack(spacing: 10) {
                            NavigationLink {
                                GalleryPreviewView(backedUpIdentifiers: Set(records.filter { $0.status == .completed }.map(\.localIdentifier)))
                            } label: {
                                BackupStatCard(title: "照片与视频", value: "\(assetCount)", detail: "浏览图库", symbol: "photo.stack", tint: .blue)
                            }
                            .buttonStyle(.plain)
                            BackupStatCard(title: "待备份", value: "\(pendingCount)", detail: "项待处理", symbol: "arrow.up.circle", tint: .orange)
                        }
                        HStack(spacing: 10) {
                            BackupStatCard(title: "其中视频", value: "\(videoCount)", detail: "段视频", symbol: "video", tint: .purple)
                            BackupStatCard(title: "已备份", value: "\(records.filter { $0.status == .completed || $0.status == .deletedLocally }.count)", detail: "项已保存", symbol: "checkmark.icloud", tint: .green)
                        }
                    }

                    VStack(spacing: 10) {
                        Button { beginBackupSelection() } label: {
                            Label("开始备份", systemImage: "arrow.up.to.line")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .disabled(assetCount == 0 || isScanning)
                        Text("开始前可以选择本次备份的远程电脑")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 26)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { scanLibrary() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("刷新图库")
                }
            }
        }
    }

    private var destinationCard: some View {
        Button {
            if servers.isEmpty {
                selection = 2
            } else {
                startsBackupAfterChoosing = false
                showingDestinationPicker = true
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "externaldrive.connected.to.line.below.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 4) {
                    Text("备份目标").font(.caption).foregroundStyle(.secondary)
                    if let server = selectedServer {
                        Text(server.name).font(.headline).foregroundStyle(.primary)
                        Text("SFTP · \(server.host):\(server.port)")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("添加一台远程电脑").font(.headline).foregroundStyle(.primary)
                        Text("目前还没有配置 SFTP 服务器").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
            }
            .padding(15)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            .overlay(alignment: .topTrailing) {
                if servers.count > 1 {
                    Text("\(servers.count) 台")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.blue.opacity(0.12), in: Capsule())
                        .foregroundStyle(.blue)
                        .padding(10)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var destinationPicker: some View {
        NavigationStack {
            List {
                Section {
                    Text("请选择本次备份的目标电脑。选择会保存为下次默认目标，也可在每次备份前更改。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("SFTP 远程电脑") {
                    ForEach(servers) { server in
                        Button {
                            selectedServerID = server.credentialIdentifier
                            showingDestinationPicker = false
                            if startsBackupAfterChoosing {
                                Task { await startBackup(to: server) }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive")
                                    .font(.title3).foregroundStyle(.blue)
                                    .frame(width: 38, height: 38)
                                    .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(server.name).font(.headline).foregroundStyle(.primary)
                                    Text("\(server.host):\(server.port) · \(server.basePath)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if server.credentialIdentifier == selectedServerID {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    Button {
                        showingDestinationPicker = false
                        selection = 2
                    } label: {
                        Label("管理或添加远程电脑", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("选择备份目标")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showingDestinationPicker = false }
                }
            }
        }
    }

    private func beginBackupSelection() {
        guard !servers.isEmpty else {
            alertMessage = "请先在设置中添加并测试一台 SFTP 远程电脑。"
            return
        }
        startsBackupAfterChoosing = true
        showingDestinationPicker = true
    }

    @MainActor private func startBackup(to server: ServerConfiguration) async {
        do {
            guard let password = try KeychainCredentialStore.password(account: server.credentialIdentifier),
                  !password.isEmpty else {
                alertMessage = "请先在设置中保存「\(server.name)」的 SFTP 密码。"
                return
            }
            let details = SFTPConnectionDetails(
                host: server.host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: server.port,
                username: server.username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                basePath: server.basePath
            )
            showingBackupProgress = true
            await backupCoordinator.start(
                records: records,
                details: details,
                destinationName: server.name,
                allowICloudDownload: backupICloudFiles,
                context: modelContext
            )
        } catch {
            alertMessage = "无法读取「\(server.name)」的连接密码：\(error.localizedDescription)"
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
                    NavigationLink {
                        RemoteServerManagerView()
                    } label: {
                        HStack {
                            Label("管理远程电脑", systemImage: "externaldrive.connected.to.line.below")
                            Spacer()
                            Text("\(servers.count) 台").foregroundStyle(.secondary)
                        }
                    }
                    if let server = selectedServer {
                        LabeledContent("默认备份目标", value: server.name)
                    } else {
                        Text("添加远程电脑后，可在开始备份时选择目标。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("图库") {
                    LabeledContent("照片权限", value: hasFullAccess ? "所有照片" : "需要完整权限")
                    Button("重新扫描图库") { scanLibrary() }
                    Button("打开系统设置") { openSettings() }
                }
                Section("备份选项") {
                    Toggle(isOn: $backupICloudFiles) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("备份 iCloud 文件")
                            Text("开启后，允许备份时从 iCloud 下载尚未存储在本机的照片与视频原件。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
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
    private let onSaved: (() -> Void)?

    init(server: ServerConfiguration?, onCreate: ((ServerConfiguration) -> Void)? = nil, onSaved: (() -> Void)? = nil) {
        self.onCreate = onCreate
        self.onSaved = onSaved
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
            onSaved?()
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

private struct BackupStatCard: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            Text(value).font(.title2.bold()).contentTransition(.numericText())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct BackupProgressView: View {
    @ObservedObject var coordinator: BackupCoordinator
    let onClose: () -> Void
    @State private var showingPowerSavingDisplay = false

    private var processedCount: Int { coordinator.finishedCount + coordinator.failedCount }
    private var progressPercent: Int { Int(coordinator.overallProgress * 100) }
    private var remainingCount: Int {
        let itemInProgress = coordinator.isRunning && !coordinator.currentItem.isEmpty ? 1 : 0
        return max(0, coordinator.totalCount - processedCount - itemInProgress)
    }

    var body: some View {
        Group {
            if showingPowerSavingDisplay {
                powerSavingDisplay
            } else {
                uploadDetails
            }
        }
        .interactiveDismissDisabled(!coordinator.isFinished)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = !coordinator.isPaused && !coordinator.isFinished }
        .onChange(of: coordinator.isPaused) { _, isPaused in
            UIApplication.shared.isIdleTimerDisabled = !isPaused && !coordinator.isFinished
        }
        .onChange(of: coordinator.isFinished) { _, isFinished in
            if isFinished { UIApplication.shared.isIdleTimerDisabled = false }
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var uploadDetails: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 13) {
                        Image(systemName: coordinator.isFinished ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(coordinator.isFinished && coordinator.failedCount == 0 ? .green : .blue)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(coordinator.phase).font(.headline)
                            Text("\(coordinator.destinationName) · \(coordinator.destinationAddress)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if !coordinator.isFinished { ProgressView() }
                    }
                    .padding(16)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("备份进度").font(.title3.bold())
                            Spacer()
                            Text("\(progressPercent)%").font(.title2.bold().monospacedDigit()).foregroundStyle(.blue)
                        }
                        ProgressView(value: coordinator.overallProgress)
                            .tint(.blue).scaleEffect(x: 1, y: 1.7, anchor: .center).padding(.vertical, 5)
                        HStack {
                            Label("已处理 \(processedCount) 项", systemImage: "checkmark.circle")
                            Spacer()
                            Text("共 \(coordinator.totalCount) 项")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    VStack(alignment: .leading, spacing: 13) {
                        Label("当前项目", systemImage: "photo.on.rectangle.angled")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Image(systemName: coordinator.currentItem.contains("视频") ? "video.fill" : "photo.fill")
                                .font(.title3).foregroundStyle(.blue)
                                .frame(width: 44, height: 44)
                                .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(coordinator.currentItem.isEmpty ? (coordinator.isFinished ? "本次备份已结束" : "正在准备照片与视频…") : coordinator.currentItem)
                                    .font(.subheadline.weight(.medium)).lineLimit(2)
                                if !coordinator.currentResource.isEmpty {
                                    Text(coordinator.currentResource).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        if coordinator.phase == "正在从 iCloud 拉取原图" {
                            ProgressView(value: coordinator.currentResourceProgress).tint(.orange)
                            HStack {
                                Text("正在从 iCloud 获取原图")
                                Spacer()
                                Text("\(Int(coordinator.currentResourceProgress * 100))%").monospacedDigit()
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        } else if coordinator.phase == "正在上传至远程电脑" {
                            ProgressView().tint(.blue)
                            Text("正在将资源传输到远程电脑").font(.caption).foregroundStyle(.secondary)
                        } else if coordinator.isPaused {
                            Label("已暂停；继续后会从当前文件接着传", systemImage: "pause.circle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .padding(18)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    HStack(spacing: 10) {
                        detailMetric(title: "已上传", value: ByteCountFormatter.string(fromByteCount: coordinator.bytesSent, countStyle: .file), symbol: "arrow.up.circle.fill", tint: .blue)
                        detailMetric(title: "上传速度", value: ByteCountFormatter.string(fromByteCount: coordinator.speedBytesPerSecond, countStyle: .file) + "/秒", symbol: "speedometer", tint: .purple)
                        detailMetric(title: "待处理", value: "\(remainingCount)", symbol: "clock.fill", tint: .orange)
                    }

                    if coordinator.failedCount > 0 {
                        Label("有 \(coordinator.failedCount) 项上传失败，可稍后重试", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14).background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                    }
                    if let errorMessage = coordinator.errorMessage {
                        Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    }
                }
                .padding(18).padding(.bottom, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("照片备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { withAnimation(.easeInOut(duration: 0.2)) { showingPowerSavingDisplay = true } } label: {
                        Label("省电显示", systemImage: "moon.zzz")
                    }
                    .disabled(coordinator.isFinished)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if coordinator.isRunning {
                        Button {
                            Task {
                                if coordinator.isPaused { await coordinator.resumeSync() }
                                else { await coordinator.pauseSync() }
                            }
                        } label: {
                            Label(coordinator.isPaused ? "继续" : "暂停", systemImage: coordinator.isPaused ? "play.fill" : "pause.fill")
                        }
                    } else if coordinator.isFinished {
                        Button("完成", action: onClose)
                    }
                }
            }
        }
    }

    private var powerSavingDisplay: some View {
        VStack(spacing: 0) {
            HStack {
                Button { withAnimation(.easeInOut(duration: 0.2)) { showingPowerSavingDisplay = false } } label: {
                    Label("上传详情", systemImage: "chevron.left")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.75))
                }
                Spacer()
                if coordinator.isRunning {
                    Button {
                        Task {
                            if coordinator.isPaused { await coordinator.resumeSync() }
                            else { await coordinator.pauseSync() }
                        }
                    } label: {
                        Label(coordinator.isPaused ? "继续" : "暂停", systemImage: coordinator.isPaused ? "play.fill" : "pause.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.mint)
                    }
                } else if coordinator.isFinished {
                    Button("完成", action: onClose).foregroundStyle(.mint)
                }
            }
            .padding(.horizontal, 22).padding(.top, 18)
            Spacer()
            Image(systemName: coordinator.isFinished ? "checkmark.circle.fill" : "arrow.up.circle")
                .font(.system(size: 44, weight: .light)).foregroundStyle(.mint.opacity(0.9))
            Text(coordinator.phase).font(.title3.weight(.medium)).foregroundStyle(.white).padding(.top, 14)
            Text("\(processedCount) / \(coordinator.totalCount) 项 · \(progressPercent)%")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.65)).padding(.top, 8)
            ProgressView(value: coordinator.overallProgress).tint(.mint).padding(.horizontal, 54).padding(.top, 22)
            Text("已上传 \(ByteCountFormatter.string(fromByteCount: coordinator.bytesSent, countStyle: .file))")
                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.48)).padding(.top, 18)
            Spacer()
            Text("OLED 省电显示 · 轻触「上传详情」返回")
                .font(.caption2).foregroundStyle(.white.opacity(0.3)).padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func detailMetric(title: String, value: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol).font(.subheadline).foregroundStyle(tint)
            Text(value).font(.footnote.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct RemoteServerManagerView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ServerConfiguration.name) private var servers: [ServerConfiguration]
    @AppStorage("selectedBackupServerID") private var selectedServerID = ""
    @State private var showingAddServer = false

    var body: some View {
        List {
            if servers.isEmpty {
                ContentUnavailableView {
                    Label("还没有远程电脑", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text("添加一台支持 SFTP 的电脑，再测试连接与目录读写权限。")
                } actions: {
                    Button("添加远程电脑") { showingAddServer = true }
                        .buttonStyle(.borderedProminent)
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(servers) { server in
                        HStack(spacing: 10) {
                            NavigationLink {
                                ServerConfigurationForm(server: server)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 7) {
                                        Text(server.name).font(.headline)
                                        if selectedServerID == server.credentialIdentifier {
                                            Text("默认")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 7).padding(.vertical, 3)
                                                .background(.green.opacity(0.12), in: Capsule())
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    Text("SFTP · \(server.host):\(server.port)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(server.basePath.isEmpty ? "目标目录：用户主目录" : server.basePath)
                                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                                .padding(.vertical, 5)
                            }
                            Button {
                                selectedServerID = server.credentialIdentifier
                            } label: {
                                Image(systemName: selectedServerID == server.credentialIdentifier ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedServerID == server.credentialIdentifier ? Color.green : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(selectedServerID == server.credentialIdentifier ? "默认备份电脑" : "设为默认备份电脑")
                        }
                        .swipeActions {
                            Button(role: .destructive) { delete(server) } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("已保存的远程电脑")
                } footer: {
                    Text("点选右侧圆圈可设为默认目标。每次开始备份前仍可选择其他电脑。")
                }
            }

            Section {
                Label("只支持 SFTP（SSH）", systemImage: "lock.shield")
                Text("登录密码保存在 iOS 钥匙串。建议只连接你信任的服务器。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("远程电脑")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAddServer = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加远程电脑")
            }
        }
        .sheet(isPresented: $showingAddServer) {
            NavigationStack {
                ServerConfigurationForm(server: nil, onCreate: { server in
                    modelContext.insert(server)
                    selectedServerID = server.credentialIdentifier
                }, onSaved: {
                    showingAddServer = false
                })
            }
        }
    }

    private func delete(_ server: ServerConfiguration) {
        try? KeychainCredentialStore.deletePassword(account: server.credentialIdentifier)
        if selectedServerID == server.credentialIdentifier {
            selectedServerID = servers.first(where: { $0.credentialIdentifier != server.credentialIdentifier })?.credentialIdentifier ?? ""
        }
        modelContext.delete(server)
        try? modelContext.save()
    }
}

private struct ServerConfigurationForm: View {
    @Environment(\.dismiss) private var dismiss
    let server: ServerConfiguration?
    let onCreate: ((ServerConfiguration) -> Void)?
    let onSaved: (() -> Void)?

    init(server: ServerConfiguration?, onCreate: ((ServerConfiguration) -> Void)? = nil, onSaved: (() -> Void)? = nil) {
        self.server = server
        self.onCreate = onCreate
        self.onSaved = onSaved
    }

    var body: some View {
        Form {
            Section {
                ServerEditor(server: server, onCreate: onCreate) {
                    onSaved?()
                    dismiss()
                }
            } header: {
                Text("SFTP 连接信息")
            } footer: {
                Text("保存后可测试 SSH 登录及目标目录读写。新建连接会安全保存在本机。")
            }
        }
        .navigationTitle(server == nil ? "添加远程电脑" : "编辑远程电脑")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if server == nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        onSaved?()
                        dismiss()
                    }
                }
            }
        }
    }
}
