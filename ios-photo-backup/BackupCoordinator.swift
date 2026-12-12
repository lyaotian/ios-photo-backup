import Foundation
import Combine
import Photos
import SwiftData
import UniformTypeIdentifiers

@MainActor
final class BackupCoordinator: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isFinished = false
    @Published private(set) var phase = "等待上传"
    @Published private(set) var currentItem = ""
    @Published private(set) var currentResource = ""
    @Published private(set) var totalCount = 0
    @Published private(set) var finishedCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var currentResourceProgress = 0.0
    @Published private(set) var bytesSent: Int64 = 0
    @Published private(set) var currentAssetBytes: Int64 = 0
    @Published private(set) var speedBytesPerSecond: Int64 = 0
    @Published private(set) var destinationName = ""
    @Published private(set) var destinationAddress = ""
    @Published private(set) var errorMessage: String?

    private let streamer = PhotoResourceStreamer()
    private let photoLibrary = PHAssetResourceManager.default()
    private var lastSpeedSampleAt = Date()
    private var lastSpeedSampleBytes: Int64 = 0

    var overallProgress: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, Double(finishedCount + failedCount) / Double(totalCount))
    }

    func start(records: [BackupRecord], details: SFTPConnectionDetails, destinationName: String, context: ModelContext) async {
        guard !isRunning else { return }
        reset()
        isRunning = true
        self.destinationName = destinationName
        destinationAddress = "\(details.host):\(details.port)"
        let queue = records
            .filter { $0.status == .pending || $0.status == .failed || $0.status == .uploading }
            .sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
        totalCount = queue.count
        guard !queue.isEmpty else {
            phase = "没有待备份项目"
            isRunning = false
            isFinished = true
            return
        }

        let client = SFTPRemoteStorageClient(details: details)
        do {
            phase = "正在连接远程电脑"
            try await client.connect()
            phase = "等待上传"
            for record in queue {
                try Task.checkCancellation()
                try await upload(record, using: client, context: context)
            }
            phase = failedCount == 0 ? "备份完成" : "备份完成，部分项目失败"
            try? context.save()
        } catch is CancellationError {
            phase = "备份已停止"
        } catch {
            errorMessage = error.localizedDescription
            phase = "连接失败"
        }
        await client.disconnect()
        isRunning = false
        isFinished = true
    }

    private func upload(_ record: BackupRecord, using client: SFTPRemoteStorageClient, context: ModelContext) async throws {
        record.status = .uploading
        record.errorMessage = nil
        record.totalBytes = 0
        currentAssetBytes = 0
        currentResourceProgress = 0
        try? context.save()

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [record.localIdentifier], options: nil)
        guard let asset = fetch.firstObject else {
            markFailed(record, message: "照片已不在系统图库中。", context: context)
            return
        }
        currentItem = displayName(for: asset)
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else {
            markFailed(record, message: "没有可读取的照片资源。", context: context)
            return
        }

        do {
            let folder = try await client.resolve(relativeFolder(for: asset.creationDate))
            try await client.ensureDirectory(at: folder)
            let names = remoteFileNames(resources, asset: asset)

            for (index, resource) in resources.enumerated() {
                try Task.checkCancellation()
                currentResource = names[index]
                currentResourceProgress = 0
                phase = "正在准备资源"
                let filePath = append(names[index], to: folder)
                try await streamer.stream(
                    resource,
                    to: client,
                    path: filePath,
                    progress: { [weak self] value in
                        self?.phase = "正在从 iCloud 拉取原图"
                        self?.currentResourceProgress = value
                    },
                    bytesSent: { [weak self] count in
                        guard let self else { return }
                        self.phase = "正在上传至远程电脑"
                        self.bytesSent += Int64(count)
                        self.currentAssetBytes += Int64(count)
                        self.updateSpeed()
                    }
                )
            }
            record.status = .completed
            record.backedUpAt = Date()
            record.totalBytes = currentAssetBytes
            record.errorMessage = nil
            finishedCount += 1
            currentResource = ""
            currentResourceProgress = 1
            try? context.save()
        } catch is CancellationError {
            record.status = .pending
            record.errorMessage = "备份已停止。"
            try? context.save()
            throw CancellationError()
        } catch {
            markFailed(record, message: error.localizedDescription, context: context)
        }
    }

    private func markFailed(_ record: BackupRecord, message: String, context: ModelContext) {
        record.status = .failed
        record.errorMessage = message
        failedCount += 1
        currentResource = ""
        try? context.save()
    }

    private func updateSpeed() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSpeedSampleAt)
        guard elapsed >= 0.5 else { return }
        speedBytesPerSecond = Int64(Double(bytesSent - lastSpeedSampleBytes) / elapsed)
        lastSpeedSampleAt = now
        lastSpeedSampleBytes = bytesSent
    }

    private func relativeFolder(for date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let yearFormatter = DateFormatter()
        yearFormatter.dateFormat = "yyyy"
        let monthFormatter = DateFormatter()
        monthFormatter.dateFormat = "yyyy-MM"
        return "\(yearFormatter.string(from: date))/\(monthFormatter.string(from: date))"
    }

    private func remoteFileNames(_ resources: [PHAssetResource], asset: PHAsset) -> [String] {
        let base = datePrefix(asset.creationDate) + "_" + shortIdentifier(asset.localIdentifier)
        let extensions = resources.map { fileExtension(for: $0) }
        let extensionCounts = Dictionary(grouping: extensions, by: { $0 }).mapValues(\.count)
        var seen: [String: Int] = [:]

        return resources.enumerated().map { index, resource in
            let ext = extensions[index]
            let occurrence = seen[ext, default: 0]
            seen[ext] = occurrence + 1
            let duplicateSuffix = (extensionCounts[ext] ?? 0) > 1
                ? "_\(resourceTypeName(resource.type))_\(occurrence + 1)"
                : ""
            return "\(base)\(duplicateSuffix).\(ext)"
        }
    }

    private func datePrefix(_ date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    private func shortIdentifier(_ identifier: String) -> String {
        let component = identifier.split(separator: "/").first.map(String.init) ?? identifier
        let safe = component.filter { $0.isLetter || $0.isNumber }
        return String(safe.prefix(8)).uppercased()
    }

    private func fileExtension(for resource: PHAssetResource) -> String {
        let filename: String
        if #available(iOS 27.0, *) {
            filename = resource.filename ?? ""
        } else {
            filename = resource.originalFilename
        }
        let original = (filename as NSString).pathExtension
        if !original.isEmpty { return original.lowercased() }
        return UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension?.lowercased() ?? "dat"
    }

    private func resourceTypeName(_ type: PHAssetResourceType) -> String {
        String(describing: type).filter { $0.isLetter || $0.isNumber }
    }

    private func displayName(for asset: PHAsset) -> String {
        let kind = asset.mediaType == .video ? "视频" : "照片"
        guard let date = asset.creationDate else { return "\(kind) · 日期未知" }
        return "\(kind) · \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func append(_ component: String, to path: String) -> String {
        "\(path.hasSuffix("/") ? String(path.dropLast()) : path)/\(component)"
    }

    private func reset() {
        isFinished = false
        phase = "等待上传"
        currentItem = ""
        currentResource = ""
        totalCount = 0
        finishedCount = 0
        failedCount = 0
        currentResourceProgress = 0
        bytesSent = 0
        currentAssetBytes = 0
        speedBytesPerSecond = 0
        errorMessage = nil
        lastSpeedSampleAt = Date()
        lastSpeedSampleBytes = 0
    }
}
