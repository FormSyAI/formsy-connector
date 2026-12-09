import Foundation
import Testing
@testable import FormSyConnector

struct UploadContextTests {
    @Test func readsExactBindingEvenWhenTheWorkerSnapshotHasNotCaughtUp() {
        let worktree = URL(fileURLWithPath: "/tmp/connector-worktree")
        let history: FormSyService.JSON = ["source_session_id": "source-1", "session_id": "native-1",
                                           "worktree_id": String(repeating: "a", count: 64), "binding_event_id": "binding-1",
                                           "local_only": true, "activities": [["activity_id": "first"]]]
        let stale: FormSyService.JSON = ["source_session_id": "source-1", "session_id": "", "activities": 0]
        let binding = FormSyService.boundHistorySnapshot(history, worker: stale, source: "source-1", worktree: worktree)
        #expect(binding?["binding_status"] as? String == "bound")
        #expect(binding?["session_id"] as? String == "native-1")
        #expect(binding?["has_captured_activities"] as? Bool == true)
        #expect(binding?["collection"] == nil)
        #expect(FormSyService.boundHistorySnapshot(history, worker: stale, source: "other", worktree: worktree) == nil)
    }

    @Test func distinguishesCollectorsByStableProviderIdentity() {
        let actor: FormSyService.JSON = ["provider": "github", "provider_instance": "https://github.com",
                                         "id": "11", "login": "original"]
        let renamed = actor.merging(["login": "renamed"]) { _, current in current }
        let anotherAccount = actor.merging(["id": "22"]) { _, current in current }
        let anotherInstance = actor.merging(["provider_instance": "https://another.example"]) { _, current in current }
        #expect(!FormSyService.collectorsDiffer(actor, renamed))
        #expect(FormSyService.collectorsDiffer(actor, anotherAccount))
        #expect(FormSyService.collectorsDiffer(actor, anotherInstance))
        #expect(!FormSyService.collectorsDiffer(actor, ["login": "incomplete"]))
    }

    private let origin = "https://formsy.example"
    private let server = "server-1"
    private let project = "project-1"
    private let connection = "connection-1"
    private let revision = "revision-1"

    private var scope: [String: Any] {
        ["schema_version": 1, "server_id": server, "project_id": project, "connection_id": connection,
         "context_revision": revision, "transcript_policy": "metadata_and_transcript",
         "git_write_authorized": false, "data_remote": "https://github.com/example/private-trace.git"]
    }

    private func repository(_ scope: [String: Any], authorized: Bool = false) -> String? {
        FormSyService.inspectedUploadRepository(
            ["schema_version": 1, "server_origin": origin, "upload_authorized": authorized, "scope": scope],
            origin: origin, serverID: server, project: project, connection: connection, revision: revision
        )
    }

    @Test func readOnlyContextNamesTheVerifiedRepository() {
        #expect(repository(scope) == "example/private-trace")
    }

    @Test func rejectsChangedScopeOrWriteAuthorization() {
        let changes: [(String, Any)] = [
            ("server_id", "other"), ("project_id", "other"), ("connection_id", "other"),
            ("context_revision", "other"), ("transcript_policy", "metadata_only"),
            ("git_write_authorized", true), ("data_remote", "https://example.org/some/trace"),
        ]
        for (field, value) in changes {
            var other = scope
            other[field] = value
            #expect(repository(other) == nil, "\(field)")
        }
        #expect(repository(scope, authorized: true) == nil)
    }

    @Test func readsNativeAndLegacyGitAcknowledgments() {
        let hash = String(repeating: "a", count: 40)
        #expect(FormSyService.uploadReceipt(["stream_oid": hash]).gitOID == hash)
        #expect(FormSyService.uploadReceipt(["reference": ["oid": hash]]).gitOID == hash)
        #expect(FormSyService.uploadReceipt(["stream_oid": "pending"]).gitOID == nil)
    }

    @Test func allHistoryUsesAStableGrantWithoutAdditionalPermissions() throws {
        let args = try FormSyUploadSelection.all.historyArguments(revision: revision, keyPrefix: "connector")
        let replay = try FormSyUploadSelection.all.historyArguments(revision: revision, keyPrefix: "connector")
        #expect(args == replay)
        #expect(Array(args.suffix(3)) == ["--approve-history", "--allow-upload", "--all"])
        #expect(!args.contains("--activity-ids"))
        #expect(!args.contains("--allow-tool-upload"))
        #expect(!args.contains("--allow-code"))
        #expect(!args.contains("--allow-material-upload"))
    }

    @Test func explicitHistoryKeepsAValidatedSelection() throws {
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let args = try FormSyUploadSelection.selected([b, b, a]).historyArguments(revision: revision, keyPrefix: "connector")
        #expect(Array(args.suffix(2)) == ["--activity-ids", "\(a),\(b)"])
        #expect(!args.contains("--all"))
        #expect(throws: FormSyFailure.self) { try FormSyUploadSelection.selected([]).validatedIDs() }
        #expect(throws: FormSyFailure.self) { try FormSyUploadSelection.selected(["invalid"]).validatedIDs() }
    }

