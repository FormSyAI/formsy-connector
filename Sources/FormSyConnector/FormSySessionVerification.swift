import Foundation

struct FormSySessionVerification: Equatable {
    enum CollectorStatus: String, Decodable {
        case matched, missing, mismatch, unavailable
    }

    let indexedTurns: Int
    let readableTurns: Int
    let exactReadableCount: Bool
    let linkedCommits: Int
    let exactLinkedCount: Bool
    let collectorLogin: String?
    let collectorStatus: CollectorStatus
    let comparedCommits: Int?
    let comparisonLimited: Bool
    let missingLinks: [String]
    let missingCommitCollectors: [String]

    private struct Projection: Decodable {
        let indexedTurnCount: Int
        let readableTurnCount: Int
        let readableTurnCountExact: Bool
        let linkedCommitCount: Int
        let linkedCommitCountExact: Bool
        let collectorLogin: String?
        let collectorStatus: CollectorStatus
        let missingCodeOids: [String]
        let unrecordedCollectorOids: [String]
    }

    init?(_ envelope: FormSyService.JSON) {
        guard let receipt = envelope["receipt"] as? FormSyService.JSON,
              let projection = receipt["projection"] as? FormSyService.JSON,
              let bytes = try? JSONSerialization.data(withJSONObject: projection) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let value = try? decoder.decode(Projection.self, from: bytes),
              value.readableTurnCount >= 0, value.indexedTurnCount >= value.readableTurnCount, value.linkedCommitCount >= 0,
              (value.missingCodeOids + value.unrecordedCollectorOids).allSatisfy({
                  FormSyService.gitObjectID($0) || FormSyService.worktreeIdentity($0)
              }) else { return nil }
        indexedTurns = value.indexedTurnCount
        readableTurns = value.readableTurnCount
        exactReadableCount = value.readableTurnCountExact
        linkedCommits = value.linkedCommitCount
        exactLinkedCount = value.linkedCommitCountExact
        collectorLogin = value.collectorLogin
        collectorStatus = value.collectorStatus
        comparedCommits = envelope["checked_code_oid_count"] as? Int
        comparisonLimited = envelope["local_code_oid_limit_reached"] as? Bool ?? false
        missingLinks = value.missingCodeOids
        missingCommitCollectors = value.unrecordedCollectorOids
    }
}

enum FormSySessionVerificationResult: Equatable {
    case report(FormSySessionVerification)
    case pending
    case unsupported
    case comparisonLimit
    case authenticationRequired
    case unavailable
    case mismatch

    init(_ envelope: FormSyService.JSON, expected: FormSyGitReceipt) {
        guard !envelope.isEmpty else { self = .unavailable; return }
        guard FormSyService.matchesStreamReceipt(envelope, expected) else { self = .mismatch; return }
        if envelope["reason"] as? String == "authentication_required" {
            self = .authenticationRequired
            return
        }
        switch envelope["projection_status"] as? String {
        case "unsupported": self = .unsupported
        case "pending": self = .pending
        case "available":
            guard envelope["status"] as? String == "server_ingested", let value = FormSySessionVerification(envelope) else {
                self = .unavailable
                return
            }
            self = .report(value)
        default: self = envelope["local_code_oid_limit_reached"] as? Bool == true ? .comparisonLimit : .unavailable
        }
    }
}

extension FormSyService {
    func verifySession(_ receipt: FormSyGitReceipt, source: String, worktree: URL) async -> FormSySessionVerificationResult {
        guard let state = try? Self.statePath(source) else { return .unavailable }
        let envelope = await streamReceipt(receipt, options: ["--include-projection", "--local-state", state,
            "--source-session", source, "--capture-repo", worktree.path])
        return FormSySessionVerificationResult(envelope, expected: receipt)
    }
}
