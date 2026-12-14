import SwiftUI
import Combine
import SwiftData
import Photos
import UIKit
import AVKit

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var backupCoordinator = BackupCoordinator()
    @StateObject private var photoLibraryObserver = PhotoLibraryChangeObserver()
    @Query(sort: \ServerConfiguration.name) private var servers: [ServerConfiguration]
    @AppStorage("selectedBackupServerID") private var selectedServerID = ""
    @AppStorage("backupICloudFiles") private var backupICloudFiles = false
    @AppStorage("allowsCellularAccess") private var allowsCellularAccess = false
    @State private var isPreparingLaunch = true
    @State private var selection = 0
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var dashboardSummary = BackupDashboardSummary.empty
    @State private var isLoadingDashboard = true
    @State private var dashboardRequestID = UUID()
    @State private var didLogInitialDashboardSummary = false
    @State private var didLogInitialLibraryScan = false
    @State private var isScanning = false
    @State private var scanAfterDatabaseActivity = false
    @State private var cleanupRefreshToken = 0
    @State private var showingDestinationPicker = false
    @State private var showingPowerSavingDisplay = false
    @State private var lastUserInteractionAt = Date()
    @State private var isReconciling = false
    @State private var reconciliationProgress = 0
    @State private var reconciliationTotal = 0
    @State private var reconciliationMessage: String?
    @State private var reconciliationTask: Task<Void, Never>?
    @State private var backupTask: Task<Void, Never>?
    @State private var autoReconcileServerID: String?
    @State private var alertMessage: String?
    @State private var showsCompactBackupControl = false

    private var currentDestinationFingerprint: String? {
        guard let server = selectedServer else { return nil }
        return RemoteBackupReconciliation.destinationFingerprint(
            host: server.host,
            port: server.port,
            username: server.username,
            basePath: server.basePath
        )
    }
    private var backupButtonHint: String {
        if backupCoordinator.isRunning { return String(localized: "backupHome.hint.running") }
        if backupCoordinator.hasPendingSaveRetry { return String(localized: "backupHome.hint.pendingSave") }
        if isLoadingDashboard { return String(localized: "backupHome.hint.loading") }
        if dashboardSummary.pendingCount == 0 {
            return dashboardSummary.assetCount == 0
                ? String(localized: "backupHome.hint.allDoneEmpty")
                : String(localized: "backupHome.hint.allDone")
        }
        return String(localized: "backupHome.hint.ready")
    }
    private var hasFullAccess: Bool { authorization == .authorized }
    private var powerSavingIdleTimerKey: Date? {
        guard backupCoordinator.isRunning,
              !backupCoordinator.isPaused,
              !showingPowerSavingDisplay else { return nil }
        return lastUserInteractionAt
    }
    private var selectedServer: ServerConfiguration? {
        servers.first(where: { $0.credentialIdentifier == selectedServerID }) ?? servers.first
    }

    var body: some View {
        ZStack {
            if isPreparingLaunch {
                LaunchSplashView()
                    .transition(.opacity)
            } else {
                Group {
                    if hasFullAccess {
                        TabView(selection: $selection) {
                            backupHome.tag(0).tabItem { Label("备份", systemImage: "arrow.up.circle") }
                            Group {
                                if selection == 1 {
                                    cleanupPage
                                } else {
                                    Color.clear
                                }
                            }
                            .tag(1)
                            .tabItem { Label("清理", systemImage: "trash") }
                            settingsPage.tag(2).tabItem { Label("设置", systemImage: "gearshape") }
                        }
                    } else {
                        permissionPage
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: isPreparingLaunch)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in lastUserInteractionAt = Date() }
        )
        .task(id: powerSavingIdleTimerKey) {
            guard powerSavingIdleTimerKey != nil else { return }
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled,
                  backupCoordinator.isRunning,
                  !backupCoordinator.isPaused,
                  !showingPowerSavingDisplay,
                  Date().timeIntervalSince(lastUserInteractionAt) >= 30 else { return }
            showingPowerSavingDisplay = true
        }
        .onAppear {
            LaunchDiagnostics.event("ContentView.OnAppear")
        }
        .task {
            let interval = LaunchDiagnostics.begin("ContentView.InitialTask")
            defer { LaunchDiagnostics.end("ContentView.InitialTask", interval) }
            LaunchDiagnostics.event("ContentView.InitialTask.Start")

            await refreshAuthorization()
            if selectedServerID.isEmpty, let firstServer = servers.first {
                selectedServerID = firstServer.credentialIdentifier
            }
            withAnimation(.easeInOut(duration: 0.35)) {
                isPreparingLaunch = false
            }
            refreshDashboardSummary(reason: "startup")
            scanLibrary()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    let interval = LaunchDiagnostics.begin("ContentView.ForegroundRefresh")
                    defer { LaunchDiagnostics.end("ContentView.ForegroundRefresh", interval) }
                    await refreshAuthorization()
                    refreshDashboardSummary(reason: "foreground")
                    scanLibrary()
                }
            }
        }
        .onChange(of: selectedServerID) { _, _ in
            refreshDashboardSummary(reason: "selected-server-changed")
        }
        .onChange(of: currentDestinationFingerprint) { _, _ in
            refreshDashboardSummary(reason: "destination-changed")
        }
        .onChange(of: backupCoordinator.isRunning) { _, isRunning in
            UIApplication.shared.isIdleTimerDisabled = showingPowerSavingDisplay || (isRunning && !backupCoordinator.isPaused)
            if !isRunning {
                runDeferredLibraryScanIfNeeded()
                if !backupCoordinator.hasPendingSaveRetry {
                    refreshDashboardSummary(reason: "backup-finished")
                }
            }
        }
        .onChange(of: isReconciling) { _, isReconciling in
            if !isReconciling {
                runDeferredLibraryScanIfNeeded()
                refreshDashboardSummary(reason: "reconciliation-finished")
            }
        }
        .onChange(of: backupCoordinator.isPaused) { _, isPaused in
            lastUserInteractionAt = Date()
            UIApplication.shared.isIdleTimerDisabled = showingPowerSavingDisplay || (backupCoordinator.isRunning && !isPaused)
        }
        .onChange(of: backupCoordinator.isFinished) { _, isFinished in
            if isFinished { UIApplication.shared.isIdleTimerDisabled = showingPowerSavingDisplay }
        }
        .onChange(of: showingPowerSavingDisplay) { _, isShowing in
            UIApplication.shared.isIdleTimerDisabled = isShowing || (backupCoordinator.isRunning && !backupCoordinator.isPaused)
        }
        .alert(String(localized: "alert.title"), isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button(String(localized: "alert.ok"), role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
        .confirmationDialog(
            String(localized: "reconcile.dialog.title"),
            isPresented: Binding(
                get: { autoReconcileServerID != nil },
                set: { if !$0 { autoReconcileServerID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(String(localized: "reconcile.dialog.start")) {
                guard let identifier = autoReconcileServerID else { return }
                autoReconcileServerID = nil
                Task { await reconcileSelectedServer(identifier: identifier) }
            }
            Button(String(localized: "reconcile.dialog.later"), role: .cancel) { autoReconcileServerID = nil }
        } message: {
            Text(String(
                format: NSLocalizedString("reconcile.dialog.message %lld %@", comment: ""),
                Int64(dashboardSummary.assetCount),
                backupICloudFiles
                    ? String(localized: "reconcile.dialog.iCloudNote")
                    : String(localized: "reconcile.dialog.localOnlyNote")
            ))
        }
        .sheet(isPresented: $showingDestinationPicker) {
            destinationPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showingPowerSavingDisplay) {
            BackupPowerSavingView(coordinator: backupCoordinator, progress: backupCoordinator.progress) {
                lastUserInteractionAt = Date()
                showingPowerSavingDisplay = false
            }
        }
    }

    private var backupHome: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    BackupStatusPanel(
                        coordinator: backupCoordinator,
                        progress: backupCoordinator.progress,
                        server: selectedServer,
                        serverCount: servers.count,
                        isLoadingDashboard: isLoadingDashboard,
                        pendingCount: dashboardSummary.pendingCount,
                        isReconciling: isReconciling,
                        backupButtonHint: backupButtonHint,
                        onChooseDestination: chooseDestination,
                        onBeginBackup: beginBackupSelection,
                        onRetrySave: {
                            if backupCoordinator.retryPendingSave() {
                                runDeferredLibraryScanIfNeeded()
                                refreshDashboardSummary(reason: "backup-save-retried")
                            }
                        },
                        onShowPowerSaving: {
                            lastUserInteractionAt = Date()
                            showingPowerSavingDisplay = true
                        },
                        onStopBackup: {
                            backupTask?.cancel()
                            Task { await backupCoordinator.stopSync() }
                        }
                    )
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: BackupStatusFramePreferenceKey.self,
                                value: geometry.frame(in: .named("backupScroll")).maxY
                            )
                        }
                    }

                    BackupLibraryOverview(
                        summary: dashboardSummary,
                        isLoading: isLoadingDashboard,
                        serverIdentifier: selectedServer?.credentialIdentifier,
                        destinationFingerprint: currentDestinationFingerprint
                    )

                    BackupRemoteActionsSection(
                        serverCount: servers.count,
                        isReconciling: isReconciling,
                        isScanning: isScanning,
                        isBackingUp: backupCoordinator.isRunning,
                        selectedServerExists: selectedServer != nil,
                        progress: reconciliationProgress,
                        total: reconciliationTotal,
                        message: reconciliationMessage,
                        onReconcile: { reconciliationTask = Task { await reconcileSelectedServer() } },
                        onCancelReconciliation: { reconciliationTask?.cancel() },
                        onChooseDestination: chooseDestination
                    )

                    Text("备份时请让 App 保持在前台。照片只会写入你的电脑，不会改动系统相簿。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .coordinateSpace(name: "backupScroll")
            .onPreferenceChange(BackupStatusFramePreferenceKey.self) { maxY in
                showsCompactBackupControl = backupCoordinator.isRunning && maxY < 0
            }
            .onAppear {
                LaunchDiagnostics.event("BackupHome.OnAppear")
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("备份")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if showsCompactBackupControl {
                        Button {
                            Task {
                                if backupCoordinator.isPaused { await backupCoordinator.resumeSync() }
                                else { await backupCoordinator.pauseSync() }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(
                                        "\(backupCoordinator.isPaused ? String(localized: "backupHome.toolbar.paused") : String(localized: "backupHome.toolbar.inProgress")) · " +
                                        "\(Int(backupCoordinator.progress.overallProgress * 100))% · " +
                                        "\(backupCoordinator.progress.finishedCount + backupCoordinator.progress.failedCount)/" +
                                        "\(backupCoordinator.progress.totalCount)"
                                    )
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    ProgressView(value: backupCoordinator.progress.overallProgress)
                                        .tint(backupCoordinator.isPaused ? .orange : .blue)
                                        .frame(width: 84)
                                }
                                Label(
                                    backupCoordinator.isPaused ? "继续" : "暂停",
                                    systemImage: backupCoordinator.isPaused ? "play.fill" : "pause.fill"
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(backupCoordinator.isPaused ? Color.green : Color.orange)
                        }
                        .accessibilityLabel(backupCoordinator.isPaused ? String(localized: "backupHome.toolbar.resumeA11y") : String(localized: "backupHome.toolbar.pauseA11y"))
                    }
                    Menu {
                        Button {
                            reconciliationTask = Task { await reconcileSelectedServer() }
                        } label: {
                            Label("校验备份完整性", systemImage: "checkmark.icloud")
                        }
                        .disabled(isScanning || isReconciling || backupCoordinator.isRunning || selectedServer == nil)

                        Button(action: chooseDestination) {
                            Label("更换备份电脑", systemImage: "externaldrive")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
        }
    }

    private func chooseDestination() {
        if servers.isEmpty {
            selection = 2
        } else {
            showingDestinationPicker = true
        }
    }

    private var destinationPicker: some View {
        NavigationStack {
            List {
                Section {
                    Text("请选择默认备份目标电脑。选择会保存为下次默认目标，也可在设置中更改。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("SFTP 远程电脑") {
                    ForEach(servers) { server in
                        Button {
                            selectedServerID = server.credentialIdentifier
                            showingDestinationPicker = false
                            requestAutomaticReconciliation(for: server.credentialIdentifier)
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
        guard !backupCoordinator.hasPendingSaveRetry else {
            alertMessage = String(localized: "alert.pendingSaveError")
            return
        }
        guard !isScanning, !isReconciling, !isLoadingDashboard else {
            alertMessage = String(localized: "alert.scanningInProgress")
            return
        }
        guard let server = selectedServer else {
            alertMessage = String(localized: "alert.noServer")
            return
        }
        backupTask = Task {
            await startBackup(to: server)
            backupTask = nil
        }
    }

    private func requestAutomaticReconciliation(for identifier: String) {
        autoReconcileServerID = identifier
    }

    @MainActor private func startBackup(to server: ServerConfiguration) async {
        guard !backupCoordinator.hasPendingSaveRetry else {
            alertMessage = String(localized: "alert.pendingSaveError")
            return
        }
        guard !isScanning, !isReconciling, !isLoadingDashboard else {
            alertMessage = String(localized: "alert.scanningInProgress")
            return
        }
        do {
            guard let password = try KeychainCredentialStore.password(account: server.credentialIdentifier),
                  !password.isEmpty else {
                alertMessage = String(format: NSLocalizedString("alert.noPassword %@", comment: ""), server.name)
                return
            }
            let details = SFTPConnectionDetails(
                host: server.host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: server.port,
                username: server.username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                basePath: server.basePath,
                allowsCellularAccess: allowsCellularAccess
            )
            showingPowerSavingDisplay = false
            lastUserInteractionAt = Date()
            guard let fingerprint = currentDestinationFingerprint else { return }
            let backupRecords = try modelContext.fetch(FetchDescriptor<BackupRecord>())
            let serverIdentifier = server.credentialIdentifier
            let predicate = #Predicate<ServerBackupState> { $0.serverIdentifier == serverIdentifier }
            let backupStates = try modelContext.fetch(FetchDescriptor(predicate: predicate))
            await backupCoordinator.start(
                records: backupRecords,
                serverBackupStates: backupStates,
                details: details,
                destinationName: server.name,
                serverIdentifier: serverIdentifier,
                destinationFingerprint: fingerprint,
                allowICloudDownload: backupICloudFiles,
                context: modelContext
            )
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupPrepare"), error: error)
            alertMessage = String(format: NSLocalizedString("alert.backupPrepError %@", comment: ""), server.name)
                + error.localizedDescription
        }
    }

    @MainActor private func reconcileSelectedServer(identifier: String? = nil) async {
        let server = identifier.flatMap { id in servers.first { $0.credentialIdentifier == id } } ?? selectedServer
        guard let server,
              !isReconciling,
              !isScanning,
              !backupCoordinator.isRunning,
              !backupCoordinator.hasPendingSaveRetry else { return }
        guard let password = try? KeychainCredentialStore.password(account: server.credentialIdentifier),
              !password.isEmpty else {
            reconciliationMessage = String(localized: "reconcile.noPassword")
            return
        }

        isReconciling = true
        reconciliationProgress = 0
        reconciliationTotal = dashboardSummary.assetCount
        reconciliationMessage = nil
        let details = SFTPConnectionDetails(
            host: server.host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: server.port,
            username: server.username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            basePath: server.basePath,
            allowsCellularAccess: allowsCellularAccess
        )
        let service = BackupReconciliationService()
        let client = SFTPRemoteStorageClient(details: details)
        let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)
        do {
            let recordSnapshots = try await libraryIndex.reconciliationRecords()
            reconciliationTotal = recordSnapshots.count
            let report = try await service.reconcile(
                records: recordSnapshots,
                client: client,
                allowICloudDownload: backupICloudFiles
            ) { current, total in
                reconciliationProgress = current
                reconciliationTotal = total
            }
            let results = report.results
            let fingerprint = RemoteBackupReconciliation.destinationFingerprint(
                host: details.host,
                port: details.port,
                username: details.username,
                basePath: details.basePath
            )
            let counts = try await libraryIndex.applyReconciliationResults(
                results,
                serverIdentifier: server.credentialIdentifier,
                destinationFingerprint: fingerprint
            )
            let skippedSummary: String
            if report.skippedRemotePaths.isEmpty {
                skippedSummary = ""
            } else {
                let samples = report.skippedRemotePaths.prefix(3).joined(separator: "、")
                skippedSummary = String(
                    format: NSLocalizedString("reconcile.skippedSuffix %lld %@", comment: ""),
                    Int64(report.skippedRemotePaths.count),
                    samples
                )
            }
            reconciliationMessage = String(
                format: NSLocalizedString("reconcile.result %lld %lld %lld", comment: ""),
                Int64(counts.matchedCount),
                Int64(counts.needsBackupCount),
                Int64(counts.unverifiableCount)
            ) + skippedSummary
        } catch is CancellationError {
            reconciliationMessage = String(localized: "reconcile.cancelled")
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.remoteVerification"), error: error)
            reconciliationMessage = String(format: NSLocalizedString("reconcile.failed %@", comment: ""), error.localizedDescription)
        }
        isReconciling = false
        reconciliationTask = nil
    }

    private var cleanupPage: some View {
        CleanupPage(
            serverIdentifier: selectedServer?.credentialIdentifier,
            destinationFingerprint: currentDestinationFingerprint,
            refreshToken: cleanupRefreshToken
        ) { identifiers in deleteCompletedAssets(identifiers) }
    }

    private var settingsPage: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        RemoteServerManagerView { identifier in
                            requestAutomaticReconciliation(for: identifier)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            SettingsSymbolBadge(symbol: "desktopcomputer", tint: .blue)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("默认备份目标")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(selectedServer?.name ?? "尚未添加远程电脑")
                                    .font(.headline)
                                Text(selectedServer.map { "SFTP · \($0.host):\($0.port)" } ?? "添加并测试一台 SFTP 电脑")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("\(servers.count) 台")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text(String(localized: "settings.section.backupTo"))
                } footer: {
                    Text(String(localized: "settings.section.backupTo.footer"))
                }
                Section {
                    Toggle(isOn: $allowsCellularAccess) {
                        HStack(spacing: 12) {
                            SettingsSymbolBadge(symbol: "antenna.radiowaves.left.and.right", tint: .blue)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("允许使用移动数据")
                                Text("关闭时，备份、校验和连接测试仅在 Wi-Fi 下启动")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("网络")
                } footer: {
                    Text("仅 Wi-Fi 模式下没有 Wi-Fi 连接时，远程操作将无法开始。此设置不影响 iCloud 原片下载，后者的移动数据使用仍受 iOS 系统设置控制。")
                }
                Section {
                    Button(action: openSettings) {
                        HStack(spacing: 12) {
                            SettingsSymbolBadge(symbol: "photo.on.rectangle.angled", tint: .blue)
                            Text("照片权限")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(hasFullAccess ? "所有照片" : "需要完整权限")
                                .foregroundStyle(hasFullAccess ? Color.green : Color.orange)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text(String(localized: "settings.section.library"))
                } footer: {
                    Text(isScanning ? String(localized: "settings.section.library.footer.scanning") : String(localized: "settings.section.library.footer.idle"))
                }
                Section {
                    Toggle(isOn: $backupICloudFiles) {
                        HStack(spacing: 12) {
                            SettingsSymbolBadge(symbol: "icloud.and.arrow.down", tint: .teal)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("下载 iCloud 原图")
                                Text("备份时下载尚未存储在本机的照片与视频原件")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(String(localized: "settings.section.content"))
                } footer: {
                    Text(String(localized: "settings.section.content.footer"))
                }
                Section("诊断") {
                    NavigationLink {
                        ErrorLogView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsSymbolBadge(symbol: "exclamationmark.triangle", tint: .orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "settings.errorLog"))
                                Text("查看保存在本机的错误记录")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section("关于备份方式") {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("备份期间请让 App 保持在前台；备份运行时屏幕不会自动锁定。", systemImage: "sun.max")
                        Label("按整个系统图库备份，自定义相簿中的照片不会重复备份。", systemImage: "square.stack")
                        Label("只读取照片并写入你的电脑，不会新建或修改系统相簿。", systemImage: "shield")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(String(localized: "settings.navTitle"))
        }
    }

    private var permissionPage: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 22) {
                    Spacer(minLength: 22)

                    VStack(spacing: 0) {
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 72, height: 72)
                            .background(
                                LinearGradient(
                                    colors: [Color.cyan, Color.blue, Color.indigo],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                            )
                            .shadow(color: .cyan.opacity(0.24), radius: 18, y: 8)
                            .padding(.bottom, 22)

                        Text(String(localized: "permission.needsAccess"))
                            .font(.title2.weight(.heavy))
                            .multilineTextAlignment(.center)
                            .padding(.bottom, 10)

                        Text(permissionDescription)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 22)

                        VStack(alignment: .leading, spacing: 14) {
                            permissionReason(
                                title: String(localized: "permission.reason.scanTitle"),
                                detail: String(localized: "permission.reason.scanDetail")
                            )
                            Divider()
                            permissionReason(
                                title: String(localized: "permission.reason.cleanupTitle"),
                                detail: String(localized: "permission.reason.cleanupDetail")
                            )
                        }
                        .padding(16)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                        }
                        .padding(.bottom, 16)

                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(permissionWarningTitle)
                                    .font(.footnote.weight(.bold))
                                    .foregroundStyle(.red)
                                Text(String(localized: "permission.warning.detail"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2).fill(.red).frame(width: 3).padding(.vertical, 9)
                        }
                        .padding(.bottom, 22)

                        Button(action: primaryPermissionAction) {
                            Label(primaryPermissionTitle, systemImage: primaryPermissionSymbol)
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(
                                    LinearGradient(colors: [.cyan, .blue, .indigo], startPoint: .leading, endPoint: .trailing),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)

                        if authorization != .notDetermined {
                            Button {
                                Task { await refreshAuthorization() }
                            } label: {
                                Label(String(localized: "permission.button.recheck"), systemImage: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: 480)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.06), radius: 24, y: 10)

                    Spacer(minLength: 22)
                }
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var permissionDescription: String {
        switch authorization {
        case .limited:
            String(localized: "permission.desc.limited")
        case .denied, .restricted:
            String(localized: "permission.desc.denied")
        default:
            String(localized: "permission.desc.default")
        }
    }

    private var permissionWarningTitle: String {
        authorization == .limited ? String(localized: "permission.warning.limited") : String(localized: "permission.warning.needsFull")
    }

    private var primaryPermissionTitle: String {
        authorization == .notDetermined ? String(localized: "permission.button.requestAccess") : String(localized: "permission.button.openSettings")
    }

    private var primaryPermissionSymbol: String {
        authorization == .notDetermined ? "photo.badge.plus" : "gearshape.fill"
    }

    @ViewBuilder
    private func permissionReason(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.green)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.bold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func primaryPermissionAction() {
        if authorization == .notDetermined {
            Task { await requestAuthorization() }
        } else {
            openSettings()
        }
    }

    @MainActor private func refreshAuthorization() async {
        let interval = LaunchDiagnostics.begin("PhotoLibrary.AuthorizationRefresh")
        defer { LaunchDiagnostics.end("PhotoLibrary.AuthorizationRefresh", interval) }

        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        LaunchDiagnostics.log("Photo library authorization status: \(String(describing: authorization))")
        if authorization == .authorized {
            photoLibraryObserver.start { scanLibrary() }
        } else {
            photoLibraryObserver.stop()
        }
    }

    @MainActor private func requestAuthorization() async {
        let interval = LaunchDiagnostics.begin("PhotoLibrary.AuthorizationRequest")
        defer { LaunchDiagnostics.end("PhotoLibrary.AuthorizationRequest", interval) }
        LaunchDiagnostics.event("PhotoLibrary.AuthorizationRequest.Start")

        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        LaunchDiagnostics.log("Photo library authorization request result: \(String(describing: authorization))")
        if authorization == .authorized {
            photoLibraryObserver.start { scanLibrary() }
            scanLibrary()
        }
    }

    private func scanLibrary() {
        guard authorization == .authorized else { return }
        guard !backupCoordinator.hasPendingSaveRetry else {
            scanAfterDatabaseActivity = true
            return
        }
        guard !backupCoordinator.isRunning, !isReconciling else {
            scanAfterDatabaseActivity = true
            LaunchDiagnostics.event("PhotoLibrary.ScanDeferred")
            return
        }
        guard !isScanning else {
            scanAfterDatabaseActivity = true
            LaunchDiagnostics.event("PhotoLibrary.ScanAlreadyRunning")
            return
        }
        isScanning = true
        Task {
            let fullScanInterval = LaunchDiagnostics.begin("PhotoLibrary.FullScan")
            defer { LaunchDiagnostics.end("PhotoLibrary.FullScan", fullScanInterval) }
            LaunchDiagnostics.event("PhotoLibrary.FullScan.Start")

            let photoKitInterval = LaunchDiagnostics.begin("PhotoKit.FetchAndEnumerateAssets")
            let scanResult = await Task.detached(priority: .userInitiated) {
                let assets = PHAsset.fetchAssets(with: PHFetchOptions())
                var discovered: [DiscoveredPhotoAsset] = []
                discovered.reserveCapacity(assets.count)
                assets.enumerateObjects { asset, _, _ in
                    guard asset.mediaType == .video || asset.mediaType == .image else { return }
                    discovered.append(DiscoveredPhotoAsset(
                        localIdentifier: asset.localIdentifier,
                        mediaType: asset.mediaType.rawValue,
                        creationDate: asset.creationDate
                    ))
                }
                return discovered
            }.value
            LaunchDiagnostics.end("PhotoKit.FetchAndEnumerateAssets", photoKitInterval)

            LaunchDiagnostics.log("PhotoKit scan discovered \(scanResult.count) assets")
            let databaseSyncInterval = LaunchDiagnostics.begin("SwiftData.SynchronizeLibraryRecords")
            let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)
            do {
                try await libraryIndex.synchronizeRecords(with: scanResult)
                LaunchDiagnostics.end("SwiftData.SynchronizeLibraryRecords", databaseSyncInterval)
            } catch {
                LaunchDiagnostics.end("SwiftData.SynchronizeLibraryRecords", databaseSyncInterval)
                AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.libraryScan"), error: error)
                LaunchDiagnostics.log("Photo library database sync failed: \(String(describing: type(of: error)))")
                alertMessage = String(format: NSLocalizedString("alert.libraryScanError %@", comment: ""), error.localizedDescription)
            }
            isScanning = false
            if !didLogInitialLibraryScan {
                didLogInitialLibraryScan = true
                LaunchDiagnostics.event("PhotoLibrary.InitialScan.Finished")
            }
            refreshDashboardSummary(reason: "library-scan-finished")
            runDeferredLibraryScanIfNeeded()
        }
    }

    private func refreshDashboardSummary(reason: String) {
        guard !backupCoordinator.hasPendingSaveRetry else { return }
        let requestID = UUID()
        dashboardRequestID = requestID
        isLoadingDashboard = true
        let serverIdentifier = selectedServer?.credentialIdentifier
        let fingerprint = currentDestinationFingerprint
        let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)

        Task {
            let interval = LaunchDiagnostics.begin("SwiftData.LoadDashboardSummary")
            defer { LaunchDiagnostics.end("SwiftData.LoadDashboardSummary", interval) }
            LaunchDiagnostics.log("Dashboard summary started; reason=\(reason)")

            do {
                let summary = try await libraryIndex.dashboardSummary(
                    serverIdentifier: serverIdentifier,
                    destinationFingerprint: fingerprint
                )
                guard dashboardRequestID == requestID, !backupCoordinator.hasPendingSaveRetry else { return }
                dashboardSummary = summary
                isLoadingDashboard = false
                LaunchDiagnostics.log(
                    "Dashboard summary finished; assets=\(summary.assetCount), backedUp=\(summary.completedCount), pending=\(summary.pendingCount)"
                )
                if !didLogInitialDashboardSummary {
                    didLogInitialDashboardSummary = true
                    LaunchDiagnostics.event("DashboardSummary.InitialLoad.Completed")
                }
            } catch {
                guard dashboardRequestID == requestID else { return }
                AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupSummary"), error: error)
                isLoadingDashboard = false
                LaunchDiagnostics.log("Dashboard summary failed: \(String(describing: type(of: error)))")
                alertMessage = String(format: NSLocalizedString("alert.dashboardError %@", comment: ""), error.localizedDescription)
            }
        }
    }

    @MainActor private func runDeferredLibraryScanIfNeeded() {
        guard scanAfterDatabaseActivity,
              !isScanning,
              !isReconciling,
              !backupCoordinator.hasPendingSaveRetry,
              !backupCoordinator.isRunning else { return }
        scanAfterDatabaseActivity = false
        scanLibrary()
    }

    private func deleteCompletedAssets(_ identifiers: [String]) {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(result)
        } completionHandler: { success, error in
            Task { @MainActor in
                guard success else {
                    if let error {
                        AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.photoDeletion"), error: error)
                    }
                    alertMessage = error?.localizedDescription ?? String(localized: "alert.deletePermissionDenied")
                    return
                }
                let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)
                do {
                    try await libraryIndex.markLocallyDeleted(Set(identifiers))
                    cleanupRefreshToken += 1
                    refreshDashboardSummary(reason: "assets-deleted")
                    alertMessage = String(localized: "alert.deleteSuccess")
                } catch {
                    AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.photoDeletionRecordUpdate"), error: error)
                    alertMessage = String(format: NSLocalizedString("alert.deleteRecordError %@", comment: ""), error.localizedDescription)
                }
            }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct ErrorLogView: View {
    @State private var entries = AppErrorLogStore.shared.load()
    @State private var showingClearConfirmation = false
    @State private var clearError: String?

    var body: some View {
        List {
            if entries.isEmpty {
                ContentUnavailableView(
                    String(localized: "errorLog.empty"),
                    systemImage: "checkmark.circle",
                    description: Text(String(localized: "errorLog.empty.detail"))
                )
            } else {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(entry.category)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(entry.timestamp.formatted(date: .abbreviated, time: .standard))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "errorLog.navTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(String(localized: "errorLog.clear")) {
                    showingClearConfirmation = true
                }
                .disabled(entries.isEmpty)
            }
        }
        .confirmationDialog(
            String(localized: "errorLog.clearDialog.title"),
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "errorLog.clearDialog.confirm"), role: .destructive) {
                do {
                    try AppErrorLogStore.shared.clear()
                    entries = []
                } catch {
                    clearError = error.localizedDescription
                }
            }
            Button(String(localized: "errorLog.clearDialog.cancel"), role: .cancel) {}
        }
        .alert(
            String(localized: "errorLog.clearFailed"),
            isPresented: Binding(
                get: { clearError != nil },
                set: { if !$0 { clearError = nil } }
            )
        ) {
            Button(String(localized: "alert.ok"), role: .cancel) { clearError = nil }
        } message: {
            Text(clearError ?? "")
        }
        .onAppear {
            entries = AppErrorLogStore.shared.load()
        }
    }
}

private struct SettingsSymbolBadge: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(tint, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct CleanupPage: View {
    @Environment(\.modelContext) private var modelContext
    let serverIdentifier: String?
    let destinationFingerprint: String?
    let refreshToken: Int
    let onDeleteRequest: ([String]) -> Void

    @State private var assets: [CleanupAssetSnapshot] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var activeFilter: CleanupFilter = .all
    @State private var selectedIdentifiers = Set<String>()
    @State private var pendingIdentifiers: [String] = []
    @State private var showingDeleteConfirmation = false
    @State private var shouldContinueDelete = false

    private var loadKey: String {
        "\(serverIdentifier ?? "")|\(destinationFingerprint ?? "")|\(refreshToken)"
    }

    private var availableYears: [Int] {
        Array(Set(assets.compactMap { $0.creationDate.map { Calendar.current.component(.year, from: $0) } }))
            .sorted(by: >)
    }

    private var filteredAssets: [CleanupAssetSnapshot] {
        assets.filter { asset in
            switch activeFilter {
            case .all:
                return true
            case .year(let year):
                return asset.creationDate.map { Calendar.current.component(.year, from: $0) == year } ?? false
            case .videos:
                return asset.mediaType == PHAssetMediaType.video.rawValue
            case .largeFiles:
                return asset.totalBytes >= 100 * 1024 * 1024
            }
        }
    }

    private var selectedAssets: [CleanupAssetSnapshot] {
        assets.filter { selectedIdentifiers.contains($0.localIdentifier) }
    }

    private var groupedAssets: [CleanupMonthGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filteredAssets) { asset -> Date? in
            guard let date = asset.creationDate else { return nil }
            return calendar.dateInterval(of: .month, for: date)?.start
        }

        return grouped.map { month, monthAssets in
            let title: String
            if let month {
                title = month.formatted(.dateTime.year().month(.wide))
            } else {
                title = String(localized: "cleanup.monthGroup.unknownDate")
            }
            return CleanupMonthGroup(
                id: month?.timeIntervalSince1970.description ?? "unknown",
                title: title,
                month: month,
                assets: monthAssets.sorted {
                    if $0.creationDate != $1.creationDate {
                        return ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast)
                    }
                    return $0.localIdentifier < $1.localIdentifier
                }
            )
        }
        .sorted {
            switch ($0.month, $1.month) {
            case let (left?, right?): return left > right
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return false
            }
        }
    }

    private var totalBytes: Int64 {
        assets.reduce(Int64(0)) { $0 + $1.totalBytes }
    }

    private var selectedBytes: Int64 {
        selectedAssets.reduce(Int64(0)) { $0 + $1.totalBytes }
    }

    private var pendingBytes: Int64 {
        let identifiers = Set(pendingIdentifiers)
        return assets.filter { identifiers.contains($0.localIdentifier) }
            .reduce(Int64(0)) { $0 + $1.totalBytes }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(String(localized: "cleanup.navTitle"))
                        .font(.largeTitle.bold())
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                        Text(String(localized: "cleanup.iCloudWarning"))
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 12)

                if isLoading {
                    ProgressView(String(localized: "cleanup.loading"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView(String(localized: "cleanup.loadError"), systemImage: "exclamationmark.triangle", description: Text(loadError))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if assets.isEmpty {
                    ContentUnavailableView(String(localized: "cleanup.empty"), systemImage: "checkmark.icloud", description: Text(String(localized: "cleanup.empty.detail")))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(String(format: NSLocalizedString("cleanup.totalBytes %@", comment: ""), ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)))
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .contentTransition(.numericText())
                            Text(String(format: NSLocalizedString("cleanup.assetCount %lld", comment: ""), Int64(assets.count)))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    filterChip(String(localized: "cleanup.filter.all"), filter: .all)
                                    ForEach(availableYears, id: \.self) { year in
                                        filterChip(String(year), filter: .year(year))
                                    }
                                    filterChip(String(localized: "cleanup.filter.videos"), filter: .videos)
                                    filterChip(String(localized: "cleanup.filter.large"), filter: .largeFiles)
                                }
                                .padding(.vertical, 2)
                            }

                            if filteredAssets.isEmpty {
                                ContentUnavailableView(String(localized: "cleanup.noMatch"), systemImage: "line.3.horizontal.decrease.circle")
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 32)
                            } else {
                                LazyVStack(alignment: .leading, spacing: 14) {
                                    ForEach(groupedAssets) { group in
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack(alignment: .firstTextBaseline) {
                                                Text(group.title).font(.headline)
                                                Spacer()
                                                Text(String(format: NSLocalizedString("cleanup.monthGroup.title %lld %@", comment: ""), Int64(group.assets.count), ByteCountFormatter.string(fromByteCount: group.totalBytes, countStyle: .file)))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }

                                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                                                ForEach(group.assets) { asset in
                                                    CleanupAssetCell(
                                                        asset: asset,
                                                        isSelected: selectedIdentifiers.contains(asset.localIdentifier)
                                                    ) {
                                                        toggleSelection(for: asset)
                                                    }
                                                }
                                            }
                                            .padding(.horizontal, -16)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !assets.isEmpty && loadError == nil && !isLoading {
                    cleanupFooter
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingDeleteConfirmation, onDismiss: {
                guard shouldContinueDelete else { return }
                shouldContinueDelete = false
                onDeleteRequest(pendingIdentifiers)
            }) {
                CleanupDeleteConfirmationSheet(
                    itemCount: pendingIdentifiers.count,
                    totalBytes: pendingBytes
                ) {
                    shouldContinueDelete = true
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .task(id: loadKey) {
            await loadAssets()
        }
    }

    private var cleanupFooter: some View {
        VStack(spacing: 10) {
            HStack {
                Text(String(format: NSLocalizedString("cleanup.footer.selected %lld %@", comment: ""), Int64(selectedAssets.count), ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file)))
                    .font(.subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                Button(String(localized: "cleanup.footer.deleteSelected"), role: .destructive) {
                    requestDelete(selectedAssets.map(\.localIdentifier))
                }
                .disabled(selectedIdentifiers.isEmpty)
            }

            Button(role: .destructive) {
                requestDelete(assets.map(\.localIdentifier))
            } label: {
                Label(String(localized: "cleanup.footer.deleteAll"), systemImage: "trash")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundStyle(.white)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    private func filterChip(_ title: String, filter: CleanupFilter) -> some View {
        let isActive = activeFilter == filter
        return Button {
            activeFilter = filter
        } label: {
            Text(title)
                .font(.subheadline.weight(isActive ? .semibold : .regular))
                .padding(.horizontal, 13)
                .frame(height: 32)
                .background(isActive ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(isActive ? Color(uiColor: .systemBackground) : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func toggleSelection(for asset: CleanupAssetSnapshot) {
        if !selectedIdentifiers.insert(asset.localIdentifier).inserted {
            selectedIdentifiers.remove(asset.localIdentifier)
        }
    }

    private func requestDelete(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        pendingIdentifiers = identifiers
        showingDeleteConfirmation = true
    }

    @MainActor
    private func loadAssets() async {
        isLoading = true
        loadError = nil
        let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)
        do {
            assets = try await libraryIndex.cleanupAssets(
                serverIdentifier: serverIdentifier,
                destinationFingerprint: destinationFingerprint
            )
            selectedIdentifiers.formIntersection(Set(assets.map(\.localIdentifier)))
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.cleanupListLoad"), error: error)
            loadError = error.localizedDescription
        }
        isLoading = false
    }
}

private enum CleanupFilter: Equatable {
    case all
    case year(Int)
    case videos
    case largeFiles
}

private struct CleanupMonthGroup: Identifiable {
    let id: String
    let title: String
    let month: Date?
    let assets: [CleanupAssetSnapshot]

    var totalBytes: Int64 {
        assets.reduce(Int64(0)) { $0 + $1.totalBytes }
    }
}

private struct CleanupAssetCell: View {
    let asset: CleanupAssetSnapshot
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomTrailing) {
                CleanupThumbnail(localIdentifier: asset.localIdentifier, isVideo: asset.mediaType == PHAssetMediaType.video.rawValue)
                    .aspectRatio(1, contentMode: .fit)

                if asset.mediaType == PHAssetMediaType.video.rawValue {
                    Image(systemName: "video.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(6)
                }

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(isSelected ? .white : .white, isSelected ? .blue : .black.opacity(0.25))
                    .shadow(color: .black.opacity(0.25), radius: 2)
                    .padding(5)
            }
            .overlay {
                if isSelected {
                    Color.white.opacity(0.22)
                }
            }
            .clipShape(Rectangle())
            .accessibilityLabel(asset.mediaType == PHAssetMediaType.video.rawValue ? String(localized: "cleanup.cell.a11y.video") : String(localized: "cleanup.cell.a11y.photo"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .buttonStyle(.plain)
    }
}

private struct CleanupThumbnail: View {
    let localIdentifier: String
    let isVideo: Bool

    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private let manager = PHCachingImageManager()

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: isVideo ? "video" : "photo")
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .onAppear(perform: loadThumbnail)
            .onDisappear {
                if requestID != PHInvalidImageRequestID {
                    manager.cancelImageRequest(requestID)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func loadThumbnail() {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let photoAsset = result.firstObject else { return }

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        requestID = manager.requestImage(
            for: photoAsset,
            targetSize: CGSize(width: 320, height: 320),
            contentMode: .aspectFill,
            options: options
        ) { result, _ in
            guard let result else { return }
            Task { @MainActor in image = result }
        }
    }
}

private struct CleanupDeleteConfirmationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let itemCount: Int
    let totalBytes: Int64
    let onContinue: () -> Void

    @State private var isConfirmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Capsule()
                .fill(Color(uiColor: .tertiaryLabel))
                .frame(width: 36, height: 5)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 4)

            Text(String(localized: "deleteConfirm.title"))
                .font(.title3.bold())
                .fixedSize(horizontal: false, vertical: true)

            Text(String(localized: "deleteConfirm.body"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text(String(localized: "deleteConfirm.will.label"))
                Spacer()
                Text(String(format: NSLocalizedString("deleteConfirm.will.value %lld %@", comment: ""), Int64(itemCount), ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)))
                    .fontWeight(.semibold)
            }
            .font(.subheadline)
            .padding(.vertical, 4)

            Button {
                isConfirmed.toggle()
            } label: {
                Label(
                    String(localized: "deleteConfirm.checkbox"),
                    systemImage: isConfirmed ? "checkmark.square.fill" : "square"
                )
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isConfirmed ? .isSelected : [])

            Button {
                dismiss()
                onContinue()
            } label: {
                Text(String(localized: "deleteConfirm.proceed"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundStyle(.white)
                    .background(isConfirmed ? Color.red : Color.gray, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .disabled(!isConfirmed)

            Button(String(localized: "deleteConfirm.cancel")) { dismiss() }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 4)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
}

private struct LaunchSplashView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false
    @State private var isOrbiting = false

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.blue.opacity(0.13), Color.blue.opacity(0)],
                        center: .center,
                        startRadius: 16,
                        endRadius: 230
                    )
                )
                .frame(width: 460, height: 460)
                .offset(x: 125, y: -205)
                .accessibilityHidden(true)

            VStack(spacing: 30) {
                ZStack {
                    Circle()
                        .fill(Color.blue.opacity(0.06))
                        .frame(width: 206, height: 206)
                        .scaleEffect(isPulsing ? 1.04 : 0.94)

                    Circle()
                        .trim(from: 0.08, to: 0.88)
                        .stroke(
                            AngularGradient(
                                colors: [.blue.opacity(0.08), .cyan.opacity(0.75), .blue.opacity(0.08)],
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .frame(width: 184, height: 184)
                        .rotationEffect(.degrees(isOrbiting ? 360 : 0))

                    RoundedRectangle(cornerRadius: 25, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .frame(width: 104, height: 114)
                        .rotationEffect(.degrees(-9))
                        .offset(x: -23, y: -4)
                        .shadow(color: .black.opacity(0.07), radius: 12, y: 7)

                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.27, green: 0.67, blue: 1), Color(red: 0.25, green: 0.40, blue: 0.92)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 112, height: 120)
                        .overlay {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 48, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .rotationEffect(.degrees(isPulsing ? -3 : 3))
                        .offset(x: -8, y: -8)
                        .shadow(color: .blue.opacity(0.22), radius: 18, y: 10)

                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.blue)
                        .frame(width: 32, height: 32)
                        .background(Color(uiColor: .systemBackground), in: Circle())
                        .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
                        .offset(x: isPulsing ? 39 : 31, y: isPulsing ? 23 : 34)

                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 62, height: 62)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.22, green: 0.75, blue: 0.72), Color(red: 0.14, green: 0.57, blue: 0.59)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: Circle()
                        )
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 4))
                        .shadow(color: .teal.opacity(0.2), radius: 12, y: 7)
                        .offset(x: 62, y: 57)
                }
                .frame(width: 240, height: 230)
                .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text(String(localized: "launch.title"))
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                    Text(String(localized: "launch.subtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 9) {
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { index in
                            Capsule()
                                .fill(Color.blue.opacity(isPulsing ? 0.8 : 0.3))
                                .frame(width: isPulsing && index == 1 ? 14 : 6, height: 6)
                                .animation(
                                    .easeInOut(duration: 0.75)
                                        .repeatForever(autoreverses: true)
                                        .delay(Double(index) * 0.14),
                                    value: isPulsing
                                )
                        }
                    }
                    Text(String(localized: "launch.preparing"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "launch.preparing"))
            }
            .padding(.bottom, 30)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.55).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
            withAnimation(.linear(duration: 10).repeatForever(autoreverses: false)) {
                isOrbiting = true
            }
        }
    }
}

@MainActor
private final class PhotoLibraryChangeObserver: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private var isRegistered = false
    private var onChange: (() -> Void)?

    func start(onChange: @escaping () -> Void) {
        self.onChange = onChange
        guard !isRegistered else { return }
        let interval = LaunchDiagnostics.begin("PhotoLibrary.RegisterChangeObserver")
        defer { LaunchDiagnostics.end("PhotoLibrary.RegisterChangeObserver", interval) }
        PHPhotoLibrary.shared().register(self)
        isRegistered = true
        LaunchDiagnostics.event("PhotoLibrary.ChangeObserver.Registered")
    }

    func stop() {
        guard isRegistered else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        isRegistered = false
        onChange = nil
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            LaunchDiagnostics.event("PhotoLibrary.ChangeObserved")
            self?.onChange?()
        }
    }
}

private struct GalleryEntry: Identifiable {
    let asset: PHAsset
    let isBackedUp: Bool
    var id: String { asset.localIdentifier }
}

private struct GalleryPreviewView: View {
    @Environment(\.modelContext) private var modelContext
    let serverIdentifier: String?
    let destinationFingerprint: String?
    @State private var entries: [GalleryEntry] = []
    @State private var selectedEntry: GalleryEntry?
    @State private var isLoading = true
    @State private var loadError: String?
    private let columns = [GridItem(.adaptive(minimum: 105), spacing: 3)]

    var body: some View {
        Group {
            if isLoading {
                ProgressView("正在读取照片与视频…")
            } else if let loadError {
                ContentUnavailableView("无法读取备份状态", systemImage: "exclamationmark.triangle", description: Text(loadError))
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
        .task { await loadAssets() }
        .sheet(item: $selectedEntry) { entry in
            GalleryDetailView(entry: entry)
        }
    }

    private func loadAssets() async {
        let libraryIndex = BackupLibraryIndex(modelContainer: modelContext.container)
        let backedUpIdentifiers: Set<String>
        do {
            backedUpIdentifiers = try await libraryIndex.backedUpIdentifiers(
                serverIdentifier: serverIdentifier,
                destinationFingerprint: destinationFingerprint
            )
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.libraryBrowse"), error: error)
            loadError = error.localizedDescription
            isLoading = false
            return
        }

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
    @AppStorage("allowsCellularAccess") private var allowsCellularAccess = false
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
        Form {
            Section {
                TextField("例如：家里的 Mac", text: $server.name)
                    .textContentType(.name)
            } header: {
                Label("电脑名称", systemImage: "desktopcomputer")
            } footer: {
                Text("方便你在备份时快速识别目标电脑。")
            }

            Section {
                TextField("IP 地址或域名", text: $server.host)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("22", value: $server.port, format: .number)
                    .keyboardType(.numberPad)
                TextField("SFTP 用户名", text: $server.username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField(hasLoadedPassword ? "留空以保留已保存密码" : "SFTP 登录密码", text: $password)
                    .textContentType(.password)
            } header: {
                Label("SFTP 登录信息", systemImage: "lock.shield")
            } footer: {
                Text("密码会安全保存在 iPhone 钥匙串中。默认端口为 22。")
            }

            Section {
                TextField("例如：iPhoneBackup", text: $server.basePath)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Label("备份目录", systemImage: "folder")
            } footer: {
                Text("相对于 SFTP 用户主目录；留空则使用主目录。测试连接会验证此目录的读写权限。")
            }

            Section {
                if let connectionResult {
                    Label {
                        Text(connectionResult)
                            .font(.footnote)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: isPositiveResult(connectionResult) ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(isPositiveResult(connectionResult) ? .green : .red)
                    }
                } else {
                    Label("测试会验证登录、目录创建、文件读写和删除。", systemImage: "checkmark.shield")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Label("连接测试", systemImage: "network")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    Task { await testConnection() }
                } label: {
                    if isTesting {
                        HStack(spacing: 8) { ProgressView(); Text("正在测试") }
                            .frame(maxWidth: .infinity)
                    } else {
                        Label("测试连接", systemImage: "network")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isTesting || !canTestConnection)

                Button(action: saveConfiguration) {
                    Label("保存", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTesting || !canSaveConfiguration)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(.bar)
        }
        .task { loadSavedPassword() }
    }

    private var hasHostAndUsername: Bool {
        !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !server.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canTestConnection: Bool {
        hasHostAndUsername && !password.isEmpty
    }

    private var canSaveConfiguration: Bool {
        hasHostAndUsername && (!isNew || !password.isEmpty)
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
            connectionResult = String(localized: "serverEditor.saved")
            onSaved?()
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.serverConfigSave"), error: error)
            connectionResult = String(format: NSLocalizedString("serverEditor.saveFailed %@", comment: ""), error.localizedDescription)
        }
    }

    @MainActor private func testConnection() async {
        isTesting = true
        connectionResult = nil
        do {
            let secret = password.isEmpty
                ? try KeychainCredentialStore.password(account: server.credentialIdentifier)
                : password
            guard let secret, !secret.isEmpty else { throw SFTPConnectionService.SFTPConnectionError.missingCredentials }
            let details = SFTPConnectionDetails(
                host: server.host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: server.port,
                username: server.username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: secret,
                basePath: server.basePath,
                allowsCellularAccess: allowsCellularAccess
            )
            connectionResult = try await SFTPConnectionService.test(details: details)
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.sftpConnectionTest"), error: error)
            connectionResult = String(format: NSLocalizedString("serverEditor.connectionFailed %@", comment: ""), error.localizedDescription)
        }
        isTesting = false
    }

    private func isPositiveResult(_ value: String) -> Bool {
        value.hasPrefix(String(localized: "sftp.testSuccessPrefix"))
            || value == String(localized: "serverEditor.saved")
    }
}

private struct BackupStatusFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = .infinity

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct BackupStatusPanel: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var progress: BackupProgressState
    let server: ServerConfiguration?
    let serverCount: Int
    let isLoadingDashboard: Bool
    let pendingCount: Int
    let isReconciling: Bool
    let backupButtonHint: String
    let onChooseDestination: () -> Void
    let onBeginBackup: () -> Void
    let onRetrySave: () -> Void
    let onShowPowerSaving: () -> Void
    let onStopBackup: () -> Void

    private var processedCount: Int { progress.finishedCount + progress.failedCount }
    private var progressPercent: Int { Int(progress.overallProgress * 100) }
    private var remainingCount: Int { max(0, progress.totalCount - processedCount) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: onChooseDestination) {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .frame(width: 42, height: 42)
                        .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "statusPanel.backupTo"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(coordinator.isRunning ? progress.destinationName : (server?.name ?? String(localized: "statusPanel.addComputer")))
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(destinationDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if serverCount > 1 {
                        Text("\(serverCount) 台")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if coordinator.isRunning || coordinator.isFinished {
                sessionProgress
            }

            HStack(spacing: 10) {
                if coordinator.isRunning {
                    Button {
                        Task {
                            if coordinator.isPaused { await coordinator.resumeSync() }
                            else { await coordinator.pauseSync() }
                        }
                    } label: {
                        Label(
                            coordinator.isPaused ? String(localized: "statusPanel.btn.resume") : String(localized: "statusPanel.btn.pause"),
                            systemImage: coordinator.isPaused ? "play.fill" : "pause.fill"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)

                    if coordinator.isPaused {
                        Button(action: onStopBackup) {
                            Image(systemName: "stop.fill")
                                .font(.headline)
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .accessibilityLabel(String(localized: "statusPanel.btn.stopA11y"))
                    } else {
                        Button(action: onShowPowerSaving) {
                            Image(systemName: "moon.zzz")
                                .font(.headline)
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .accessibilityLabel(String(localized: "statusPanel.btn.powerSavingA11y"))
                    }
                } else if coordinator.hasPendingSaveRetry {
                    Button(action: onRetrySave) {
                        Label(String(localized: "statusPanel.btn.retrySave"), systemImage: "arrow.clockwise")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                } else {
                    Button(action: onBeginBackup) {
                        Label(
                            isLoadingDashboard || pendingCount == 0 ? String(localized: "statusPanel.btn.noPending") : String(localized: "statusPanel.btn.startBackup"),
                            systemImage: "arrow.up.to.line"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(isLoadingDashboard || pendingCount == 0 || isReconciling)
                }
            }

            if !coordinator.isRunning {
                Text(backupButtonHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private var sessionProgress: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Label(statusTitle, systemImage: statusSymbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusTint)
                Spacer()
                Text("\(progressPercent)%")
                    .font(.system(size: 38, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            ProgressView(value: progress.overallProgress)
                .tint(coordinator.isPaused ? .orange : .blue)
                .scaleEffect(x: 1, y: 1.5, anchor: .center)

            HStack {
                Text(String(format: NSLocalizedString("statusPanel.progress.done %lld %lld", comment: ""), Int64(processedCount), Int64(progress.totalCount)))
                Spacer()
                Text(String(format: NSLocalizedString("statusPanel.progress.remaining %lld", comment: ""), Int64(remainingCount)))
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 11) {
                    Image(systemName: progress.currentItem.contains(String(localized: "asset.video")) ? "video.fill" : "photo.fill")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .frame(width: 40, height: 40)
                        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(progress.currentItem.isEmpty ? (coordinator.isFinished ? String(localized: "statusPanel.currentItem.finished") : String(localized: "statusPanel.currentItem.preparing")) : progress.currentItem)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if !progress.currentResource.isEmpty {
                            Text(progress.currentResource)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                    if progress.currentAssetBytes > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: progress.currentAssetBytes, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                ZStack(alignment: .topLeading) {
                    if coordinator.isPaused {
                        Label(String(localized: "statusPanel.resumeHint"), systemImage: "pause.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if progress.phase == .fetchingFromICloud {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: progress.currentResourceProgress)
                                .tint(.orange)
                            HStack {
                                Text(String(localized: "statusPanel.iCloudProgress.label"))
                                Spacer()
                                Text("\(Int(progress.currentResourceProgress * 100))%")
                                    .monospacedDigit()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } else if progress.phase == .uploading {
                        Label(String(localized: "statusPanel.uploadingLabel"), systemImage: "arrow.up.to.line.compact")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 24, alignment: .topLeading)
            }

            HStack(spacing: 0) {
                metric(title: String(localized: "statusPanel.metric.uploaded"), value: ByteCountFormatter.string(fromByteCount: progress.bytesSent, countStyle: .file), symbol: "arrow.up.circle.fill", tint: .blue)
                metric(title: String(localized: "statusPanel.metric.speed"), value: String(format: NSLocalizedString("statusPanel.metric.speed.value %@", comment: ""), ByteCountFormatter.string(fromByteCount: progress.speedBytesPerSecond, countStyle: .file)), symbol: "speedometer", tint: .purple)
                metric(title: String(localized: "statusPanel.metric.failed"), value: "\(progress.failedCount)", symbol: "exclamationmark.circle.fill", tint: progress.failedCount > 0 ? .orange : .secondary)
            }
            .padding(.vertical, 10)
            .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

            if let errorMessage = progress.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var statusTitle: String {
        if coordinator.isPaused { return String(localized: "statusPanel.status.paused") }
        if coordinator.hasPendingSaveRetry { return String(localized: "statusPanel.status.saveFailed") }
        if coordinator.isStopped { return String(localized: "statusPanel.status.stopped") }
        if coordinator.isFinished { return progress.failedCount == 0 ? String(localized: "statusPanel.status.completed") : String(localized: "statusPanel.status.completedWithFailures") }
        return String(localized: "statusPanel.status.inProgress")
    }

    private var destinationDescription: String {
        if coordinator.isRunning {
            return "SFTP · \(progress.destinationAddress)"
        }
        return server.map { "SFTP · \($0.host):\($0.port)" } ?? String(localized: "statusPanel.noServerDesc")
    }

    private var statusSymbol: String {
        if coordinator.isPaused { return "pause.circle.fill" }
        if coordinator.hasPendingSaveRetry { return "exclamationmark.triangle.fill" }
        if coordinator.isStopped { return "stop.circle.fill" }
        if coordinator.isFinished { return progress.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill" }
        return "arrow.up.circle.fill"
    }

    private var statusTint: Color {
        if coordinator.isPaused { return .orange }
        if coordinator.hasPendingSaveRetry { return .red }
        if coordinator.isStopped { return .secondary }
        if coordinator.isFinished { return progress.failedCount == 0 ? .green : .orange }
        return .blue
    }

    private func metric(title: String, value: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(tint)
            Text(value).font(.caption.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct BackupLibraryOverview: View {
    let summary: BackupDashboardSummary
    let isLoading: Bool
    let serverIdentifier: String?
    let destinationFingerprint: String?

    private var completionFraction: Double {
        guard summary.assetCount > 0 else { return 0 }
        return Double(summary.completedCount) / Double(summary.assetCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "library.navTitle"))
                .font(.title2.bold())
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(isLoading ? "…" : "\(summary.completedCount)")
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText())
                    Text(isLoading ? "…" : "/ \(summary.assetCount) " + String(localized: "library.backedUp"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                ProgressView(value: completionFraction)
                    .tint(.blue)
                    .scaleEffect(x: 1, y: 1.5, anchor: .center)

                HStack(spacing: 18) {
                    legend(title: String(localized: "library.backedUp"), count: summary.completedCount, tint: .blue)
                    legend(title: String(localized: "library.pending"), count: summary.pendingCount, tint: Color(uiColor: .tertiaryLabel))
                }

                Divider()

                HStack {
                    Label(String(localized: "library.photos"), systemImage: "photo")
                    Spacer()
                    Text(isLoading ? "…" : "\(max(0, summary.assetCount - summary.videoCount))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)

                Divider()

                HStack {
                    Label(String(localized: "library.videos"), systemImage: "video")
                    Spacer()
                    Text(isLoading ? "…" : "\(summary.videoCount)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)

                Divider()

                NavigationLink {
                    GalleryPreviewView(
                        serverIdentifier: serverIdentifier,
                        destinationFingerprint: destinationFingerprint
                    )
                } label: {
                    HStack {
                        Text(String(localized: "library.browse"))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            }
            .padding(18)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
        }
    }

    private func legend(title: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
            Text(title)
                .foregroundStyle(.secondary)
            Text(isLoading ? "…" : "\(count)")
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .font(.caption)
    }
}

private struct BackupRemoteActionsSection: View {
    let serverCount: Int
    let isReconciling: Bool
    let isScanning: Bool
    let isBackingUp: Bool
    let selectedServerExists: Bool
    let progress: Int
    let total: Int
    let message: String?
    let onReconcile: () -> Void
    let onCancelReconciliation: () -> Void
    let onChooseDestination: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "remoteActions.navTitle"))
                .font(.title2.bold())
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button(action: onReconcile) {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.shield")
                                .font(.title3)
                                .foregroundStyle(.blue)
                                .frame(width: 34, height: 34)
                                .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(isReconciling ? String(localized: "remoteActions.verifying") : String(localized: "remoteActions.verify"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(isReconciling
                                     ? String(format: NSLocalizedString("remoteActions.verifyingDetail %lld %lld", comment: ""), Int64(progress), Int64(total))
                                     : String(localized: "remoteActions.verifyDetail"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if isReconciling {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isReconciling || isScanning || isBackingUp || !selectedServerExists)

                    if isReconciling {
                        Button(String(localized: "remoteActions.cancel"), action: onCancelReconciliation)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .padding(.trailing, 16)
                            .accessibilityLabel(String(localized: "remoteActions.cancel.a11y"))
                    }
                }

                Divider().padding(.leading, 62)

                Button(action: onChooseDestination) {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.title3)
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                        Text(String(localized: "remoteActions.changeComputer"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        if serverCount > 0 {
                            Text(String(format: NSLocalizedString("settings.serverCount %lld", comment: ""), Int64(serverCount)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(message.hasPrefix(String(format: NSLocalizedString("reconcile.failed %@", comment: ""), "").trimmingCharacters(in: .whitespaces)) || message == String(localized: "reconcile.noPassword") ? Color.red : Color.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }
}

private struct BackupPowerSavingView: View {
    @ObservedObject var coordinator: BackupCoordinator
    @ObservedObject var progress: BackupProgressState
    let onClose: () -> Void

    @State private var previousBrightness: CGFloat?
    @State private var displayScreen: UIScreen?
    @State private var statusPosition = CGPoint(x: 0.5, y: 0.5)

    private var processedCount: Int { progress.finishedCount + progress.failedCount }

    var body: some View {
        GeometryReader { geometry in
            let contentWidth = min(geometry.size.width - 48, 360)
            let horizontalTravel = max((geometry.size.width - contentWidth) / 2 - 12, 0)
            let verticalTravel = max((geometry.size.height - 230) / 2 - 12, 0)

            VStack(spacing: 0) {
                Image(systemName: coordinator.isPaused ? "pause.circle" : coordinator.isFinished ? "checkmark.circle" : "arrow.up.circle")
                    .font(.system(size: 44, weight: .light))
                Text(progress.phase.localizedDescription)
                    .font(.title3.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.top, 14)
                Text("\(processedCount) / \(progress.totalCount) 项 · \(Int(progress.overallProgress * 100))%")
                    .font(.subheadline.monospacedDigit())
                    .padding(.top, 8)
                ProgressView(value: progress.overallProgress)
                    .tint(.white)
                    .padding(.horizontal, 24)
                    .padding(.top, 22)
                Text("已上传 \(ByteCountFormatter.string(fromByteCount: progress.bytesSent, countStyle: .file))")
                    .font(.caption.monospacedDigit())
                    .padding(.top, 18)
            }
            .foregroundStyle(.white)
            .frame(width: contentWidth, height: 230)
            .position(
                x: geometry.size.width / 2 + (statusPosition.x * 2 - 1) * horizontalTravel,
                y: geometry.size.height / 2 + (statusPosition.y * 2 - 1) * verticalTravel
            )
            .onAppear {
                displayScreen = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first(where: { $0.activationState == .foregroundActive })?
                    .screen
                previousBrightness = displayScreen?.brightness
                displayScreen?.brightness = 0
                UIApplication.shared.isIdleTimerDisabled = true
                randomizeStatusPosition()
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1)) {
                        randomizeStatusPosition()
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onClose)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear {
            if let previousBrightness {
                displayScreen?.brightness = previousBrightness
            }
            UIApplication.shared.isIdleTimerDisabled = coordinator.isRunning && !coordinator.isPaused
        }
    }

    private func randomizeStatusPosition() {
        statusPosition = CGPoint(x: .random(in: 0...1), y: .random(in: 0...1))
    }
}

private struct RemoteServerManagerView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ServerConfiguration.name) private var servers: [ServerConfiguration]
    @AppStorage("selectedBackupServerID") private var selectedServerID = ""
    @State private var showingAddServer = false
    let onDestinationChanged: (String) -> Void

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
                                ServerConfigurationForm(server: server, onSaved: {
                                    onDestinationChanged(server.credentialIdentifier)
                                })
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
                                let changed = selectedServerID != server.credentialIdentifier
                                selectedServerID = server.credentialIdentifier
                                if changed { onDestinationChanged(server.credentialIdentifier) }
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
                    onDestinationChanged(selectedServerID)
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
        ServerEditor(server: server, onCreate: onCreate) {
            onSaved?()
            dismiss()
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
