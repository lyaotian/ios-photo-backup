import Foundation
import Combine
import Photos
import SwiftData
import UniformTypeIdentifiers

@MainActor
final class BackupProgressState: ObservableObject {
    @Published fileprivate(set) var phase: BackupPhase = .idle
    @Published fileprivate(set) var currentItem = ""
    @Published fileprivate(set) var currentResource = ""
    @Published fileprivate(set) var totalCount = 0
    @Published fileprivate(set) var finishedCount = 0
    @Published fileprivate(set) var failedCount = 0
    @Published fileprivate(set) var currentResourceProgress = 0.0
    @Published fileprivate(set) var bytesSent: Int64 = 0
    fileprivate(set) var currentAssetBytes: Int64 = 0
    @Published fileprivate(set) var speedBytesPerSecond: Int64 = 0
    @Published fileprivate(set) var destinationName = ""
    @Published fileprivate(set) var destinationAddress = ""
    @Published fileprivate(set) var errorMessage: String?

    var overallProgress: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, Double(finishedCount + failedCount) / Double(totalCount))
    }
}

@MainActor
final class BackupCoordinator: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published private(set) var isFinished = false
    @Published private(set) var isStopped = false
    @Published private(set) var hasPendingSaveRetry = false
    let progress = BackupProgressState()

    private let streamer = PhotoResourceStreamer()
    private let photoLibrary = PHAssetResourceManager.default()
    private var pauseGate = BackupPauseGate()
    private var pendingRecordUpdates: [PendingRecordUpdate] = []
    private var pendingSaveContext: ModelContext?
    private var phaseBeforePause: BackupPhase = .idle
    private var lastSpeedSampleAt = Date()
    private var lastSpeedSampleBytes: Int64 = 0

    private struct BackupPersistenceError: LocalizedError {
        let underlyingError: Error

        var errorDescription: String? {
            String(format: NSLocalizedString("backup.persistenceError %@", comment: ""), underlyingError.localizedDescription)
        }
    }

    private enum UploadOutcome {
        case completed(bytes: Int64)
        case failed(message: String)
    }

    private struct PendingRecordUpdate {
        let record: BackupRecord
        let serverBackupState: ServerBackupState
        let insertStateOnSuccess: Bool
        let outcome: UploadOutcome
    }

    func pauseSync() async {
        guard isRunning, !isPaused else { return }
        isPaused = true
        phaseBeforePause = progress.phase
        progress.phase = .paused
        await pauseGate.pause()
    }

    func resumeSync() async {
        guard isRunning, isPaused else { return }
        await pauseGate.resume()
        isPaused = false
        progress.phase = phaseBeforePause
    }

    func stopSync() async {
        guard isRunning else { return }
        isPaused = false
        await pauseGate.resume()
    }

    func start(
        records: [BackupRecord],
        serverBackupStates: [ServerBackupState],
        details: SFTPConnectionDetails,
        destinationName: String,
        serverIdentifier: String,
        destinationFingerprint: String,
        allowICloudDownload: Bool,
        context: ModelContext
    ) async {
        guard !isRunning, !hasPendingSaveRetry else { return }
        reset()
        isRunning = true
        progress.destinationName = destinationName
        progress.destinationAddress = "\(details.host):\(details.port)"
        let verifiedIdentifiers = Set(serverBackupStates
            .filter { $0.serverIdentifier == serverIdentifier && $0.isBackedUp && $0.destinationFingerprint == destinationFingerprint }
            .map(\.assetIdentifier))
        let queue = BackupPlanning.queue(records, backedUpIdentifiers: verifiedIdentifiers)
        progress.totalCount = queue.count
        guard !queue.isEmpty else {
            progress.phase = .noPendingItems
            isRunning = false
            isFinished = true
            return
        }

        let client = SFTPRemoteStorageClient(details: details)
        var statesByAsset = Dictionary(
            uniqueKeysWithValues: serverBackupStates
                .filter { $0.serverIdentifier == serverIdentifier }
                .map { ($0.assetIdentifier, $0) }
        )
        var transferDidFinish = false
        do {
            progress.phase = .connecting
            try await client.connect()
            progress.phase = .waitingToUpload
            for record in queue {
                await pauseGate.waitUntilResumed()
                try Task.checkCancellation()
                let state: ServerBackupState
                let insertStateOnSuccess: Bool
                if let existing = statesByAsset[record.localIdentifier] {
                    state = existing
                    insertStateOnSuccess = false
                } else {
                    state = ServerBackupState(serverIdentifier: serverIdentifier, assetIdentifier: record.localIdentifier)
                    statesByAsset[record.localIdentifier] = state
                    insertStateOnSuccess = true
                }
                let outcome = try await upload(
                    record,
                    serverBackupState: state,
                    using: client,
                    allowICloudDownload: allowICloudDownload
                )
                switch outcome {
                case .completed:
                    progress.finishedCount += 1
                case .failed:
                    progress.failedCount += 1
                }
                pendingRecordUpdates.append(PendingRecordUpdate(
                    record: record,
                    serverBackupState: state,
                    insertStateOnSuccess: insertStateOnSuccess,
                    outcome: outcome
                ))
                if pendingRecordUpdates.count >= 20 {
                    try savePendingUpdates(destinationFingerprint: destinationFingerprint, context: context)
                }
            }
            transferDidFinish = true
        } catch is CancellationError {
            isStopped = true
            progress.phase = .stopped
        } catch let error as BackupPersistenceError {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupState"), error: error)
            progress.errorMessage = error.localizedDescription
            progress.phase = .saveFailed
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupTask"), error: error)
            progress.errorMessage = error.localizedDescription
            progress.phase = .connectionFailed
        }
        if !hasPendingSaveRetry {
            do {
                try savePendingUpdates(destinationFingerprint: destinationFingerprint, context: context)
                if transferDidFinish {
                    progress.phase = .completed(hasFailures: progress.failedCount > 0)
                }
            } catch let error as BackupPersistenceError {
                AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupState"), error: error)
                progress.errorMessage = error.localizedDescription
                progress.phase = .saveFailed
            } catch {
                AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupState"), error: error)
                progress.errorMessage = error.localizedDescription
                progress.phase = .saveFailed
            }
        }
        await client.disconnect()
        isRunning = false
        isFinished = true
    }

    func retryPendingSave() -> Bool {
        guard hasPendingSaveRetry, let context = pendingSaveContext else { return false }
        do {
            try context.save()
            pendingRecordUpdates.removeAll(keepingCapacity: true)
            pendingSaveContext = nil
            hasPendingSaveRetry = false
            progress.errorMessage = nil
            progress.phase = .completed(hasFailures: progress.failedCount > 0)
            return true
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.retryBackupState"), error: error)
            progress.errorMessage = String(format: NSLocalizedString("backup.retryPersistenceError %@", comment: ""), error.localizedDescription)
            return false
        }
    }

    private func upload(
        _ record: BackupRecord,
        serverBackupState: ServerBackupState,
        using client: SFTPRemoteStorageClient,
        allowICloudDownload: Bool
    ) async throws -> UploadOutcome {
        progress.currentAssetBytes = 0
        progress.currentResourceProgress = 0

        let fetchOptions = PHFetchOptions()
        if #available(iOS 27.0, *) {
            fetchOptions.prefetchAssetExtendedMetadata = true
        }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [record.localIdentifier], options: fetchOptions)
        guard let asset = fetch.firstObject else {
            let message = String(localized: "backup.assetGone")
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupAsset"), message: message)
            return .failed(message: message)
        }
        progress.currentItem = displayName(for: asset)
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else {
            let message = String(localized: "backup.noResources")
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupAsset"), message: message)
            return .failed(message: message)
        }

        do {
            let folder = try await client.resolve(BackupPlanning.relativeDirectory(for: asset.creationDate))
            try await client.ensureDirectory(at: folder)
            let descriptors = resources.map {
                BackupResourceDescriptor(fileExtension: fileExtension(for: $0), kind: resourceTypeName($0.type))
            }
            let names = BackupPlanning.fileNames(
                for: descriptors,
                creationDate: asset.creationDate,
                localIdentifier: asset.localIdentifier
            )

            for (index, resource) in resources.enumerated() {
                await pauseGate.waitUntilResumed()
                try Task.checkCancellation()
                progress.currentResource = names[index]
                progress.currentResourceProgress = 0
                progress.phase = .preparingResource
                let filePath = append(names[index], to: folder)
                try await streamer.stream(
                    resource,
                    to: client,
                    path: filePath,
                    allowICloudDownload: allowICloudDownload,
                    pauseGate: pauseGate,
                    progress: { [weak self] value in
                        guard let self else { return }
                        if !self.isPaused {
                            self.progress.phase = allowICloudDownload
                                ? .fetchingFromICloud
                                : .readingLocalAsset
                        }
                        self.progress.currentResourceProgress = value
                    },
                    bytesSent: { [weak self] count in
                        guard let self else { return }
                        if !self.isPaused { self.progress.phase = .uploading }
                        self.progress.bytesSent += Int64(count)
                        self.progress.currentAssetBytes += Int64(count)
                        self.updateSpeed()
                    }
                )
            }
            progress.currentResource = ""
            progress.currentResourceProgress = 1
            return .completed(bytes: progress.currentAssetBytes)
        } catch is CancellationError {
            record.status = .pending
            record.errorMessage = String(localized: "backup.cancelledMessage")
            throw CancellationError()
        } catch {
            let message = allowICloudDownload
                ? String(format: NSLocalizedString("backup.iCloudError %@", comment: ""), error.localizedDescription)
                : String(format: NSLocalizedString("backup.localOnlyError %@", comment: ""), error.localizedDescription)
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.backupAsset"), error: error)
            return .failed(message: message)
        }
    }

    private func apply(
        _ updates: [PendingRecordUpdate],
        destinationFingerprint: String,
        context: ModelContext
    ) {
        let verifiedAt = Date()
        for update in updates {
            switch update.outcome {
            case .completed(let bytes):
                update.record.status = .completed
                update.record.backedUpAt = verifiedAt
                update.record.totalBytes = bytes
                update.record.errorMessage = nil
                if update.insertStateOnSuccess { context.insert(update.serverBackupState) }
                update.serverBackupState.isBackedUp = true
                update.serverBackupState.totalBytes = bytes
                update.serverBackupState.destinationFingerprint = destinationFingerprint
                update.serverBackupState.lastVerifiedAt = verifiedAt
            case .failed(let message):
                update.record.status = .failed
                update.record.errorMessage = message
            }
        }
    }

    private func savePendingUpdates(
        destinationFingerprint: String,
        context: ModelContext
    ) throws {
        apply(pendingRecordUpdates, destinationFingerprint: destinationFingerprint, context: context)
        do {
            try context.save()
            pendingRecordUpdates.removeAll(keepingCapacity: true)
        } catch {
            pendingSaveContext = context
            hasPendingSaveRetry = true
            throw BackupPersistenceError(underlyingError: error)
        }
    }

    private func updateSpeed() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSpeedSampleAt)
        guard elapsed >= 0.5 else { return }
        progress.speedBytesPerSecond = Int64(Double(progress.bytesSent - lastSpeedSampleBytes) / elapsed)
        lastSpeedSampleAt = now
        lastSpeedSampleBytes = progress.bytesSent
    }

    private func fileExtension(for resource: PHAssetResource) -> String {
        let preferredExtension: String?
        if #available(iOS 26.0, *) {
            preferredExtension = resource.contentType.preferredFilenameExtension
        } else {
            preferredExtension = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension
        }
        return preferredExtension?.lowercased() ?? "dat"
    }

    private func resourceTypeName(_ type: PHAssetResourceType) -> String {
        String(describing: type).filter { $0.isLetter || $0.isNumber }
    }

    private func displayName(for asset: PHAsset) -> String {
        let kind = String(localized: asset.mediaType == .video ? "asset.video" : "asset.photo")
        let date = asset.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "asset.unknownDate")
        return String(format: NSLocalizedString("asset.displayName %@ %@", comment: ""), kind, date)
    }

    private func append(_ component: String, to path: String) -> String {
        "\(path.hasSuffix("/") ? String(path.dropLast()) : path)/\(component)"
    }

    private func reset() {
        isFinished = false
        isStopped = false
        isPaused = false
        pauseGate = BackupPauseGate()
        progress.phase = .idle
        progress.currentItem = ""
        progress.currentResource = ""
        progress.totalCount = 0
        progress.finishedCount = 0
        progress.failedCount = 0
        progress.currentResourceProgress = 0
        progress.bytesSent = 0
        progress.currentAssetBytes = 0
        progress.speedBytesPerSecond = 0
        progress.errorMessage = nil
        progress.destinationName = ""
        progress.destinationAddress = ""
        lastSpeedSampleAt = Date()
        lastSpeedSampleBytes = 0
    }
}

actor BackupPauseGate {
    private var isPaused = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pause() {
        isPaused = true
    }

    func resume() {
        isPaused = false
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func waitUntilResumed() async {
        guard isPaused else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}
