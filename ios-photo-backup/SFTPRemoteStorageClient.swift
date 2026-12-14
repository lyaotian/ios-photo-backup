import Foundation
import CryptoKit
import Citadel
import NIO

struct RemoteFileEntry: Sendable, Equatable {
    let relativePath: String
    let byteCount: Int64?
}

struct RemoteFileListing: Sendable {
    var files: [RemoteFileEntry]
    var skippedPaths: [String]
}

actor SFTPRemoteStorageClient: RemoteStorageClient {
    private let details: SFTPConnectionDetails
    private var ssh: SSHClient?
    private var sftp: SFTPClient?
    private var files: [String: SFTPFile] = [:]
    private var fileWriteOffsets: [String: UInt64] = [:]
    private var remoteRoot = ""

    init(details: SFTPConnectionDetails) {
        self.details = details
    }

    func connect() async throws {
        try await connect(createRootIfNeeded: true)
    }

    func connect(createRootIfNeeded: Bool) async throws {
        try await SFTPConnectionService.NetworkAccessPolicy.requireAvailablePath(
            allowsCellularAccess: details.allowsCellularAccess
        )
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
            if createRootIfNeeded {
                try await ensureDirectory(at: remoteRoot)
            } else {
                _ = try await sftpClient.getAttributes(at: remoteRoot)
            }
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

    func listFilesRecursively() async throws -> RemoteFileListing {
        guard sftp != nil, !remoteRoot.isEmpty else { throw SFTPStorageError.notConnected }
        return try await collectFiles(at: remoteRoot, relativePath: "", depth: 0)
    }

    func digestFile(at relativePath: String) async throws -> FileContentDigest {
        guard let sftp, !remoteRoot.isEmpty else { throw SFTPStorageError.notConnected }
        let path = relativePath.split(separator: "/").reduce(remoteRoot) { partial, component in
            append(String(component), to: partial)
        }
        let file = try await sftp.openFile(filePath: path, flags: [.read])
        do {
            var hasher = SHA256()
            var byteCount: Int64 = 0
            var offset: UInt64 = 0
            let chunkSize: UInt32 = 1024 * 1024
            while true {
                try Task.checkCancellation()
                var buffer = try await file.read(from: offset, length: chunkSize)
                let count = buffer.readableBytes
                guard count > 0 else { break }
                guard let bytes = buffer.readBytes(length: count) else { break }
                hasher.update(data: Data(bytes))
                byteCount += Int64(count)
                offset += UInt64(count)
            }
            try await file.close()
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return FileContentDigest(byteCount: byteCount, sha256: digest)
        } catch {
            try? await file.close()
            throw error
        }
    }

    func beginFile(at path: String) async throws {
        guard let sftp else { throw SFTPStorageError.notConnected }
        let file = try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
        files[path] = file
        fileWriteOffsets[path] = 0
    }

    func write(_ data: Data, to path: String) async throws {
        guard let file = files[path] else { throw SFTPStorageError.fileNotOpen }
        let offset = fileWriteOffsets[path, default: 0]
        fileWriteOffsets[path] = offset + UInt64(data.count)
        try await file.write(ByteBuffer(bytes: data), at: offset)
    }

    func finishFile(at temporaryPath: String, renamingTo finalPath: String) async throws {
        guard let sftp, let file = files.removeValue(forKey: temporaryPath) else {
            throw SFTPStorageError.fileNotOpen
        }
        fileWriteOffsets.removeValue(forKey: temporaryPath)
        try await file.close()
        // A failed response can follow a successful server-side rename; never delete the destination to retry.
        try await sftp.rename(at: temporaryPath, to: finalPath)
    }

    func removeFile(at path: String) async throws {
        guard let sftp else { throw SFTPStorageError.notConnected }
        if let file = files.removeValue(forKey: path) { try? await file.close() }
        fileWriteOffsets.removeValue(forKey: path)
        try await sftp.remove(at: path)
    }

    func disconnect() async {
        for file in files.values { try? await file.close() }
        files.removeAll()
        fileWriteOffsets.removeAll()
        if let sftp { try? await sftp.close() }
        if let ssh { try? await ssh.close() }
        sftp = nil
        ssh = nil
    }

    private func append(_ component: String, to path: String) -> String {
        "\(path.hasSuffix("/") ? String(path.dropLast()) : path)/\(component)"
    }

    private func collectFiles(at directory: String, relativePath: String, depth: Int) async throws -> RemoteFileListing {
        try Task.checkCancellation()
        guard depth <= 64 else { throw SFTPStorageError.directoryDepthExceeded(relativePath) }
        guard let sftp else { throw SFTPStorageError.notConnected }
        var result = RemoteFileListing(files: [], skippedPaths: [])
        let entries = try await sftp.listDirectory(atPath: directory)
        for component in entries.flatMap(\.components) {
            try Task.checkCancellation()
            let name = component.filename
            guard name != ".", name != "..", !name.isEmpty else { continue }
            let childPath = append(name, to: directory)
            let childRelativePath = relativePath.isEmpty ? name : append(name, to: relativePath)
            guard let permissions = component.attributes.permissions else {
                result.skippedPaths.append(childRelativePath)
                continue
            }
            let fileType = permissions & 0o170000
            if fileType == 0o040000 {
                let nested = try await collectFiles(at: childPath, relativePath: childRelativePath, depth: depth + 1)
                result.files += nested.files
                result.skippedPaths += nested.skippedPaths
            } else if fileType == 0o100000 {
                let size = component.attributes.size.map { Int64(clamping: $0) }
                result.files.append(RemoteFileEntry(relativePath: childRelativePath, byteCount: size))
            } else {
                result.skippedPaths.append(childRelativePath)
            }
        }
        return result
    }

    enum SFTPStorageError: LocalizedError {
        case notConnected
        case fileNotOpen
        case directoryDepthExceeded(String)

        var errorDescription: String? {
            switch self {
            case .notConnected: String(localized: "sftp.storage.notConnected")
            case .fileNotOpen: String(localized: "sftp.storage.fileNotOpen")
            case .directoryDepthExceeded(let path):
                String(format: NSLocalizedString("sftp.storage.directoryDepthExceeded %@", comment: ""), path)
            }
        }
    }
}