    @Test func futureOnlyApprovalDoesNotProduceHistoryArguments() throws {
        let future = FormSyUploadSelection.futureOnly
        #expect(!future.includesAll)
        #expect(try future.validatedIDs().isEmpty)
        #expect(throws: FormSyFailure.self) { try future.historyArguments(revision: revision, keyPrefix: "connector") }
        #expect(throws: FormSyFailure.self) { try FormSyUploadSelection.approvedOnly.historyArguments(revision: revision, keyPrefix: "connector") }
    }

    @Test func savedConsentEnablesOnlyItsOwnConnectionBeforeAnyGitReceipt() {
        let worktree = String(repeating: "a", count: 64)
        let upload: FormSyService.JSON = [
            "consent": ["revision": UUID().uuidString, "worktree_id": worktree],
            "consent_scope": ["server_id": server, "project_id": project, "connection_id": connection, "worktree_id": worktree],
        ]
        #expect(FormSyService.matchesUploadConsent(upload, serverID: server, projectID: project,
                                                   connectionID: connection, worktreeID: worktree))
        #expect(!FormSyService.matchesUploadConsent(upload, serverID: server, projectID: project,
                                                    connectionID: "other", worktreeID: worktree))
        #expect(!FormSyService.matchesUploadConsent(upload, serverID: server, projectID: project,
                                                    connectionID: connection, worktreeID: "other"))
    }

    @Test func pendingHistoryIsBoundedByTheFirstReadingSnapshot() {
        let partial: [String: Any] = ["approved_selection_complete": false, "reading_records_unscanned": 475,
                                     "reading_sealed_through": 900, "stream_oid": String(repeating: "a", count: 40)]
        #expect(FormSyService.pendingReadingCursor(partial, through: 1200) == 900)
        #expect(FormSyService.pendingReadingCursor(partial, through: 900) == nil)
        #expect(FormSyService.uploadReceipt(partial).status == "history_pending")
        #expect(FormSyService.uploadReceipt(partial).gitOID != nil)
        let stopped: [String: Any] = ["approved_selection_complete": false, "reading_records_unscanned": 0,
                                     "reading_sealed_through": 900]
        #expect(FormSyService.pendingReadingCursor(stopped, through: 1200) == nil)
    }

    @Test func fullHistoryContinuesWhileTheOriginalSnapshotAdvances() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        func batch(_ cursor: Int) -> FormSyService.JSON {
            ["reading_records_snapshot": 500, "reading_records_unscanned": 500 - cursor,
             "reading_sealed_through": cursor, "approved_selection_complete": cursor == 500,
             "scope_revision": "same-scope", "consent_revision": "same-consent"]
        }
        var cursor = 100
        let complete = try await FormSyService.finishReading(from: batch(cursor), until: deadline) { _ in
            cursor += 100
            return batch(cursor)
        }
        #expect(complete["approved_selection_complete"] as? Bool == true)
        #expect(cursor == 500)

        var calls = 0
        let stalled = try await FormSyService.finishReading(from: batch(100), until: deadline) { _ in
            calls += 1
            return batch(calls == 1 ? 100 : 500)
        }
        #expect(stalled["reading_sealed_through"] as? Int == 100)
        #expect(calls == 1)
    }

    @Test func uploadUsesTheVerifiedSessionsTaskContext() throws {
        let worktree = URL(fileURLWithPath: "/tmp/formsy-test-worktree").resolvingSymlinksInPath()
        let activeTask = "d88e1ae9-c355-4570-a442-cc6c4abe5c7b"
        var context: [String: Any] = ["repository": worktree.path, "source_session_id": "source-1",
                                      "repository_identity": "git:repo-1", "worktree_id": "tree-1",
                                      "active_task_id": activeTask, "context_revision": 4, "scope_context_revision": 2]
        func arguments(_ context: [String: Any]) throws -> [String] {
            try FormSyService.uploadTaskArguments(context, source: "source-1", worktree: worktree,
                                                    repositoryIdentity: "git:repo-1", worktreeID: "tree-1")
        }
        #expect(try arguments(context) == ["--expected-context-revision", "4", "--expected-task", activeTask])

        for key in ["source_session_id", "repository_identity", "worktree_id", "repository", "active_task_id"] {
            var invalid = context
            invalid[key] = "different"
            #expect(throws: FormSyFailure.self) { try arguments(invalid) }
        }

        context["active_task_id"] = NSNull()
        #expect(try arguments(context) == ["--expected-context-revision", "4", "--expected-task", "none"])
        context["scope_context_revision"] = 0
        #expect(try arguments(context).isEmpty)
    }
}
