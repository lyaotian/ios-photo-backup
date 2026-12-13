import Foundation
import Citadel
import NIO

struct SFTPConnectionDetails: Sendable {
    let host: String
    let port: Int
    let username: String
    let password: String
    let basePath: String
}

enum SFTPConnectionService {
    static func test(details: SFTPConnectionDetails) async throws -> String {
        guard !details.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SFTPConnectionError.invalidHost
        }
        guard (1...65535).contains(details.port), !details.username.isEmpty, !details.password.isEmpty else {
            throw SFTPConnectionError.missingCredentials
        }

        let ssh = try await SSHClient.connect(
            host: details.host,
            port: details.port,
            authenticationMethod: .passwordBased(username: details.username, password: details.password),
            hostKeyValidator: .acceptAnything(),
            reconnect: .never
        )
        do {
            let sftp = try await ssh.openSFTP()
            do {
                let currentDirectory = try await sftp.getRealPath(atPath: ".")
                let destination = normalizedPath(details.basePath, relativeTo: currentDirectory)
                try await createDirectoryTree(destination, using: sftp)

                let probePath = append(".ios-photo-backup-connection-check-\(UUID().uuidString).tmp", to: destination)
                let payload = Data("ios-photo-backup SFTP write check".utf8)
                do {
                    try await sftp.withFile(filePath: probePath, flags: [.write, .create, .forceCreate]) { file in
                        try await file.write(ByteBuffer(bytes: payload))
                    }
                    let echoed = try await sftp.withFile(filePath: probePath, flags: .read) { file in
                        let buffer = try await file.readAll()
                        return Data(buffer.readableBytesView)
                    }
                    guard echoed == payload else { throw SFTPConnectionError.verificationFailed }
                    try await sftp.remove(at: probePath)
                } catch {
                    try? await sftp.remove(at: probePath)
                    throw error
                }
                try await sftp.close()
                try await ssh.close()
                return String(format: NSLocalizedString("sftp.testSuccess %@", comment: ""), destination)
            } catch {
                try? await sftp.close()
                throw error
            }
        } catch {
            try? await ssh.close()
            throw error
        }
    }

    private static func normalizedPath(_ path: String, relativeTo currentDirectory: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return currentDirectory }
        if trimmed.hasPrefix("/") { return trimmed }
        return append(trimmed, to: currentDirectory)
    }

    private static func append(_ component: String, to path: String) -> String {
        "\(path.hasSuffix("/") ? String(path.dropLast()) : path)/\(component)"
    }

    private static func createDirectoryTree(_ path: String, using sftp: SFTPClient) async throws {
        var current = path.hasPrefix("/") ? "/" : ""
        for component in path.split(separator: "/") {
            current = current == "/" ? current + component : (current.isEmpty ? String(component) : current + "/" + component)
            do {
                _ = try await sftp.getAttributes(at: current)
            } catch {
                try await sftp.createDirectory(atPath: current)
            }
        }
    }

    enum SFTPConnectionError: LocalizedError {
        case invalidHost
        case missingCredentials
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .invalidHost: String(localized: "sftp.error.invalidHost")
            case .missingCredentials: String(localized: "sftp.error.missingCredentials")
            case .verificationFailed: String(localized: "sftp.error.verificationFailed")
            }
        }
    }
}
