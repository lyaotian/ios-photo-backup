# Copilot Instructions

## Repository overview

This is a SwiftUI iOS app for backing up the full Photos library to a remote computer over SFTP. It uses:

- Swift 5, SwiftUI, SwiftData, PhotoKit, and Keychain Services.
- Citadel/SwiftNIO SSH for SFTP.
- A Swift Testing unit-test target plus an XCTest UI-test target.
- An Xcode project in `.xcproj` JSON-style project format.

The implemented app is a foreground-only workflow with a 3-tab UI: backup, cleanup, and settings. Keep PhotoKit operations, SwiftData updates, and remote I/O separated by the existing layers.

## Build and test commands

List the scheme and targets:

```sh
xcodebuild -list -project ios-photo-backup.xcodeproj
```

Build the app for the iOS Simulator:

```sh
xcodebuild -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  build
```

Use a simulator name that is installed locally if `iPhone 16` is unavailable.

Run the complete unit-test target:

```sh
xcodebuild -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  test
```

Run one Swift Testing test method. The test name is the method name from `ios-photo-backupTests/BackupPlanningTests.swift`:

```sh
xcodebuild -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -only-testing:ios-photo-backupTests/BackupPlanningTests/relativeDirectoryUsesYearAndMonthAndHandlesMissingDate \
  test
```

To run the entire unit-test class:

```sh
xcodebuild -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -only-testing:ios-photo-backupTests/BackupPlanningTests \
  test
```

There is no configured SwiftLint/SwiftFormat or other lint command. Build and test the Xcode scheme rather than adding a separate lint tool.

## Architecture and data flow

- `ios-photo-backup/ios_photo_backupApp.swift` creates the single SwiftData `ModelContainer` and schema: `BackupRecord`, `ServerBackupState`, and `ServerConfiguration`.
- `ContentView.swift` owns the SwiftUI screen flow, photo-library authorization, gallery scanning, tab navigation, and backup/cleanup actions.
- `BackupPlanning.swift` defines queue ordering, remote directory layout, filename generation, destination fingerprints, and remote reconciliation matching rules.
- `BackupModels.swift` defines the SwiftData models. `ServerBackupState` is the `(serverIdentifier, assetIdentifier)` backup record used to distinguish the same photo backed up to different computers.
- `BackupCoordinator.swift` is the foreground backup state machine. It scans pending/failed/uploading records, streams PhotoKit resources, updates progress, pauses/resumes, and batches SwiftData writes.
- `RemoteStorageClient.swift` is the protocol boundary for remote storage. `PhotoResourceStreamer` implements bounded PhotoKit streaming and remote temp-file writes.
- `SFTPRemoteStorageClient.swift` is the Citadel SFTP implementation. `SFTPConnectionService.swift` verifies host credentials and creates/probes the remote base directory.
- `BackupReconciliationService.swift` verifies remote files by recomputing local and remote SHA-256 digests and resource sizes.
- `KeychainCredentialStore.swift` persists passwords in Keychain; only a credential identifier is stored in `ServerConfiguration`.

The README is a product and implementation design document. It includes broader protocol/milestone goals, but the code currently implements SFTP rather than SMB/FTP/FTPS.

## Codebase conventions

- User-facing text is primarily Simplified Chinese. Match the existing language and tone for UI strings and localized errors.
- Preserve the existing Swift concurrency style: new app types commonly use Swift 5 MainActor isolation; network and PhotoKit stream code uses `@MainActor`, `Sendable`, `actor`, and async APIs.
- Keep remote writes atomic: write to a path ending in `.uploading.tmp`, then rename to the final filename. Clean up temp files on failure.
- Stream PhotoKit resources with bounded chunks. Do not load whole assets or add full-image staging files unless the existing API specifically requires it.
- Use `PHAssetResource.assetResources(for:)` and `BackupPlanning.fileNames` so Live Photos and repeated resource extensions keep deterministic, collision-free remote names.
- Remote paths use `<year>/<yyyy-MM>/`; assets without a creation date use `UnknownDate`.
- Photo queue order is oldest first, with `nil` creation dates first, then `localIdentifier` as a stable tie-breaker.
- A destination is identified by normalized host, port, username, and base path. Changes to that tuple must change `ServerBackupState.destinationFingerprint`.
- Mark backup state by the selected server, not only by global `BackupRecord.status`. Backups completed for one server must not suppress uploads for a different server.
- SwiftData changes should be batched or explicitly saved in the existing coordinator patterns; avoid saving the context for every resource.
- Passwords and credentials belong in `KeychainCredentialStore`; do not add credentials to SwiftData models or display them in UI state.
- Cleanup actions must retain the iCloud deletion warning and require the system `PHPhotoLibrary` deletion confirmation flow.
- The HTML files in `design/` are design mockups, not runtime source or routing entry points.
