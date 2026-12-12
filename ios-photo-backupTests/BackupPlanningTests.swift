import Foundation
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
        #expect(names == ["20240203_040506_AB12CD34.heic", "20240203_040506_AB12CD34.mov"])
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
        #expect(names == ["UnknownDate_ABCD_photooriginal_1.jpeg", "UnknownDate_ABCD_adjustmentdata_2.jpeg"])
        #expect(Set(names).count == names.count)
    }
}
