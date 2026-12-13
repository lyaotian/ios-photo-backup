import Foundation
import CryptoKit

struct BackupResourceDescriptor: Equatable, Sendable {
    let fileExtension: String
    let kind: String
}

enum BackupPlanning {
    static func queue(_ records: [BackupRecord]) -> [BackupRecord] {
        records
            .filter { $0.status == .pending || $0.status == .failed || $0.status == .uploading }
            .sorted {
                let leftDate = $0.creationDate ?? .distantPast
                let rightDate = $1.creationDate ?? .distantPast
                if leftDate != rightDate { return leftDate < rightDate }
                return $0.localIdentifier < $1.localIdentifier
            }
    }

    static func queue(_ records: [BackupRecord], backedUpIdentifiers: Set<String>) -> [BackupRecord] {
        pendingRecords(records, backedUpIdentifiers: backedUpIdentifiers).sorted {
            let leftDate = $0.creationDate ?? .distantPast
            let rightDate = $1.creationDate ?? .distantPast
            if leftDate != rightDate { return leftDate < rightDate }
            return $0.localIdentifier < $1.localIdentifier
        }
    }

    static func pendingRecords(_ records: [BackupRecord], backedUpIdentifiers: Set<String>) -> [BackupRecord] {
        records.filter { $0.status != .deletedLocally && !backedUpIdentifiers.contains($0.localIdentifier) }
    }

    nonisolated static func relativeDirectory(for date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let year = stableDateFormatter(format: "yyyy")
        let month = stableDateFormatter(format: "yyyy-MM")
        return "\(year.string(from: date))/\(month.string(from: date))"
    }

    nonisolated static func fileNames(for resources: [BackupResourceDescriptor], creationDate: Date?, localIdentifier: String) -> [String] {
        let base = datePrefix(creationDate) + "_" + identifierDigest(localIdentifier)
        return resourceFileNames(for: resources, base: base)
    }

    nonisolated private static func resourceFileNames(for resources: [BackupResourceDescriptor], base: String) -> [String] {
        let extensions = resources.map { safeExtension($0.fileExtension) }
        let counts = Dictionary(grouping: extensions, by: { $0 }).mapValues(\.count)
        var seen: [String: Int] = [:]

        return resources.enumerated().map { index, resource in
            let ext = extensions[index]
            let occurrence = seen[ext, default: 0]
            seen[ext] = occurrence + 1
            let suffix = (counts[ext] ?? 0) > 1
                ? "_\(safeKind(resource.kind))_\(occurrence + 1)"
                : ""
            return "\(base)\(suffix).\(ext)"
        }
    }

    nonisolated private static func datePrefix(_ date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let formatter = stableDateFormatter(format: "yyyyMMdd_HHmmss")
        return formatter.string(from: date)
    }

    nonisolated static func assetFileNameSuffix(_ fileName: String, localIdentifier: String) -> String? {
        let digest = identifierDigest(localIdentifier)
        guard let range = fileName.range(of: digest),
              range.lowerBound > fileName.startIndex,
              fileName[fileName.index(before: range.lowerBound)] == "_" else {
            return nil
        }
        return String(fileName[range.lowerBound...])
    }

    nonisolated static func legacyDateIndependentSuffix(from fileName: String) -> String? {
        let bytes = Array(fileName.utf8)
        guard bytes.count > 16,
              bytes[0..<8].allSatisfy({ (48...57).contains($0) }),
              bytes[8] == 95,
              bytes[9..<15].allSatisfy({ (48...57).contains($0) }),
              bytes[15] == 95 else {
            return nil
        }
        return String(fileName.dropFirst(16))
    }

    nonisolated private static func stableDateFormatter(format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!
        formatter.dateFormat = format
        return formatter
    }

    nonisolated private static func identifierDigest(_ identifier: String) -> String {
        let digest = SHA256.hash(data: Data(identifier.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func safeExtension(_ value: String) -> String {
        let safe = value.lowercased().filter { $0.isLetter || $0.isNumber }
        return safe.isEmpty ? "dat" : safe
    }

    nonisolated private static func safeKind(_ value: String) -> String {
        let safe = value.filter { $0.isLetter || $0.isNumber }
        return safe.isEmpty ? "resource" : safe
    }
}

struct RemoteResourceFingerprint: Equatable, Sendable {
    let relativePath: String
    let byteCount: Int64
    let sha256: String
}

struct FileContentDigest: Equatable, Sendable {
    let byteCount: Int64
    let sha256: String
}

enum RemoteBackupReconciliation {
    nonisolated static func filesMatch(expected: [RemoteResourceFingerprint], actualByPath: [String: RemoteResourceFingerprint]) -> Bool {
        !expected.isEmpty && expected.allSatisfy { expectedFile in
            actualByPath[expectedFile.relativePath] == expectedFile
        }
    }

    nonisolated static func destinationFingerprint(host: String, port: Int, username: String, basePath: String) -> String {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .joined(separator: "/")
        let value = "\(normalizedHost)|\(port)|\(normalizedUser)|\(normalizedPath)"
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
