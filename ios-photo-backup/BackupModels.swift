import Foundation
import SwiftData

enum BackupStatus: String, Codable {
    case pending, uploading, completed, deletedLocally, failed
}

enum BackupPhase: Equatable {
    case idle
    case noPendingItems
    case connecting
    case waitingToUpload
    case preparingResource
    case fetchingFromICloud
    case readingLocalAsset
    case uploading
    case paused
    case stopped
    case saveFailed
    case connectionFailed
    case completed(hasFailures: Bool)

    var localizedDescription: String {
        switch self {
        case .idle:               return String(localized: "phase.idle")
        case .noPendingItems:     return String(localized: "phase.noPendingItems")
        case .connecting:         return String(localized: "phase.connecting")
        case .waitingToUpload:    return String(localized: "phase.waitingToUpload")
        case .preparingResource:  return String(localized: "phase.preparingResource")
        case .fetchingFromICloud: return String(localized: "phase.fetchingFromICloud")
        case .readingLocalAsset:  return String(localized: "phase.readingLocalAsset")
        case .uploading:          return String(localized: "phase.uploading")
        case .paused:             return String(localized: "phase.paused")
        case .stopped:            return String(localized: "phase.stopped")
        case .saveFailed:         return String(localized: "phase.saveFailed")
        case .connectionFailed:   return String(localized: "phase.connectionFailed")
        case .completed(let hasFailures):
            return String(localized: hasFailures ? "phase.completedWithFailures" : "phase.completed")
        }
    }
}

@Model
final class BackupRecord {
    @Attribute(.unique) var localIdentifier: String
    var mediaType: Int
    var creationDate: Date?
    var totalBytes: Int64
    var statusRawValue: String
    var errorMessage: String?
    var backedUpAt: Date?
    var deletedAt: Date?

    var status: BackupStatus {
        get { BackupStatus(rawValue: statusRawValue) ?? .pending }
        set { statusRawValue = newValue.rawValue }
    }

    init(localIdentifier: String, mediaType: Int, creationDate: Date?, totalBytes: Int64 = 0, status: BackupStatus = .pending) {
        self.localIdentifier = localIdentifier
        self.mediaType = mediaType
        self.creationDate = creationDate
        self.totalBytes = totalBytes
        self.statusRawValue = status.rawValue
    }
}

@Model
final class ServerBackupState {
    @Attribute(.unique) var key: String
    var serverIdentifier: String
    var assetIdentifier: String
    var isBackedUp: Bool
    var totalBytes: Int64
    var destinationFingerprint: String
    var lastVerifiedAt: Date?

    init(
        serverIdentifier: String,
        assetIdentifier: String,
        isBackedUp: Bool = false,
        totalBytes: Int64 = 0,
        destinationFingerprint: String = "",
        lastVerifiedAt: Date? = nil
    ) {
        self.key = Self.key(serverIdentifier: serverIdentifier, assetIdentifier: assetIdentifier)
        self.serverIdentifier = serverIdentifier
        self.assetIdentifier = assetIdentifier
        self.isBackedUp = isBackedUp
        self.totalBytes = totalBytes
        self.destinationFingerprint = destinationFingerprint
        self.lastVerifiedAt = lastVerifiedAt
    }

    static func key(serverIdentifier: String, assetIdentifier: String) -> String {
        "\(serverIdentifier)|\(assetIdentifier)"
    }
}

@Model
final class ServerConfiguration {
    var name: String
    var host: String
    var port: Int
    var basePath: String
    var username: String
    var isActive: Bool
    var credentialIdentifier: String

    init(name: String = String(localized: "serverConfig.defaultName"), host: String = "", port: Int = 22, basePath: String = "iPhoneBackup", username: String = "", isActive: Bool = true, credentialIdentifier: String = UUID().uuidString) {
        self.name = name
        self.host = host
        self.port = port
        self.basePath = basePath
        self.username = username
        self.isActive = isActive
        self.credentialIdentifier = credentialIdentifier
    }
}

struct DiscoveredPhotoAsset: Sendable {
    let localIdentifier: String
    let mediaType: Int
    let creationDate: Date?
}

struct BackupDashboardSummary: Sendable {
    let assetCount: Int
    let videoCount: Int
    let completedCount: Int
    let pendingCount: Int
    let completedBytes: Int64

    static let empty = BackupDashboardSummary(
        assetCount: 0,
        videoCount: 0,
        completedCount: 0,
        pendingCount: 0,
        completedBytes: 0
    )
}

struct CleanupAssetSnapshot: Identifiable, Sendable {
    let localIdentifier: String
    let mediaType: Int
    let creationDate: Date?
    let totalBytes: Int64

    var id: String { localIdentifier }
}

struct ReconciliationUpdateCounts: Sendable {
    let matchedCount: Int
    let needsBackupCount: Int
    let unverifiableCount: Int
}

