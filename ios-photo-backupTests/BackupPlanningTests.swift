import Foundation
import SwiftData
import Testing
@testable import ios_photo_backup

struct BackupPlanningTests {
    @Test @MainActor func queueKeepsRetryableRecordsInStableOldestFirstOrder() {
        let old = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)
        let records = [
            BackupRecord(localIdentifier: "z-new", mediaType: 1, creationDate: newer),
            BackupRecord(localIdentifier: "done", mediaType: 1, creationDate: old, status: .completed),
            BackupRecord(localIdentifier: "b-old", mediaType: 1, creationDate: old, status: .failed),
            BackupRecord(localIdentifier: "a-old", mediaType: 1, creationDate: old, status: .uploading),
            BackupRecord(localIdentifier: "deleted", mediaType: 1, creationDate: old, status: .deletedLocally),
            BackupRecord(localIdentifier: "unknown", mediaType: 1, creationDate: nil),
        ]

        let queuedIDs = BackupPlanning.queue(records).map(\.localIdentifier)
        #expect(queuedIDs == ["unknown", "a-old", "b-old", "z-new"])
    }

    @Test func relativeDirectoryUsesYearAndMonthAndHandlesMissingDate() {
        #expect(BackupPlanning.relativeDirectory(for: nil) == "UnknownDate")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2024, month: 2, day: 3, hour: 12))!
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy/yyyy-MM"
        #expect(BackupPlanning.relativeDirectory(for: date) == formatter.string(from: date))
    }

    @Test func distinctResourceTypesShareAnAssetNameWithoutColliding() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let date = calendar.date(from: DateComponents(year: 2024, month: 2, day: 3, hour: 4, minute: 5, second: 6))!
        let names = BackupPlanning.fileNames(
            for: [
                BackupResourceDescriptor(fileExtension: "HEIC", kind: "photo"),
                BackupResourceDescriptor(fileExtension: "mov", kind: "pairedVideo"),
            ],
            creationDate: date,
            localIdentifier: "AB12CD34-extra/0"
        )
        let stems = names.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        #expect(stems[0] == stems[1])
        #expect(names.map { URL(fileURLWithPath: $0).pathExtension } == ["heic", "mov"])
        #expect(stems[0].hasPrefix("20240203_040506_"))
    }

    @Test func differentAssetsWithSameShortIdentifierPrefixGetDistinctNames() {
        let resources = [BackupResourceDescriptor(fileExtension: "jpeg", kind: "photo")]
        let date = Date(timeIntervalSince1970: 1_704_000_000)
        let first = BackupPlanning.fileNames(
            for: resources,
            creationDate: date,
            localIdentifier: "AB12CD34-first/0"
        )
        let second = BackupPlanning.fileNames(
            for: resources,
            creationDate: date,
            localIdentifier: "AB12CD34-second/0"
        )

        #expect(first[0] != second[0])
        #expect(first == BackupPlanning.fileNames(
            for: resources,
            creationDate: date,
            localIdentifier: "AB12CD34-first/0"
        ))
    }

    @Test func repeatedExtensionsGetUniqueSanitizedNames() {
        let names = BackupPlanning.fileNames(
            for: [
                BackupResourceDescriptor(fileExtension: "jpeg", kind: "photo/original"),
                BackupResourceDescriptor(fileExtension: "jpeg", kind: "adjustment data"),
            ],
            creationDate: nil,
            localIdentifier: "ab-cd/1"
        )
        #expect(names.allSatisfy { $0.hasPrefix("UnknownDate_") })
        #expect(names[0].hasSuffix("_photooriginal_1.jpeg"))
        #expect(names[1].hasSuffix("_adjustmentdata_2.jpeg"))
        #expect(Set(names).count == names.count)
    }

    @Test @MainActor func queueForDestinationIncludesAssetsBackedUpElsewhere() {
        let records = [
            BackupRecord(localIdentifier: "on-this-server", mediaType: 1, creationDate: nil),
            BackupRecord(localIdentifier: "on-another-server", mediaType: 1, creationDate: nil, status: .completed),
            BackupRecord(localIdentifier: "deleted", mediaType: 1, creationDate: nil, status: .deletedLocally),
        ]

        let queue = BackupPlanning.queue(records, backedUpIdentifiers: ["on-this-server"])
        #expect(queue.map(\.localIdentifier) == ["on-another-server"])
    }

    @Test func remoteVerificationRequiresEveryResourceHashToMatch() {
        let photo = RemoteResourceFingerprint(relativePath: "2024/2024-01/photo.heic", byteCount: 12, sha256: "photo-hash")
        let pairedVideo = RemoteResourceFingerprint(relativePath: "2024/2024-01/photo.mov", byteCount: 30, sha256: "video-hash")
        let exactFiles = [photo.relativePath: photo, pairedVideo.relativePath: pairedVideo]

        #expect(RemoteBackupReconciliation.filesMatch(expected: [photo, pairedVideo], actualByPath: exactFiles))
        #expect(!RemoteBackupReconciliation.filesMatch(expected: [photo, pairedVideo], actualByPath: [photo.relativePath: photo]))
        #expect(!RemoteBackupReconciliation.filesMatch(
            expected: [photo],
            actualByPath: [photo.relativePath: RemoteResourceFingerprint(relativePath: photo.relativePath, byteCount: 12, sha256: "different-hash")]
        ))
        #expect(!RemoteBackupReconciliation.filesMatch(expected: [], actualByPath: [:]))
    }

    @Test func changingRemoteDirectoryChangesDestinationFingerprint() {
        let original = RemoteBackupReconciliation.destinationFingerprint(host: "PC.local", port: 22, username: "backup", basePath: "Photos/2024")
        let normalizedSame = RemoteBackupReconciliation.destinationFingerprint(host: "pc.local", port: 22, username: "backup", basePath: "/Photos/2024/")
        let differentDirectory = RemoteBackupReconciliation.destinationFingerprint(host: "pc.local", port: 22, username: "backup", basePath: "Photos/New")

        #expect(original == normalizedSame)
        #expect(original != differentDirectory)
    }

    @Test @MainActor func backupStateIdentityIncludesTheRemoteComputer() {
        let firstComputer = ServerBackupState(serverIdentifier: "pc-one", assetIdentifier: "asset-1")
        let secondComputer = ServerBackupState(serverIdentifier: "pc-two", assetIdentifier: "asset-1")
        let samePair = ServerBackupState(serverIdentifier: "pc-one", assetIdentifier: "asset-1")

        #expect(firstComputer.key != secondComputer.key)
        #expect(firstComputer.key == samePair.key)
    }

    @Test @MainActor func dashboardSummaryCountsOnlySelectedServerAndActiveAssets() async throws {
        let schema = Schema([BackupRecord.self, ServerBackupState.self, ServerConfiguration.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        context.insert(BackupRecord(localIdentifier: "pending", mediaType: 1, creationDate: nil))
        context.insert(BackupRecord(localIdentifier: "backed-up", mediaType: 2, creationDate: nil))
        context.insert(BackupRecord(localIdentifier: "deleted", mediaType: 1, creationDate: nil, status: .deletedLocally))
        context.insert(ServerBackupState(
            serverIdentifier: "pc-one",
            assetIdentifier: "backed-up",
            isBackedUp: true,
            totalBytes: 123,
            destinationFingerprint: "destination-one"
        ))
        context.insert(ServerBackupState(
            serverIdentifier: "pc-two",
            assetIdentifier: "pending",
            isBackedUp: true,
            totalBytes: 456,
            destinationFingerprint: "destination-one"
        ))
        try context.save()

        let summary = try await BackupLibraryIndex(modelContainer: container).dashboardSummary(
            serverIdentifier: "pc-one",
            destinationFingerprint: "destination-one"
        )

        #expect(summary.assetCount == 2)
        #expect(summary.videoCount == 1)
        #expect(summary.completedCount == 1)
        #expect(summary.pendingCount == 1)
        #expect(summary.completedBytes == 123)
    }
}

struct AppErrorLogStoreTests {
    @Test @MainActor func errorLogsPersistAndCanBeCleared() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("ErrorLogs.json")
        let store = AppErrorLogStore(fileURL: fileURL)
        store.record(category: "测试", message: "模拟错误")

        let reloadedStore = AppErrorLogStore(fileURL: fileURL)
        #expect(reloadedStore.load().count == 1)
        #expect(reloadedStore.load().first?.category == "测试")
        #expect(reloadedStore.load().first?.message == "模拟错误")

        try reloadedStore.clear()
        #expect(reloadedStore.load().isEmpty)
    }
}
