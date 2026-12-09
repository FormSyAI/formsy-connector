import Testing
@testable import FormSyConnector

struct SessionVerificationTests {
    private let anchor = FormSyGitReceipt(
        origin: "https://formsy.example", serverID: "server", projectID: "project", connectionID: "connection",
        sessionID: "session", streamID: "stream", oid: String(repeating: "2", count: 40), sequence: 12
    )
    private let code = String(repeating: "3", count: 40)
    private let sha256Code = String(repeating: "4", count: 64)

    private var response: FormSyService.JSON {
        [
            "server_origin": anchor.origin, "server_id": anchor.serverID, "project_id": anchor.projectID,
            "connection_id": anchor.connectionID, "session_id": anchor.sessionID, "stream_id": anchor.streamID,
            "expected_oid": anchor.oid, "expected_sequence": anchor.sequence,
            "status": "server_ingested", "projection_status": "available", "checked_code_oid_count": 3,
            "receipt": ["projection": [
                "indexed_turn_count": 4, "readable_turn_count": 2, "readable_turn_count_exact": false,
                "linked_commit_count": 2, "linked_commit_count_exact": true, "collector_login": "collector", "collector_status": "matched",
                "missing_code_oids": [code], "unrecorded_collector_oids": [sha256Code],
            ]],
        ]
    }

    @Test func continuesBindingAfterAnEarlierFailure() {
        var diagnostics = FormSyDiagnostics()
        diagnostics.projectScope = .init(serverID: "server", projectID: "project")
        diagnostics.captureEnabled = true
        diagnostics.sessionBindingState = "awaiting_binding"
        diagnostics.hasCapturedActivities = true
        diagnostics.sessionBindingProblem = "Temporary state busy"
        #expect(diagnostics.needsSessionBinding(exactWorktree: true))

        diagnostics.sessionBindingState = "bound"
        #expect(!diagnostics.needsSessionBinding(exactWorktree: true))
    }

    @Test func bootstrapsOnlyAnExactUncollectedSourceAndRequiresAProject() {
        var diagnostics = FormSyDiagnostics()
        diagnostics.projectScope = .init(serverID: "server", projectID: "project")
        diagnostics.captureEnabled = true
        diagnostics.sessionBindingState = "not_collected"
        #expect(diagnostics.needsSessionBinding(exactWorktree: true))
        #expect(!diagnostics.needsSessionBinding(exactWorktree: false))

        diagnostics.captureEnabled = false
        #expect(!diagnostics.needsSessionBinding(exactWorktree: true))
        diagnostics.captureEnabled = true
        diagnostics.projectScope = nil
        #expect(!diagnostics.needsSessionBinding(exactWorktree: true))
    }

    @Test func keepsCountsAndActorEvidenceIndependent() throws {
        let report = try #require(FormSySessionVerification(response))
        #expect(report.indexedTurns == 4)
        #expect(report.readableTurns == 2)
        #expect(!report.exactReadableCount)
        #expect(report.linkedCommits == 2)
        #expect(report.exactLinkedCount)
        #expect(report.collectorLogin == "collector")
        #expect(report.collectorStatus == .matched)
        #expect(report.comparedCommits == 3)
        #expect(report.missingLinks == [code])
        #expect(report.missingCommitCollectors == [sha256Code])
        #expect(report.projectCommits == nil)
        #expect(!report.projectCheckUnavailable)
        #expect(report.hasSessionGaps)
        #expect(!report.sessionFullyChecked)
        #expect(FormSySessionVerificationResult(response, expected: anchor) == .report(report))
    }

    @Test func projectChecksCountAffectedCommitsOnceAndKeepPartialScope() throws {
        let report = try #require(FormSySessionVerification(withProjectFields([
            "project_commits": ["checked": 10, "has_more": true, "gaps": [
                ["oid": code, "missing": ["collector", "association"]],
                ["oid": sha256Code, "missing": ["branch", "diff", "association_pending"]],
                ["oid": String(repeating: "5", count: 40), "missing": ["association_pending"]],
            ]],
        ])))
        let project = try #require(report.projectCommits)
        #expect(project.checked == 10)
        #expect(project.hasMore)
        #expect(project.missingCount == 2)
        #expect(project.pendingCount == 2)
        #expect(project.gaps[0].missing == [.collector, .association])
    }

    @Test func failedProjectReadPreservesSessionVerification() throws {
        let report = try #require(FormSySessionVerification(withProjectFields(["project_commit_status": "unavailable"])))
        #expect(report.projectCommits == nil)
        #expect(report.projectCheckUnavailable)
        #expect(report.readableTurns == 2)
    }

    private func withProjectFields(_ fields: FormSyService.JSON) throws -> FormSyService.JSON {
        var envelope = response
        var receipt = try #require(envelope["receipt"] as? FormSyService.JSON)
        var projection = try #require(receipt["projection"] as? FormSyService.JSON)
        projection.merge(fields) { _, new in new }
        receipt["projection"] = projection
        envelope["receipt"] = receipt
        return envelope
    }

    @Test func discardsProjectionForDifferentScopeOrPendingIngest() {
        var altered = response
        altered["connection_id"] = "other"
        #expect(FormSySessionVerificationResult(altered, expected: anchor) == .mismatch)

        altered = response
        altered["status"] = "pending"
        #expect(FormSySessionVerificationResult(altered, expected: anchor) == .unavailable)
        altered["projection_status"] = "pending"
        #expect(FormSySessionVerificationResult(altered, expected: anchor) == .pending)
        altered["reason"] = "authentication_required"
        #expect(FormSySessionVerificationResult(altered, expected: anchor) == .authenticationRequired)
    }

    @Test func flagsUnavailableComparisonWithoutHidingTheCounts() throws {
        var partial = response
        partial["local_code_oid_limit_reached"] = true
        partial["checked_code_oid_count"] = nil
        let report = try #require(FormSySessionVerification(partial))
        #expect(report.comparisonLimited)
        #expect(report.comparedCommits == nil)
        #expect(FormSySessionVerificationResult(partial, expected: anchor) == .report(report))
    }
}
