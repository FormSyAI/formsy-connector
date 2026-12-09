import Foundation
import Testing
@testable import FormSyConnector

struct PendingCodexChatTests {
    @Test func opensTheDocumentedComposerRouteWithTheExactWorktree() throws {
        let worktree = URL(fileURLWithPath: "/tmp/Connector workspace #1", isDirectory: true)
        let url = try #require(CodexService().newChatURL(in: worktree))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "codex")
        #expect(components.host == "new")
        #expect(components.queryItems == [.init(name: "path", value: worktree.resolvingSymlinksInPath().path)])
    }

    private let worktree = CodexWorktree(url: URL(fileURLWithPath: "/qa/worktree", isDirectory: true), name: "QA", branch: nil)
    private let otherWorktree = CodexWorktree(url: URL(fileURLWithPath: "/qa/other", isDirectory: true), name: "Other", branch: nil)
    private let openedAt = Date(timeIntervalSince1970: 1_800_000_000.5)

    @Test func keepsWaitingForTheFirstTurnWithoutSelectingExistingChats() {
        let pending = PendingCodexChat(worktreeID: worktree.id, existingSessionIDs: ["existing"], openedAt: openedAt)
        let resumed = session("existing", in: worktree, createdAt: openedAt)
        let historical = session("older", in: worktree, createdAt: openedAt.addingTimeInterval(-1))
        let elsewhere = session("elsewhere", in: otherWorktree, createdAt: openedAt)
        let newChat = session("new", in: worktree, createdAt: openedAt.addingTimeInterval(-0.5))
        let known = [resumed, historical, elsewhere]

        #expect(pending.match(known, in: worktree, now: openedAt.addingTimeInterval(30)) == .waiting)
        #expect(pending.match(known + [newChat], in: worktree, now: openedAt.addingTimeInterval(90)) == .found(newChat))
        #expect(pending.match(known + [newChat], in: worktree, now: openedAt.addingTimeInterval(300)) == .expired)
        #expect(pending.match([elsewhere], in: otherWorktree, now: openedAt) == .expired)
    }

    @Test func neverChoosesBetweenMultipleNewChats() {
        let pending = PendingCodexChat(worktreeID: worktree.id, existingSessionIDs: [], openedAt: openedAt)
        let withoutTimestamp = session("unknown", in: worktree, createdAt: nil)
        let newChat = session("new", in: worktree, createdAt: openedAt)
        let another = session("another", in: worktree, createdAt: openedAt)

        #expect(pending.match([withoutTimestamp], in: worktree, now: openedAt) == .waiting)
        #expect(pending.match([withoutTimestamp, newChat, another], in: worktree, now: openedAt) == .ambiguous)
    }

    private func session(_ id: String, in tree: CodexWorktree, createdAt: Date?) -> CodexSession {
        .init(id: id, title: id, cwd: tree.url, updatedAt: openedAt, createdAt: createdAt)
    }
}
