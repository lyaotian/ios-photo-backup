import Foundation
import Photos

/// Shared contract for protocol implementations. A resource is written to a temporary
/// remote name and becomes visible under its final name only after the stream finishes.
protocol RemoteStorageClient: Sendable {
    func connect() async throws
    func resolve(_ path: String) async throws -> String
    func ensureDirectory(at path: String) async throws
    func beginFile(at path: String) async throws
    func write(_ data: Data, to path: String) async throws
    func finishFile(at temporaryPath: String, renamingTo finalPath: String) async throws
    func removeFile(at path: String) async throws
    func disconnect() async
}

enum BackupTransferError: LocalizedError {
    case resourceReadFailed(String)

    var errorDescription: String? {
        switch self {
        case .resourceReadFailed(let message): "读取照片资源失败：\(message)"
        }
    }
}

/// Streams PhotoKit resources in bounded chunks; it never stages a full asset in memory.
actor PhotoResourceStreamer {
    private let manager = PHAssetResourceManager.default()
    private let chunkSize = 2 * 1024 * 1024

    func stream(_ resource: PHAssetResource, to client: RemoteStorageClient, path: String, allowICloudDownload: Bool, pauseGate: BackupPauseGate,
                progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in },
                bytesSent: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) async throws {
        let temporaryPath = path + ".uploading.tmp"
        try await client.beginFile(at: temporaryPath)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowICloudDownload
        options.progressHandler = { value in
            Task { @MainActor in progress(value) }
        }

        do {
            let consumedChunk = DispatchSemaphore(value: 0)
            let chunks = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(1)) { continuation in
                _ = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                    switch continuation.yield(data) {
                    case .enqueued:
                        // Keep at most one pending PhotoKit chunk while the remote write completes.
                        consumedChunk.wait()
                    case .dropped:
                        continuation.finish(throwing: BackupTransferError.resourceReadFailed("读取速度超过上传速度，请重试此项目。"))
                    case .terminated:
                        break
                    @unknown default:
                        continuation.finish(throwing: BackupTransferError.resourceReadFailed("照片资源流状态异常。"))
                    }
                }, completionHandler: { error in
                    if let error { continuation.finish(throwing: BackupTransferError.resourceReadFailed(error.localizedDescription)) }
                    else { continuation.finish() }
                })
            }
            var buffer = Data()
            for try await data in chunks {
                await pauseGate.waitUntilResumed()
                buffer.append(data)
                if buffer.count >= chunkSize {
                    do { try await client.write(buffer, to: temporaryPath) }
                    catch { consumedChunk.signal(); throw error }
                    consumedChunk.signal()
                    await bytesSent(buffer.count)
                    buffer = Data()
                } else {
                    // Acknowledge each callback so the PhotoKit producer only stays one chunk ahead.
                    consumedChunk.signal()
                }
            }
            if !buffer.isEmpty {
                try await client.write(buffer, to: temporaryPath)
                await bytesSent(buffer.count)
            }
            try await client.finishFile(at: temporaryPath, renamingTo: path)
        } catch {
            try? await client.removeFile(at: temporaryPath)
            throw error
        }
    }
}
