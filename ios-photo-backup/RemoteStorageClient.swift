import Foundation
import Photos

/// Shared contract for protocol implementations. A resource is written to a temporary
/// remote name and becomes visible under its final name only after the stream finishes.
protocol RemoteStorageClient {
    func connect() async throws
    func testWriteAccess() async throws -> Int64?
    func beginFile(at path: String) async throws
    func write(_ data: Data, to path: String) async throws
    func finishFile(at temporaryPath: String, renamingTo finalPath: String) async throws
    func removeFile(at path: String) async throws
    func disconnect() async
}

enum BackupTransferError: LocalizedError {
    case transportNotConfigured
    case resourceReadFailed(String)

    var errorDescription: String? {
        switch self {
        case .transportNotConfigured: "尚未配置 SMB、SFTP 或 FTP 传输实现。"
        case .resourceReadFailed(let message): "读取照片资源失败：\(message)"
        }
    }
}

/// Streams PhotoKit resources in bounded chunks; it never stages a full asset in memory.
final class PhotoResourceStreamer {
    private let manager = PHAssetResourceManager.default()
    private let chunkSize = 2 * 1024 * 1024

    func stream(_ resource: PHAssetResource, to client: RemoteStorageClient, path: String,
                progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let temporaryPath = path + ".uploading.tmp"
        try await client.beginFile(at: temporaryPath)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { value in progress(value) }

        do {
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                _ = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                    continuation.yield(data)
                }, completionHandler: { error in
                    if let error { continuation.finish(throwing: BackupTransferError.resourceReadFailed(error.localizedDescription)) }
                    else { continuation.finish() }
                })
            }
            var buffer = Data()
            for try await data in chunks {
                buffer.append(data)
                if buffer.count >= chunkSize {
                    try await client.write(buffer, to: temporaryPath)
                    buffer = Data()
                }
            }
            if !buffer.isEmpty { try await client.write(buffer, to: temporaryPath) }
            try await client.finishFile(at: temporaryPath, renamingTo: path)
        } catch {
            try? await client.removeFile(at: temporaryPath)
            throw error
        }
    }
}
