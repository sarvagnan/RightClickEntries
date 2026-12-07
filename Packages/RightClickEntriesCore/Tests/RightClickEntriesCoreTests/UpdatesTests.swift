import Foundation
import Testing
@testable import RightClickEntriesCore

struct UpdatesTests {
    static let key = Data(repeating: 1, count: 32).base64EncodedString()
    static let feed = "https://github.com/sarvagnan/RightClickEntries/releases/latest/download/appcast.xml"

    @Test func availableWithKeyAndFeed() {
        #expect(UpdateAvailability.evaluate(isAppStore: false, publicKey: Self.key, feedURL: Self.feed) == .available)
        #expect(UpdateAvailability.evaluate(isAppStore: false, publicKey: " \(Self.key)\n", feedURL: Self.feed).isAvailable)
    }

    /// The App Store edition never updates itself, whatever its Info.plist says.
    @Test func appStoreNeverUpdates() {
        #expect(UpdateAvailability.evaluate(isAppStore: true, publicKey: Self.key, feedURL: Self.feed) == .appStore)
    }

    /// Until the owner generates the key pair, the updater stays off.
    @Test func emptyKeyTurnsTheUpdaterOff() {
        for key in [nil, "", "  ", "$(SPARKLE_PUBLIC_ED_KEY)"] {
            #expect(UpdateAvailability.evaluate(isAppStore: false, publicKey: key, feedURL: Self.feed) == .noPublicKey)
        }
        #expect(!UpdateAvailability.evaluate(isAppStore: false, infoDictionary: ["SUFeedURL": Self.feed, "SUPublicEDKey": ""]).isAvailable)
        #expect(UpdateAvailability.evaluate(isAppStore: false, infoDictionary: ["SUFeedURL": Self.feed, "SUPublicEDKey": Self.key]).isAvailable)
        #expect(UpdateAvailability.evaluate(isAppStore: false, infoDictionary: nil) == .noPublicKey)
    }

    @Test func malformedKeyTurnsTheUpdaterOff() {
        // A private key (64 bytes, the legacy format) pasted by mistake, or not base64 at all.
        let wrong = [Data(repeating: 1, count: 64).base64EncodedString(), "not a key", Data(repeating: 1, count: 31).base64EncodedString()]
        for key in wrong {
            #expect(UpdateAvailability.evaluate(isAppStore: false, publicKey: key, feedURL: Self.feed) == .invalidPublicKey)
        }
    }

    @Test func feedMustBeHTTPSOrLocalTestFeed() {
        let check = { (feed: String?) in UpdateAvailability.evaluate(isAppStore: false, publicKey: Self.key, feedURL: feed) }
        #expect(check(nil) == .invalidFeed)
        #expect(check("") == .invalidFeed)
        #expect(check("http://github.com/appcast.xml") == .invalidFeed)
        #expect(check("ftp://example.com/appcast.xml") == .invalidFeed)
        // The VM's update test.
        #expect(check("http://127.0.0.1:8787/appcast.xml") == .available)
        #expect(check("file:///tmp/appcast.xml") == .available)
    }

    @Test func refreshOnceForEachNewBuild() {
        #expect(ExtensionRefresh.isNeeded(lastBuild: nil, currentBuild: "3"))
        #expect(ExtensionRefresh.isNeeded(lastBuild: "2", currentBuild: "3"))
        #expect(ExtensionRefresh.isNeeded(lastBuild: "4", currentBuild: "3"))
        #expect(!ExtensionRefresh.isNeeded(lastBuild: "3", currentBuild: "3"))
    }

    /// Only this user's extension processes from before the app started are stopped.
    @Test func staleProcessesAreTheOldExtension() {
        let launch = Date(timeIntervalSince1970: 1_000)
        let processes = [
            ExtensionRefresh.RunningProcess(pid: 10, name: "RightClickEntriesExtension", userID: 501, started: launch - 3_600),
            ExtensionRefresh.RunningProcess(pid: 11, name: "RightClickEntriesExtension", userID: 501, started: launch + 2),
            ExtensionRefresh.RunningProcess(pid: 12, name: "RightClickEntriesExtension", userID: 502, started: launch - 60),
            ExtensionRefresh.RunningProcess(pid: 13, name: "RightClickEntries", userID: 501, started: launch - 60),
            ExtensionRefresh.RunningProcess(pid: 14, name: "Finder", userID: 501, started: launch - 60),
        ]
        #expect(ExtensionRefresh.staleExtensionProcesses(processes, executableName: "RightClickEntriesExtension",
                                                         userID: 501, appStarted: launch) == [10])
    }
}
