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

enum RemoteProtocol: String, CaseIterable, Identifiable {
    case smb = "SMB 2/3", sftp = "SFTP", ftp = "FTP", ftps = "FTPS"
    var id: String { rawValue }
    var defaultPort: Int {
        switch self { case .smb: 445; case .sftp: 22; case .ftp, .ftps: 21 }
    }
}

@Model
final class ServerConfiguration {
    var name: String
    var protocolName: String
    var host: String
    var port: Int
    var shareName: String
    var basePath: String
    var username: String
    var isActive: Bool

    init(name: String = "我的电脑", protocolName: String = RemoteProtocol.sftp.rawValue, host: String = "", port: Int = 22, shareName: String = "", basePath: String = "iPhoneBackup", username: String = "", isActive: Bool = true) {
        self.name = name
        self.protocolName = protocolName
        self.host = host
        self.port = port
        self.shareName = shareName
        self.basePath = basePath
        self.username = username
        self.isActive = isActive
    }
}
