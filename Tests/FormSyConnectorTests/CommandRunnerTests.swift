import Foundation
import Testing
@testable import FormSyConnector

struct CommandRunnerTests {
    @Test func timeoutStopsChildrenThatIgnoreTermination() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("finished")
        let command = "trap '' TERM; (/bin/sleep 1.5; printf finished > \"$1\") & wait"

        do {
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sh"),
                                            ["-c", command, "test", marker.path], timeout: 0.2)
            Issue.record("The command should have timed out")
        } catch let error as ConnectorError {
            #expect(error.localizedDescription.contains("执行超时"))
        }
        try await Task.sleep(for: .milliseconds(700))
        #expect(!files.fileExists(atPath: marker.path))
    }
}
