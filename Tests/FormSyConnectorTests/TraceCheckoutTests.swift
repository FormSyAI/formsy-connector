import Foundation
import Testing
@testable import FormSyConnector

struct TraceCheckoutTests {
    @Test func sameNamedTraceRepositoriesKeepIndependentCheckoutsAndReuseLegacyData() async throws {
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("formsy-trace-checkout-\(UUID())", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: parent) }

        let git = parent.appendingPathComponent("git-fixture")
        let script = """
        #!/bin/bash
        set -eu
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
        if [[ "${3-}" == clone ]]; then
          /usr/bin/git init --quiet "${@: -1}"
          exec /usr/bin/git -C "${@: -1}" remote add origin "${@: -2:1}"
        fi
        exec /usr/bin/git "$@"
        """
        try script.write(to: git, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)

        let firstRemote = "https://github.com/first-team/private-traces.git"
        let secondRemote = "https://github.com/second-team/private-traces.git"
        let legacy = parent.appendingPathComponent("private-traces", isDirectory: true)
        _ = try await FormSyService.runChecked(git, ["-c", "core.hooksPath=/dev/null", "clone", "--no-checkout", "--origin",
                                                       "origin", "--", firstRemote, legacy.path])

        let first = try await FormSyService.splitDataCheckout(remote: firstRemote, directory: parent, git: git)
        #expect(first.path == legacy.resolvingSymlinksInPath().standardizedFileURL.path)

        let second = try await FormSyService.splitDataCheckout(remote: secondRemote, directory: parent, git: git)
        #expect(second != first)
        #expect(try await FormSyService.splitDataCheckout(remote: secondRemote, directory: parent, git: git) == second)
        let firstTarget = try await FormSyService.runChecked(git, ["remote", "get-url", "--push", "origin"], cwd: first)
        let secondTarget = try await FormSyService.runChecked(git, ["remote", "get-url", "--push", "origin"], cwd: second)
        #expect(firstTarget.text.trimmingCharacters(in: .newlines) == firstRemote)
        #expect(secondTarget.text.trimmingCharacters(in: .newlines) == secondRemote)
    }
}
