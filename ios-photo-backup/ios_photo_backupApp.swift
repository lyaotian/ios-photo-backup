//
//  ios_photo_backupApp.swift
//  ios-photo-backup
//
//  Created by Yaotian on 2026/12/12.
//

import SwiftUI
import SwiftData
import os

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
