import Network
import Testing
@testable import ios_photo_backup

struct NetworkAccessPolicyTests {
    @Test func wifiOnlyRejectsCellularAndUnavailablePaths() {
        #expect(!SFTPConnectionService.NetworkAccessPolicy.isAllowed(
            status: .satisfied,
            usesWiFi: false,
            allowsCellularAccess: false
        ))
        #expect(!SFTPConnectionService.NetworkAccessPolicy.isAllowed(
            status: .unsatisfied,
            usesWiFi: true,
            allowsCellularAccess: true
        ))
    }

    @Test func cellularAccessCanBeEnabled() {
        #expect(SFTPConnectionService.NetworkAccessPolicy.isAllowed(
            status: .satisfied,
            usesWiFi: false,
            allowsCellularAccess: true
        ))
    }
}
