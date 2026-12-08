import Darwin
import Foundation
import Testing
@testable import FormSyConnector

struct WorktreeTests {
    @Test func findsPhysicalAttachmentKeysAndShowsTheChatOnlyInItsAttachedWorktree() async throws {
        let fixture = try WorktreeFixture()
        defer { fixture.remove() }
        try await fixture.initializeRepository()
        try FileManager.default.createDirectory(at: fixture.linked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await fixture.git(["worktree", "add", "--detach", fixture.linked.path])

        let resolved = try #require(realpath(fixture.linked.path, nil))
        defer { free(resolved) }
        let attachmentPath = String(cString: resolved)
        let foundationPath = fixture.linked.resolvingSymlinksInPath().path
        try #require(attachmentPath != foundationPath)
        let codex = CodexService(executable: try fixture.appServer(attachmentPath: attachmentPath),
                                 managedWorktreeDirectory: fixture.managed)

        let projects = try await codex.codexWorktreeProjects()
        #expect(projects.map(\.name) == ["Fixture Project"])
        #expect(projects.first?.worktrees.map(\.id) == [foundationPath])
        let linked = try #require(projects.first?.worktrees.first)
        let linkedChats = try await codex.sessions(in: linked.url)
        let originalChats = try await codex.sessions(in: fixture.primary)
        #expect(linkedChats.map(\.title) == ["Attached chat"])
        #expect(originalChats.map(\.title) == ["Direct chat"])
    }

    @Test func keepsTheNewWorktreeAndReportsFailedPostCheckoutHook() async throws {
        let fixture = try WorktreeFixture()
        defer { fixture.remove() }
        try await fixture.initializeRepository()
        let hook = fixture.hooks.appendingPathComponent("post-checkout")
        try fixture.writeExecutable("#!/bin/sh\necho 'fixture checkout hook failed' >&2\nexit 37\n", to: hook)

        let codex = CodexService(managedWorktreeDirectory: fixture.managed)
        let source = try #require(await codex.worktrees(in: fixture.primary).first)
        let result = try await codex.createWorktree(from: source, branch: "qa/checkout-hook")
        #expect(result.warning == "fixture checkout hook failed")
        #expect(result.worktree.branch == "qa/checkout-hook")
        let contents = try await codex.worktrees(in: result.worktree.url)
        #expect(contents.contains(result.worktree))
    }
}

private struct WorktreeFixture {
    let directory: URL
    var primary: URL { directory.appendingPathComponent("primary", isDirectory: true) }
    var managed: URL { directory.appendingPathComponent("worktrees", isDirectory: true) }
    var linked: URL { managed.appendingPathComponent("checkout/linked", isDirectory: true) }
    var hooks: URL { directory.appendingPathComponent("hooks", isDirectory: true) }

    init() throws {
        directory = URL(fileURLWithPath: "/tmp/formsy-worktrees-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func initializeRepository() async throws {
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
        try await git(["init", "--initial-branch=main"])
        try await git(["config", "core.hooksPath", hooks.path])
        try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                       "commit", "--no-gpg-sign", "--allow-empty", "-m", "Fixture"])
    }

    func git(_ arguments: [String]) async throws {
        let result = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/git"), arguments, cwd: primary)
        try #require(result.status == 0, "Git fixture command failed: \(String(decoding: result.stderr, as: UTF8.self))")
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func writeExecutable(_ script: String, to destination: URL) throws {
        try Data(script.utf8).write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
    }

    func appServer(attachmentPath: String) throws -> URL {
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
        }
        let projects = try json(["data": [["id": "project", "name": "Fixture Project", "roots": [["path": primary.path]]]]])
        let ownership = try json(["data": [["threadId": "attached"]]])
        let attachment = try json(["data": [["attachmentType": "worktree", "identityKey": attachmentPath]]])
        let attached = ["id": "attached", "name": "Attached chat", "cwd": primary.path, "projectId": "project"]
        let direct = ["id": "direct", "name": "Direct chat", "cwd": primary.path, "projectId": "project"]
        let attachedSession = try json(["data": [attached]])
        let primarySessions = try json(["data": [attached, direct]])
        let primaryPath = try json(primary.path)
        let physicalPath = try json(attachmentPath)
        let executable = directory.appendingPathComponent("app-server")
        try writeExecutable("""
            #!/bin/sh
            while IFS= read -r request; do
                id=$(printf '%s' "$request" | /usr/bin/sed -nE 's/.*"id":([0-9]+).*/\\1/p')
                [ -n "$id" ] || continue
                result='{"data":[]}'
                case "$request" in
                    *'"method":\(try json("project/list"))'*) result='\(projects)' ;;
                    *'"method":\(try json("thread/attachmentOwner/list"))'*)
                        case "$request" in *'"identityKey":\(physicalPath)'*) result='\(ownership)' ;; esac ;;
                    *'"method":\(try json("thread/attachment/list"))'*)
                        case "$request" in *'"threadId":"attached"'*) result='\(attachment)' ;; esac ;;
                    *'"method":\(try json("thread/list"))'*)
                        case "$request" in
                            *'"includedThreadIds"'*) result='\(attachedSession)' ;;
                            *'\(primaryPath)'*) result='\(primarySessions)' ;;
                        esac ;;
                esac
                printf '{"id":%s,"result":%s}\\n' "$id" "$result"
            done
            """, to: executable)
        return executable
    }
}
