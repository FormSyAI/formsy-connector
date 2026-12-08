import Foundation
import Testing
@testable import FormSyConnector

struct ConnectorSettingsTests {
    @Test func isolatedHomesKeepSeparatePreferences() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let other = home.appendingPathComponent("other", isDirectory: true)
        let normalDomain = ConnectorSettings.preferencesDomain(isolatedHome: nil)
        let domain = ConnectorSettings.preferencesDomain(isolatedHome: home)
        let otherDomain = ConnectorSettings.preferencesDomain(isolatedHome: other)
        let defaults = try #require(UserDefaults(suiteName: domain))
        let otherDefaults = try #require(UserDefaults(suiteName: otherDomain))
        defer { defaults.removePersistentDomain(forName: domain) }

        defaults.set("/test/repo", forKey: "repositoryPath")

        #expect(domain != normalDomain)
        #expect(domain == ConnectorSettings.preferencesDomain(isolatedHome: home.appendingPathComponent("./")))
        #expect(UserDefaults(suiteName: domain)?.string(forKey: "repositoryPath") == "/test/repo")
        #expect(otherDefaults.string(forKey: "repositoryPath") == nil)
    }
}
