//
//  ios_photo_backupApp.swift
//  ios-photo-backup
//
//  Created by Yaotian on 2026/12/12.
//

import SwiftUI
import SwiftData

@main
struct ios_photo_backupApp: App {
    var sharedModelContainer: ModelContainer = {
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
