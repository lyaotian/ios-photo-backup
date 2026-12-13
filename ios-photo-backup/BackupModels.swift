import Foundation
import SwiftData

enum BackupStatus: String, Codable {
    case pending, uploading, completed, deletedLocally, failed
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

    init(name: String = "我的电脑", host: String = "", port: Int = 22, basePath: String = "iPhoneBackup", username: String = "", isActive: Bool = true, credentialIdentifier: String = UUID().uuidString) {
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
}
