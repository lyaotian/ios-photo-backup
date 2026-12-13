//
//  ios_photo_backupApp.swift
//  ios-photo-backup
//
//  Created by Yaotian on 2026/12/12.
//

import SwiftUI
import SwiftData
import os

struct AppErrorLogEntry: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let category: String
    let message: String
}

@MainActor
final class AppErrorLogStore {
    static let shared = AppErrorLogStore()

    private let lock = NSLock()
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ios-photo-backup",
        category: "Errors"
    )
    private let fileURL: URL?
    private var storedEntries: [AppErrorLogEntry] = []
    private let maximumEntryCount = 500

    private convenience init() {
        self.init(fileURL: FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?.appendingPathComponent("ErrorLogs.json"))
    }

    init(fileURL: URL?) {
        self.fileURL = fileURL

        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            storedEntries = try JSONDecoder().decode(
                [AppErrorLogEntry].self,
                from: Data(contentsOf: fileURL)
            )
        } catch {
            logger.error("Failed to load local error log: \(error.localizedDescription, privacy: .private)")
        }
    }

    func record(category: String, error: Error) {
        record(category: category, message: error.localizedDescription)
    }

    func record(category: String, message: String) {
        logger.error("[\(category, privacy: .public)] \(message, privacy: .private)")
        lock.lock()
        defer { lock.unlock() }

        storedEntries.append(AppErrorLogEntry(
            id: UUID(),
            timestamp: Date(),
            category: category,
            message: message
        ))
        if storedEntries.count > maximumEntryCount {
            storedEntries.removeFirst(storedEntries.count - maximumEntryCount)
        }
        do {
            try persistEntries()
        } catch {
            logger.error("Failed to persist local error log: \(error.localizedDescription, privacy: .private)")
        }
    }

    func load() -> [AppErrorLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storedEntries.sorted { $0.timestamp > $1.timestamp }
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }

        let previousEntries = storedEntries
        storedEntries = []
        do {
            try persistEntries()
        } catch {
            storedEntries = previousEntries
            throw error
        }
    }

    private func persistEntries() throws {
        guard let fileURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(storedEntries)
        try data.write(to: fileURL, options: .atomic)
    }
}

enum LaunchDiagnostics {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "ios-photo-backup"
    private static let signposter = OSSignposter(subsystem: subsystem, category: "Launch")
    private static let logger = Logger(subsystem: subsystem, category: "Launch")

    static func begin(_ name: StaticString) -> OSSignpostIntervalState {
        signposter.beginInterval(name)
    }

    static func end(_ name: StaticString, _ state: OSSignpostIntervalState) {
        signposter.endInterval(name, state)
    }

    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }

    static func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }
}

@main
struct ios_photo_backupApp: App {
    var sharedModelContainer: ModelContainer = {
        let interval = LaunchDiagnostics.begin("ModelContainer.Create")
        defer { LaunchDiagnostics.end("ModelContainer.Create", interval) }

        let schema = Schema([
            BackupRecord.self,
            ServerBackupState.self,
            ServerConfiguration.self,
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            AppErrorLogStore.shared.record(category: String(localized: "errorLog.category.appDataInitialization"), error: error)
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(sharedModelContainer)
    }
}
