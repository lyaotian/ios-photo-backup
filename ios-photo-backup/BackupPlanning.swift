import Foundation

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

    static func relativeDirectory(for date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let year = DateFormatter()
        year.dateFormat = "yyyy"
        let month = DateFormatter()
        month.dateFormat = "yyyy-MM"
        return "\(year.string(from: date))/\(month.string(from: date))"
    }

    static func fileNames(for resources: [BackupResourceDescriptor], creationDate: Date?, localIdentifier: String) -> [String] {
        let base = datePrefix(creationDate) + "_" + shortIdentifier(localIdentifier)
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

    private static func datePrefix(_ date: Date?) -> String {
        guard let date else { return "UnknownDate" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    private static func shortIdentifier(_ identifier: String) -> String {
        let component = identifier.split(separator: "/").first.map(String.init) ?? identifier
        let safe = component.filter { $0.isLetter || $0.isNumber }
        return String(safe.prefix(8)).uppercased()
    }

    private static func safeExtension(_ value: String) -> String {
        let safe = value.lowercased().filter { $0.isLetter || $0.isNumber }
        return safe.isEmpty ? "dat" : safe
    }

    private static func safeKind(_ value: String) -> String {
        let safe = value.filter { $0.isLetter || $0.isNumber }
        return safe.isEmpty ? "resource" : safe
    }
}
