import Foundation
import Photos
import UniformTypeIdentifiers

struct AssetReconciliationResult: Sendable {
    let localIdentifier: String
    let isVerifiable: Bool
    let isBackedUp: Bool
    let totalBytes: Int64
}

struct ReconciliationRecordSnapshot: Sendable {
    let localIdentifier: String
    let isDeletedLocally: Bool
}

struct BackupReconciliationReport: Sendable {
    let results: [AssetReconciliationResult]
    let skippedRemotePaths: [String]
}

actor BackupReconciliationService {
    private let streamer = PhotoResourceStreamer()

    func reconcile(
        records: [ReconciliationRecordSnapshot],
        client: SFTPRemoteStorageClient,
        allowICloudDownload: Bool,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) async throws -> BackupReconciliationReport {
        do {
            try Task.checkCancellation()
            try await client.connect(createRootIfNeeded: false)
            let remoteListing = try await client.listFilesRecursively()
            let remoteFilesByPath = Dictionary(uniqueKeysWithValues: remoteListing.files.map {
                ($0.relativePath, $0)
            })
            var remoteFilesByLegacyName: [String: [RemoteFileEntry]] = [:]
            for remoteFile in remoteListing.files {
                let fileName = remoteFile.relativePath.split(separator: "/").last.map(String.init) ?? remoteFile.relativePath
                if let suffix = BackupPlanning.legacyDateIndependentSuffix(from: fileName) {
                    remoteFilesByLegacyName[suffix, default: []].append(remoteFile)
                }
            }
            let skippedRemotePaths = Set(remoteListing.skippedPaths)
            let identifiers = records.filter { !$0.isDeletedLocally }.map(\.localIdentifier)
            let fetchedAssets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            var assetsByIdentifier: [String: PHAsset] = [:]
            fetchedAssets.enumerateObjects { asset, _, _ in
                assetsByIdentifier[asset.localIdentifier] = asset
            }

            var results: [AssetReconciliationResult] = []
            results.reserveCapacity(records.count)
            var lastProgressUpdateAt = 0.0
            for (index, record) in records.enumerated() {
                try Task.checkCancellation()
                defer {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastProgressUpdateAt >= 0.2 || index == records.count - 1 {
                        lastProgressUpdateAt = now
                        let current = index + 1
                        let total = records.count
                        Task { @MainActor in progress(current, total) }
                    }
                }
                guard !record.isDeletedLocally,
                      let asset = assetsByIdentifier[record.localIdentifier] else {
                    results.append(AssetReconciliationResult(
                        localIdentifier: record.localIdentifier,
                        isVerifiable: false,
                        isBackedUp: false,
                        totalBytes: 0
                    ))
                    continue
                }

                do {
                    let resources = PHAssetResource.assetResources(for: asset)
                    guard !resources.isEmpty else {
                        results.append(AssetReconciliationResult(
                            localIdentifier: record.localIdentifier,
                            isVerifiable: true,
                            isBackedUp: false,
                            totalBytes: 0
                        ))
                        continue
                    }

                    let descriptors = resources.map {
                        BackupResourceDescriptor(fileExtension: fileExtension(for: $0), kind: resourceTypeName($0.type))
                    }
                    let names = BackupPlanning.fileNames(
                        for: descriptors,
                        creationDate: asset.creationDate,
                        localIdentifier: asset.localIdentifier
                    )
                    let directory = BackupPlanning.relativeDirectory(for: asset.creationDate)
                    var expected: [RemoteResourceFingerprint] = []
                    var actualByPath: [String: RemoteResourceFingerprint] = [:]
                    var allMatched = true
                    var totalBytes: Int64 = 0

                    for (resource, name) in zip(resources, names) {
                        try Task.checkCancellation()
                        let relativePath = "\(directory)/\(name)"
                        var remoteCandidates: [RemoteFileEntry] = []
                        if let exactFile = remoteFilesByPath[relativePath] {
                            remoteCandidates.append(exactFile)
                        }
                        if let suffix = BackupPlanning.assetFileNameSuffix(name, localIdentifier: asset.localIdentifier) {
                            remoteCandidates += (remoteFilesByLegacyName[suffix] ?? []).filter {
                                $0.relativePath != relativePath
                            }
                        }
                        guard !remoteCandidates.isEmpty else {
                            if isPathSkipped(relativePath, skippedPaths: skippedRemotePaths) {
                                throw SkippedRemotePath(path: relativePath)
                            }
                            allMatched = false
                            continue
                        }

                        let localDigest = try await streamer.digest(resource, allowICloudDownload: allowICloudDownload)
                        try Task.checkCancellation()
                        totalBytes += localDigest.byteCount
                        var matchedRemotePath: String?
                        for remoteFile in remoteCandidates {
                            if let listedSize = remoteFile.byteCount,
                               listedSize != localDigest.byteCount {
                                continue
                            }
                            let remoteDigest = try await client.digestFile(at: remoteFile.relativePath)
                            try Task.checkCancellation()
                            if remoteDigest.byteCount == localDigest.byteCount && remoteDigest.sha256 == localDigest.sha256 {
                                matchedRemotePath = remoteFile.relativePath
                                break
                            }
                        }
                        guard let matchedRemotePath else {
                            allMatched = false
                            continue
                        }
                        let fingerprint = RemoteResourceFingerprint(
                            relativePath: matchedRemotePath,
                            byteCount: localDigest.byteCount,
                            sha256: localDigest.sha256
                        )
                        expected.append(fingerprint)
                        actualByPath[matchedRemotePath] = fingerprint
                    }

                    let isBackedUp = allMatched
                        && RemoteBackupReconciliation.filesMatch(expected: expected, actualByPath: actualByPath)
                        && expected.count == resources.count
                    results.append(AssetReconciliationResult(
                        localIdentifier: record.localIdentifier,
                        isVerifiable: true,
                        isBackedUp: isBackedUp,
                        totalBytes: totalBytes
                    ))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.remoteVerificationItem"), error: error)
                    results.append(AssetReconciliationResult(
                        localIdentifier: record.localIdentifier,
                        isVerifiable: false,
                        isBackedUp: false,
                        totalBytes: 0
                    ))
                }
            }

            try Task.checkCancellation()
            await client.disconnect()
            return BackupReconciliationReport(results: results, skippedRemotePaths: remoteListing.skippedPaths)
        } catch {
            await client.disconnect()
            throw error
        }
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

    private func isPathSkipped(_ path: String, skippedPaths: Set<String>) -> Bool {
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
            if skippedPaths.contains(prefix) { return true }
        }
        return false
    }

    private struct SkippedRemotePath: Error {
        let path: String
    }
}
