import Foundation
import Testing
@testable import FormSyConnector

struct PrivateTraceSyncTests {
    private let server = "3942be8d-0f47-4f46-8846-75b52a81280b"
    private let project = "project-1"
    private let connection = "private-trace"
    private let source = "source-1"
    private var connections: [String: String] { ["\(server):\(project)": connection] }

    @Test func captureHealthTracksTheWorkerIndependentlyOfTraceDelivery() {
        var snapshot = FormSyDiagnostics()
        snapshot.captureEnabled = true
        snapshot.workerState = "running"
        snapshot.serverIngested = "pending"
        #expect(LinkStatus.localCapture(snapshot, recovering: false).label == "采集正常")

        snapshot.workerState = "not_running"
        snapshot.serverIngested = "ingested"
        #expect(LinkStatus.localCapture(snapshot, recovering: false).label == "监听已断开")
        #expect(LinkStatus.localCapture(snapshot, recovering: true).label == "正在恢复监听")

        snapshot.captureEnabled = false
        #expect(LinkStatus.localCapture(snapshot, recovering: false).label == "采集已暂停")
        #expect(LinkStatus.localCapture(nil, recovering: false).label == "正在检查采集")
    }

    @Test func captureHeartbeatRequiresARecentTimestamp() throws {
        let now = try Date.ISO8601FormatStyle().parse("2026-12-09T03:02:00Z")
        let stamp = "2026-12-09T03:01:45.500Z"
        #expect(FormSyService.recentCaptureHeartbeat(stamp, now: now) == now.addingTimeInterval(-14.5))
        #expect(FormSyService.recentCaptureHeartbeat("2026-12-09T02:59:59.999Z", now: now) == nil)
        #expect(FormSyService.recentCaptureHeartbeat("2026-12-09T03:02:00.001Z", now: now) == nil)
        #expect(FormSyService.recentCaptureHeartbeat("invalid", now: now) == nil)
    }

    @Test func backgroundSyncRequiresEvidenceOfARecentLaunch() {
        let now = Date()
        let prior = now.addingTimeInterval(-120)
        #expect(PrivateTraceSync.canUseBackgroundAgent(.enabled, lastStart: prior, now: now))
        #expect(!PrivateTraceSync.canUseBackgroundAgent(.enabled, lastStart: nil, now: now))
        #expect(!PrivateTraceSync.canUseBackgroundAgent(.enabled, lastStart: now.addingTimeInterval(-151), now: now))
        #expect(!PrivateTraceSync.canUseBackgroundAgent(.enabled, lastStart: now.addingTimeInterval(1), now: now))
        #expect(!PrivateTraceSync.canUseBackgroundAgent(.requiresApproval, lastStart: prior, now: now))
    }

    private func upload() -> FormSyService.JSON {
        let worktree = String(repeating: "a", count: 64)
        return [
            "pending": 0, "upload_revoked": false, "requires_reauthorization": 0,
            "consent": ["revision": UUID().uuidString, "source_session_id": source,
                        "worktree_id": worktree, "history_approved": false, "tool_upload": false],
            "consent_scope": ["server_id": server, "project_id": project,
                              "connection_id": connection, "worktree_id": worktree],
        ]
    }

    @Test func autoSyncRequiresAnExistingGrantForTheConfiguredPrivateConnection() {
        let valid = upload()
        #expect(PrivateTraceGrant(valid, source: source, configuredConnections: connections)?.connection == connection)
        #expect(PrivateTraceGrant(valid, source: "other-source", configuredConnections: connections) == nil)
        #expect(PrivateTraceGrant(valid, source: source, configuredConnections: [:]) == nil)
        #expect(PrivateTraceGrant(valid, source: source, configuredConnections: ["\(server):\(project)": "new-trace"]) == nil)
        var changed = valid
        changed.removeValue(forKey: "consent")
        #expect(PrivateTraceGrant(changed, source: source, configuredConnections: connections) == nil)
        changed = valid
        changed["upload_revoked"] = true
        #expect(PrivateTraceGrant(changed, source: source, configuredConnections: connections) == nil)
        changed = valid
        changed["requires_reauthorization"] = 1
        #expect(PrivateTraceGrant(changed, source: source, configuredConnections: connections) == nil)
        var grant = valid["consent"] as? FormSyService.JSON ?? [:]
        grant["worktree_id"] = String(repeating: "b", count: 64)
        changed = valid
        changed["consent"] = grant
        #expect(PrivateTraceGrant(changed, source: source, configuredConnections: connections) == nil)
    }

