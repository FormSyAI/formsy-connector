import Testing
@testable import FormSyConnector

struct UploadContextTests {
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
}