@ModelActor
actor BackupLibraryIndex {
    func synchronizeRecords(with assets: [DiscoveredPhotoAsset]) throws {
        let existing = try modelContext.fetch(FetchDescriptor<BackupRecord>())
        var knownIdentifiers = Set(existing.map(\.localIdentifier))
        let presentIdentifiers = Set(assets.map(\.localIdentifier))
        var hasChanges = false

        for asset in assets where knownIdentifiers.insert(asset.localIdentifier).inserted {
            modelContext.insert(BackupRecord(
                localIdentifier: asset.localIdentifier,
                mediaType: asset.mediaType,
                creationDate: asset.creationDate
            ))
            hasChanges = true
        }

        let deletedAt = Date()
        for record in existing where record.status != .deletedLocally && !presentIdentifiers.contains(record.localIdentifier) {
            record.status = .deletedLocally
            record.deletedAt = deletedAt
            hasChanges = true
        }

        if hasChanges { try modelContext.save() }
    }

    func dashboardSummary(
        serverIdentifier: String?,
        destinationFingerprint: String?
    ) throws -> BackupDashboardSummary {
        let records = try modelContext.fetch(FetchDescriptor<BackupRecord>())
        let activeRecords = records.filter { $0.status != .deletedLocally }
        let videoCount = activeRecords.filter { $0.mediaType == 2 }.count

        guard let serverIdentifier, let destinationFingerprint else {
            return BackupDashboardSummary(
                assetCount: activeRecords.count,
                videoCount: videoCount,
                completedCount: 0,
                pendingCount: activeRecords.count,
                completedBytes: 0
            )
        }

        let states = try fetchServerStates(serverIdentifier: serverIdentifier)
        let activeIdentifiers = Set(activeRecords.map(\.localIdentifier))
        let backedUpStates = states.filter {
            $0.isBackedUp
                && $0.destinationFingerprint == destinationFingerprint
                && activeIdentifiers.contains($0.assetIdentifier)
        }
        let completedCount = backedUpStates.count

        return BackupDashboardSummary(
            assetCount: activeRecords.count,
            videoCount: videoCount,
            completedCount: completedCount,
            pendingCount: activeRecords.count - completedCount,
            completedBytes: backedUpStates.reduce(Int64(0)) { $0 + $1.totalBytes }
        )
    }

    func cleanupAssets(
        serverIdentifier: String?,
        destinationFingerprint: String?
    ) throws -> [CleanupAssetSnapshot] {
        guard let serverIdentifier, let destinationFingerprint else { return [] }

        let records = try modelContext.fetch(FetchDescriptor<BackupRecord>())
        let states = try fetchServerStates(serverIdentifier: serverIdentifier)
        let backedUpStates = Dictionary(
            states.compactMap { state in
                state.isBackedUp && state.destinationFingerprint == destinationFingerprint
                    ? (state.assetIdentifier, state.totalBytes)
                    : nil
            },
            uniquingKeysWith: { _, latest in latest }
        )

        return records.compactMap { record in
            guard record.status != .deletedLocally,
                  let totalBytes = backedUpStates[record.localIdentifier] else { return nil }
            return CleanupAssetSnapshot(
                localIdentifier: record.localIdentifier,
                mediaType: record.mediaType,
                creationDate: record.creationDate,
                totalBytes: totalBytes
            )
        }
    }

    func backedUpIdentifiers(
        serverIdentifier: String?,
        destinationFingerprint: String?
    ) throws -> Set<String> {
        guard let serverIdentifier, let destinationFingerprint else { return [] }
        return Set(try fetchServerStates(serverIdentifier: serverIdentifier).compactMap { state in
            state.isBackedUp && state.destinationFingerprint == destinationFingerprint
                ? state.assetIdentifier
                : nil
        })
    }

    func reconciliationRecords() throws -> [ReconciliationRecordSnapshot] {
        try modelContext.fetch(FetchDescriptor<BackupRecord>()).map {
            ReconciliationRecordSnapshot(
                localIdentifier: $0.localIdentifier,
                isDeletedLocally: $0.status == .deletedLocally
            )
        }
    }

    func applyReconciliationResults(
        _ results: [AssetReconciliationResult],
        serverIdentifier: String,
        destinationFingerprint: String
    ) throws -> ReconciliationUpdateCounts {
        let states = try fetchServerStates(serverIdentifier: serverIdentifier)
        var statesByAsset = Dictionary(uniqueKeysWithValues: states.map { ($0.assetIdentifier, $0) })
        var matchedCount = 0
        var needsBackupCount = 0
        var unverifiableCount = 0
        let verifiedAt = Date()

        for result in results {
            guard result.isVerifiable else {
                unverifiableCount += 1
                continue
            }

            let state: ServerBackupState
            if let existing = statesByAsset[result.localIdentifier] {
                state = existing
            } else {
                state = ServerBackupState(
                    serverIdentifier: serverIdentifier,
                    assetIdentifier: result.localIdentifier
                )
                modelContext.insert(state)
                statesByAsset[result.localIdentifier] = state
            }
            state.isBackedUp = result.isBackedUp
            state.totalBytes = result.totalBytes
            state.destinationFingerprint = destinationFingerprint
            state.lastVerifiedAt = verifiedAt
            if result.isBackedUp { matchedCount += 1 } else { needsBackupCount += 1 }
        }
        try modelContext.save()

        return ReconciliationUpdateCounts(
            matchedCount: matchedCount,
            needsBackupCount: needsBackupCount,
            unverifiableCount: unverifiableCount
        )
    }

    func markLocallyDeleted(_ identifiers: Set<String>) throws {
        guard !identifiers.isEmpty else { return }
        let records = try modelContext.fetch(FetchDescriptor<BackupRecord>())
        let deletedAt = Date()
        for record in records where identifiers.contains(record.localIdentifier) {
            record.status = .deletedLocally
            record.deletedAt = deletedAt
        }
        try modelContext.save()
    }

    private func fetchServerStates(serverIdentifier: String) throws -> [ServerBackupState] {
        let identifier = serverIdentifier
        let predicate = #Predicate<ServerBackupState> { $0.serverIdentifier == identifier }
        return try modelContext.fetch(FetchDescriptor(predicate: predicate))
    }
}