    @Test func attachedSessionsCanUseOtherTrackedWorktreesOfTheSameRepository() {
        let primary = URL(fileURLWithPath: "/repo")
        let linked = URL(fileURLWithPath: "/linked")
        let group = ConnectorWorktreeGroup(name: "repo", root: primary,
                                           worktrees: [.init(url: primary, name: "repo", branch: "main"),
                                                       .init(url: linked, name: "linked", branch: nil)])
        let rows: [String: FormSyService.JSON] = [
            source: ["source_session_id": source, "repository": primary.path, "offset": 5, "commit_relations": 2],
            "other-source": ["source_session_id": "other-source", "repository": "/other"],
            "inconsistent": ["source_session_id": "different", "repository": primary.path],
        ]
        let all = PrivateTraceSync.candidates(in: ["schema_version": 1, "sessions": rows], groups: [group], untracked: [])
        #expect(Set(all.map(\.key)) == ["\(source):/repo", "\(source):/linked"])
        #expect(all.allSatisfy { $0.collected == [5, 0, 2, 0] })
        let tracked = PrivateTraceSync.candidates(in: ["schema_version": 1, "sessions": rows],
                                                  groups: [group], untracked: [primary.path])
        #expect(tracked.map(\.worktree) == [linked])
    }

    @Test func newCommitRelationsTriggerSyncAndAnUnchangedSnapshotWaitsForRetry() {
        func stamp(_ commits: Int) -> PrivateTraceSync.Watermark {
            .init(collected: [40, 3, commits, 1], files: [], server: server, connections: connections)
        }
        let original = stamp(2)
        let now = Date()
        let complete = PrivateTraceSync.Attempt(watermark: original, checkedAt: now, retryAt: nil)
        #expect(!complete.isDue(for: original, at: now.addingTimeInterval(300)))
        #expect(complete.isDue(for: stamp(3), at: now))
        let waiting = PrivateTraceSync.Attempt(watermark: original, checkedAt: now, retryAt: now.addingTimeInterval(60))
        #expect(!waiting.isDue(for: stamp(3), at: now))
        #expect(waiting.isDue(for: original, at: now.addingTimeInterval(60)))
    }

    @Test func inactiveWorktreeUsesExactTargetAndPreservesSessionCAS() throws {
        let worktree = URL(fileURLWithPath: "/tmp/formsy-target").resolvingSymlinksInPath()
        let task = "4c399afa-5d0f-4ab9-bc57-700887f85e38"
        let target: FormSyService.JSON = [
            "repository": worktree.path, "repository_identity": "git:saved", "worktree_id": "target",
            "scope_context_revision": 2,
        ]
        var context: FormSyService.JSON = [
            "source_session_id": source, "repository": "/other", "repository_identity": "git:other",
            "worktree_id": "other", "scope_context_revision": 3,
            "context_revision": 7, "active_task_id": task, "target": target,
        ]
        func arguments() throws -> [String] {
            try FormSyService.uploadTaskArguments(context, source: source, worktree: worktree,
                                                   repositoryIdentity: "git:saved", worktreeID: "target")
        }
        #expect(try arguments() == ["--expected-context-revision", "7", "--expected-task", task])
        context["target"] = target.merging(["worktree_id": "other"]) { _, value in value }
        #expect(throws: FormSyFailure.self) { try arguments() }
    }
}
