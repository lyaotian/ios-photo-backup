import Foundation
import Citadel
import NIO

actor SFTPRemoteStorageClient: RemoteStorageClient {
    private let details: SFTPConnectionDetails
    private var ssh: SSHClient?
    private var sftp: SFTPClient?
    private var files: [String: SFTPFile] = [:]
    private var remoteRoot = ""

    init(details: SFTPConnectionDetails) {
        self.details = details
    }

    func connect() async throws {
        let sshClient = try await SSHClient.connect(
            host: details.host,
            port: details.port,
            authenticationMethod: .passwordBased(username: details.username, password: details.password),
            hostKeyValidator: .acceptAnything(),
            reconnect: .never
        )
        do {
            let sftpClient = try await sshClient.openSFTP()
            let workingDirectory = try await sftpClient.getRealPath(atPath: ".")
            self.ssh = sshClient
            self.sftp = sftpClient
            let base = details.basePath.trimmingCharacters(in: .whitespacesAndNewlines)
            remoteRoot = base.isEmpty ? workingDirectory : (base.hasPrefix("/") ? base : append(base, to: workingDirectory))
            try await ensureDirectory(at: remoteRoot)
        } catch {
            try? await sshClient.close()
            throw error
        }
    }

    func ensureDirectory(at path: String) async throws {
        guard let sftp else { throw SFTPStorageError.notConnected }
        let normalized = path.hasPrefix("/") ? path : append(path, to: remoteRoot)
        var current = normalized.hasPrefix("/") ? "/" : ""
        for component in normalized.split(separator: "/") {
            current = current == "/" ? current + component : (current.isEmpty ? String(component) : current + "/" + component)
            do {
                _ = try await sftp.getAttributes(at: current)
            } catch {
                try await sftp.createDirectory(atPath: current)
            }
        }
    }

    func resolve(_ path: String) async throws -> String {
        guard !remoteRoot.isEmpty else { throw SFTPStorageError.notConnected }
        return path.hasPrefix("/") ? path : append(path, to: remoteRoot)
    }

    func beginFile(at path: String) async throws {
        guard let sftp else { throw SFTPStorageError.notConnected }
        let file = try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
        files[path] = file
    }

    func write(_ data: Data, to path: String) async throws {
        guard let file = files[path] else { throw SFTPStorageError.fileNotOpen }
        try await file.write(ByteBuffer(bytes: data))
    }

    func finishFile(at temporaryPath: String, renamingTo finalPath: String) async throws {
        guard let sftp, let file = files.removeValue(forKey: temporaryPath) else {
            throw SFTPStorageError.fileNotOpen
        }
        try await file.close()
        do {
            try await sftp.rename(at: temporaryPath, to: finalPath)
        } catch {
            // SFTP servers differ on whether rename replaces an existing file.
            try? await sftp.remove(at: finalPath)
            try await sftp.rename(at: temporaryPath, to: finalPath)
        }
    }

    func removeFile(at path: String) async throws {
        guard let sftp else { throw SFTPStorageError.notConnected }
        if let file = files.removeValue(forKey: path) { try? await file.close() }
        try await sftp.remove(at: path)
    }

    func disconnect() async {
        for file in files.values { try? await file.close() }
        files.removeAll()
        if let sftp { try? await sftp.close() }
        if let ssh { try? await ssh.close() }
        sftp = nil
        ssh = nil
    }

    private func append(_ component: String, to path: String) -> String {
        "\(path.hasSuffix("/") ? String(path.dropLast()) : path)/\(component)"
    }

    enum SFTPStorageError: LocalizedError {
        case notConnected
        case fileNotOpen

        var errorDescription: String? {
            switch self {
            case .notConnected: "SFTP 尚未连接。"
            case .fileNotOpen: "SFTP 文件流未打开。"
            }
        }
    }
}
