import Foundation
import Testing
@testable import FormSyConnector

struct CommandRunnerTests {
    @Test func protectsOnlyManagedCommandsThatCanRefreshLogin() {
        let authCommands = [["auth", "status", "--json"], ["doctor", "project"], ["project", "show"],
                            ["project", "discover"], ["project", "bind"], ["native", "collector-identity"],
                            ["native", "upload-context"], ["native", "stream-receipt"], ["history-prepare", "--allow-upload"],
                            ["sync", "--scope-helper", "/bin/formsy"], ["upload-approve", "--scope-helper", "/bin/formsy"],
                            ["upload-status", "--wait-server", "12s"], ["upload-status", "--wait-server=12s"]]
        let localCommands = [["version", "--json"], ["capture", "context"], ["capture", "status"], ["doctor", "codex"],
                             ["project", "local-identity"], ["upload-status", "--state", "/local"], ["context"],
                             ["download"], ["sync", "--history-preview"], ["history-candidates"]]
        #expect(authCommands.allSatisfy(FormSyService.canRefreshLogin))
        #expect(!localCommands.contains(where: FormSyService.canRefreshLogin))
    }

    @Test func longerGraceLetsTimedOutProcessFinishItsTerminationHandler() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("finished")
        let command = "trap '/bin/sleep 1.2; printf finished > \"$1\"; exit 0' TERM; while :; do /bin/sleep 0.03; done"
        do {
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sh"),
                                            ["-c", command, "test", marker.path], timeout: 0.5, terminationGrace: 3)
            Issue.record("The command should have timed out after completing its termination handler")
        } catch let error as ConnectorError {
            #expect(error.localizedDescription.contains("执行超时"))
        }
        #expect(files.fileExists(atPath: marker.path))
    }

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
