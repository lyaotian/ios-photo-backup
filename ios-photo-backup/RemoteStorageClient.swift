import Foundation
import CryptoKit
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
        case .resourceReadFailed(let message):
            String(format: NSLocalizedString("transfer.resourceReadFailed %@", comment: ""), message)
        }
    }
}

nonisolated final class PhotoKitDataRequestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelRequest: @Sendable (PHAssetResourceDataRequestID) -> Void
    private let onCancellation: @Sendable () -> Void
    private var requestID: PHAssetResourceDataRequestID?
    private var cancellationRequested = false
    private var cancellationIssued = false

    init(
        cancelRequest: @escaping @Sendable (PHAssetResourceDataRequestID) -> Void,
        onCancellation: @escaping @Sendable () -> Void = {}
    ) {
        self.cancelRequest = cancelRequest
        self.onCancellation = onCancellation
    }

    func setRequestID(_ requestID: PHAssetResourceDataRequestID) {
        lock.lock()
        let shouldCancel = cancellationRequested && !cancellationIssued
        if shouldCancel {
            cancellationIssued = true
        } else {
            self.requestID = requestID
        }
        lock.unlock()

        if shouldCancel { cancelRequest(requestID) }
    }

    @discardableResult
    func cancel() -> Bool {
        lock.lock()
        let isFirstCancellation = !cancellationRequested
        cancellationRequested = true
        let requestID = self.requestID
        self.requestID = nil
        let shouldCancel = requestID != nil && !cancellationIssued
        if shouldCancel { cancellationIssued = true }
        lock.unlock()

        if isFirstCancellation { onCancellation() }
        if shouldCancel, let requestID { cancelRequest(requestID) }
        return isFirstCancellation
    }
}

/// Drops redundant PhotoKit progress notifications before they create MainActor tasks.
nonisolated private final class ProgressUpdateThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastPublishedAt = 0.0

    init(minimumInterval: TimeInterval = 0.15) {
        self.minimumInterval = minimumInterval
    }

    func shouldPublish(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard time - lastPublishedAt >= minimumInterval else { return false }
        lastPublishedAt = time
        return true
    }
}

/// Streams PhotoKit resources in bounded chunks; it never stages a full asset in memory.
actor PhotoResourceStreamer {
    private let manager = PHAssetResourceManager.default()
    private let chunkSize = 2 * 1024 * 1024

    func digest(
        _ resource: PHAssetResource,
        allowICloudDownload: Bool,
        progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws -> FileContentDigest {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowICloudDownload
        let progressThrottle = ProgressUpdateThrottle()
        options.progressHandler = { value in
            guard progressThrottle.shouldPublish() else { return }
            Task { @MainActor in progress(value) }
        }

        let consumedChunk = DispatchSemaphore(value: 0)
        let requestManager = manager
        let requestCancellation = PhotoKitDataRequestCancellation { requestID in
            requestManager.cancelDataRequest(requestID)
        } onCancellation: {
            consumedChunk.signal()
        }
        let chunks = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(1)) { continuation in
            continuation.onTermination = { _ in requestCancellation.cancel() }
            let requestID = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                switch continuation.yield(data) {
                case .enqueued:
                    consumedChunk.wait()
                case .dropped:
                    continuation.finish(throwing: BackupTransferError.resourceReadFailed(String(localized: "transfer.readSpeedExceeded")))
                case .terminated:
                    break
                @unknown default:
                    continuation.finish(throwing: BackupTransferError.resourceReadFailed(String(localized: "transfer.resourceStreamInvalid")))
                }
            }, completionHandler: { error in
                if let error { continuation.finish(throwing: BackupTransferError.resourceReadFailed(error.localizedDescription)) }
                else { continuation.finish() }
            })
            requestCancellation.setRequestID(requestID)
        }

        var hasher = SHA256()
        var byteCount: Int64 = 0
        do {
            try await withTaskCancellationHandler {
                for try await data in chunks {
                    try Task.checkCancellation()
                    hasher.update(data: data)
                    byteCount += Int64(data.count)
                    consumedChunk.signal()
                }
            } onCancel: {
                requestCancellation.cancel()
            }
        } catch {
            requestCancellation.cancel()
            throw error
        }
        let sha256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileContentDigest(byteCount: byteCount, sha256: sha256)
    }

    func stream(_ resource: PHAssetResource, to client: RemoteStorageClient, path: String, allowICloudDownload: Bool, pauseGate: BackupPauseGate,
                progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in },
                bytesSent: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) async throws {
        let temporaryPath = path + ".uploading.tmp"
        try await client.beginFile(at: temporaryPath)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowICloudDownload
        let progressThrottle = ProgressUpdateThrottle()
        options.progressHandler = { value in
            guard progressThrottle.shouldPublish() else { return }
            Task { @MainActor in progress(value) }
        }
        let consumedChunk = DispatchSemaphore(value: 0)
        let requestManager = manager
        let requestCancellation = PhotoKitDataRequestCancellation { requestID in
            requestManager.cancelDataRequest(requestID)
        } onCancellation: {
            consumedChunk.signal()
        }

        do {
            let chunks = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(1)) { continuation in
                continuation.onTermination = { _ in requestCancellation.cancel() }
                let requestID = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                    switch continuation.yield(data) {
                    case .enqueued:
                        // Keep at most one pending PhotoKit chunk while the remote write completes.
                        consumedChunk.wait()
                    case .dropped:
                        continuation.finish(throwing: BackupTransferError.resourceReadFailed(String(localized: "transfer.readTooFast")))
                    case .terminated:
                        break
                    @unknown default:
                        continuation.finish(throwing: BackupTransferError.resourceReadFailed(String(localized: "transfer.resourceStreamInvalid")))
                    }
                }, completionHandler: { error in
                    if let error { continuation.finish(throwing: BackupTransferError.resourceReadFailed(error.localizedDescription)) }
                    else { continuation.finish() }
                })
                requestCancellation.setRequestID(requestID)
            }
            var buffer = Data()
            var pendingProgressBytes = 0
            var lastProgressUpdateAt = ProcessInfo.processInfo.systemUptime
            try await withTaskCancellationHandler {
                for try await data in chunks {
                    await pauseGate.waitUntilResumed()
                    try Task.checkCancellation()
                    buffer.append(data)
                    if buffer.count >= chunkSize {
                        try await client.write(buffer, to: temporaryPath)
                        consumedChunk.signal()
                        pendingProgressBytes += buffer.count
                        buffer = Data()
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastProgressUpdateAt >= 0.15 {
                            await bytesSent(pendingProgressBytes)
                            pendingProgressBytes = 0
                            lastProgressUpdateAt = now
                        }
                    } else {
                        // Acknowledge each callback so the PhotoKit producer only stays one chunk ahead.
                        consumedChunk.signal()
                    }
                }
            } onCancel: {
                requestCancellation.cancel()
            }
            if !buffer.isEmpty {
                try await client.write(buffer, to: temporaryPath)
                pendingProgressBytes += buffer.count
            }
            if pendingProgressBytes > 0 { await bytesSent(pendingProgressBytes) }
            try await client.finishFile(at: temporaryPath, renamingTo: path)
        } catch {
            requestCancellation.cancel()
            try? await client.removeFile(at: temporaryPath)
            throw error
        }
    }
}
