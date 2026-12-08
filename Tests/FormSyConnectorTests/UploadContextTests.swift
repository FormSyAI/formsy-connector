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
}
