import Foundation
import Testing
@testable import FormSyConnector

struct FormSyUpdateTests {
    @Test func updaterPassesAPathWithoutSymlinkParentsToTheSOPImporter() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        let support = root.appendingPathComponent("support", isDirectory: true)
        try files.createDirectory(at: support, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: alias, withDestinationURL: support)

        var directory = try FormSyService.canonicalUpdateDirectory(alias)
        #expect(directory.lastPathComponent == "support")
        while directory.path != "/" {
            #expect(try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
            directory.deleteLastPathComponent()
        }
    }
}
