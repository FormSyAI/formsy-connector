import Foundation
import Testing
@testable import FormSyConnector

struct RepositoryAccessTests {
    @Test func restoresOnlyTheRememberedDirectory() throws {
        let suite = "com.formsy.connector.tests.bookmarks.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let selected = root.appendingPathComponent("selected", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        for folder in [selected, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        RepositoryAccess(defaults: defaults).remember(selected)
        let reopened = RepositoryAccess(defaults: defaults)
        #expect(reopened.restore(selected))
        #expect(!reopened.restore(other))
    }
}
