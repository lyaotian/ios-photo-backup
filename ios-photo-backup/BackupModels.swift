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
