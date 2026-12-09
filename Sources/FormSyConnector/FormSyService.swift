import CryptoKit
import Darwin
import Foundation

struct FormSyDiagnostics {
    var cliVersion: String?
    var sopVersion: String?
    var sopReady = false
    var authState = "not_checked"
    var account: String?
    var captureEnabled: Bool?
    var workerState = "not_checked"
    var captureHeartbeatAt: Date?
    var sessionBound = false
    var sessionBindingState = "not_checked"
    var sessionBindingProblem: String?
    var activities: Int?
    var hasCapturedActivities = false
    var projectID: String?
    var projectName: String?
    var matchingProjects: [FormSyProject]?
    var projectScope: FormSyProjectScope?
    var projectVerified: Bool { projectScope != nil }
    var connectionID: String?
    var uploadState = "not_checked"
    var uploadEvidenceUnavailable = false
    var gitConfirmed = false
    var gitReceipt: FormSyGitReceipt?
    var serverIngested = "not_checked"
    var webState: FormSyWebState = .notChecked
    var remote: String?
    var gitOID: String?
    var formsySessionID: String?
    var repository: String?
    var serverOrigin: String?
    var serverInstanceID: String?
    var notes = [String]()

    func needsSessionBinding(exactWorktree: Bool) -> Bool {
        projectVerified && captureEnabled == true &&
            (sessionBindingState == "awaiting_binding" ||
                (sessionBindingState == "not_collected" && exactWorktree))
    }
}

struct FormSyGitReceipt: Codable, Equatable {
    let origin: String
    let serverID: String
    let projectID: String
    let connectionID: String
    let sessionID: String
    let streamID: String
    let oid: String
    let sequence: Int
}

struct FormSyProject: Identifiable, Decodable, Hashable {
    let id: String
    let name: String
    let repository: String?

    enum CodingKeys: String, CodingKey {
        case id = "project_id"
        case name
        case repository = "repository_full_name"
    }
}

struct FormSyActivity: Identifiable, Hashable, Decodable {
    let id: String
    let sequence: Int
    let kind: String
    let occurredAt: String?

    enum CodingKeys: String, CodingKey {
        case id = "activity_id"
        case sequence, kind
        case occurredAt = "occurred_at"
    }
}

struct FormSyHistoryPage: Decodable {
    let activities: [FormSyActivity]
    let nextAfter: Int?

    enum CodingKeys: String, CodingKey {
        case activities
        case nextAfter = "next_after"
    }
}

struct FormSyUploadReceipt {
    let status: String
    let gitOID: String?
}

struct FormSyUploadTarget: Equatable {
    let repositoryURL: String
    let visibility: String
    let connectionID: String
}

enum FormSyUploadSelection: Sendable {
    case all
    case selected([String])
    case futureOnly
    case approvedOnly

    var includesAll: Bool {
        if case .all = self { return true }
        return false
    }

    var isFutureOnly: Bool {
        if case .futureOnly = self { return true }
        return false
    }

    var isApprovedOnly: Bool {
        if case .approvedOnly = self { return true }
        return false
    }

    func validatedIDs() throws -> [String] {
        guard case .selected(let selection) = self else { return [] }
        let ids = Array(Set(selection)).sorted()
        guard !ids.isEmpty, ids.count <= 100,
              ids.allSatisfy({ $0.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }) else {
            throw FormSyFailure.message("请选择 1 到 100 条有效活动。")
        }
        return ids
    }

    func historyArguments(revision: String, keyPrefix: String) throws -> [String] {
        guard !isFutureOnly, !isApprovedOnly else { throw FormSyFailure.message("当前操作无需批准历史活动。") }
        let ids = try validatedIDs()
        let choice = includesAll ? ["--all"] : ["--activity-ids", ids.joined(separator: ",")]
        let key = includesAll ? "\(revision):all" : revision + ids.joined()
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["--consent-revision", revision, "--id", "\(keyPrefix)-\(hash)", "--approve-history", "--allow-upload"] + choice
    }
}

enum FormSyFailure: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

struct FormSyService {
    var server = ""
    var allowLoopbackHTTP = false

    static var isolatedHome: URL? {
        guard let value = ProcessInfo.processInfo.environment["FORMSY_CONNECTOR_HOME"], value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true).resolvingSymlinksInPath()
    }

    static var home: URL { isolatedHome ?? FileManager.default.homeDirectoryForCurrentUser }

    static var cli: URL? {
        let managed = [home.appendingPathComponent(".local/bin/formsy"), home.appendingPathComponent(".local/share/formsy/bin/formsy")]
        if isolatedHome != nil { return managed.first { FileManager.default.isExecutableFile(atPath: $0.path) } }
        return CommandRunner.locate("formsy", extra: managed)
    }

    static var codexHome: URL {
        if let isolatedHome { return isolatedHome.appendingPathComponent(".codex", isDirectory: true) }
        if let value = ProcessInfo.processInfo.environment["CODEX_HOME"], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return home.appendingPathComponent(".codex", isDirectory: true)
    }

    static var environment: [String: String] {
        let current = ProcessInfo.processInfo.environment
        if let isolatedHome {
            let config = isolatedHome.appendingPathComponent(".config/formsy", isDirectory: true)
            return ["FORMSY_CONFIG_DIR": config.path, "FORMSY_CAPTURE_CONFIG": config.appendingPathComponent("capture.json").path,
                    "CODEX_HOME": codexHome.path, "XDG_DATA_HOME": isolatedHome.appendingPathComponent("data").path,
                    "XDG_CACHE_HOME": isolatedHome.appendingPathComponent("cache").path,
                    "XDG_STATE_HOME": isolatedHome.appendingPathComponent("state").path]
        }
        if current["FORMSY_CONFIG_DIR"] != nil { return [:] }
        if let directory = current["ENTIRE_CONFIG_DIR"], directory.hasPrefix("/") {
            return ["FORMSY_CONFIG_DIR": directory]
        }
        let preferred = home.appendingPathComponent(".config/formsy")
        let legacy = home.appendingPathComponent(".config/entire")
        let hasFile: (URL, String) -> Bool = { FileManager.default.fileExists(atPath: $0.appendingPathComponent($1).path) }
        if !hasFile(preferred, "capture.json"),
           hasFile(legacy, "capture.json") || (!hasFile(preferred, "formsy-server.json") && hasFile(legacy, "formsy-server.json")) {
            return ["FORMSY_CONFIG_DIR": legacy.path]
        }
        return [:]
    }

    static var captureConfig: URL {
        let current = ProcessInfo.processInfo.environment
        if let path = environment["FORMSY_CAPTURE_CONFIG"] ?? current["FORMSY_CAPTURE_CONFIG"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        let directory = current["FORMSY_CONFIG_DIR"] ?? environment["FORMSY_CONFIG_DIR"]
        return (directory.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".config/formsy"))
            .appendingPathComponent("capture.json")
    }

    private var targetFlags: [String] {
        let origin = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return (origin.isEmpty ? [] : ["--server", origin]) + (allowLoopbackHTTP ? ["--allow-loopback-http"] : [])
    }

    func diagnose(worktree: URL, sessionID: String? = nil, traceConnections: [String: String] = [:],
                  exactSessionWorktree: Bool = false) async -> FormSyDiagnostics {
        var result = FormSyDiagnostics()
        guard let cli = Self.cli else {
            result.notes.append("未找到 FormSy CLI，可安装 CLI 和 SOP。")
            return result
        }

        async let version = observation(cli, ["version", "--json"])
        async let runtime = observation(cli, ["sop", "runtime", "status"])
        async let doctor = observation(cli, ["doctor", "codex", "--codex-home", Self.codexHome.path, "--json"])
        async let identity = observation(cli, ["project", "local-identity", "--worktree", worktree.path])
        async let project = observation(cli, ["doctor", "project", "--worktree", worktree.path, "--json"])
        async let config = observation(cli, ["config", "show"])
        async let auth = probeAuth(cli)
        async let capture = captureObservations(cli, worktree: worktree, sessionID: sessionID)

        let versionInfo = await version
        let runtimeInfo = await runtime
        let kit = await doctor
        let workspaceIdentity = await identity
        let projectInfo = await project
        let authInfo = await auth
        let cliConfig = await config

        result.cliVersion = versionInfo["version"] as? String
        result.sopVersion = (runtimeInfo["release"] as? JSON)?["version"] as? String
        result.sopReady = runtimeInfo["installed"] as? Bool == true && kit["installed"] as? Bool == true
        result.remote = Self.safeRemote(workspaceIdentity["remote_url"] as? String)
        result.repository = Self.repositoryName(result.remote)
        result.projectID = projectInfo["project_id"] as? String
        result.authState = authInfo.status
        result.account = authInfo.document["login"] as? String
        result.serverOrigin = authInfo.document["origin"] as? String
            ?? (server.isEmpty ? (cliConfig["config"] as? JSON)?["server"] as? String : server)
        if authInfo.status == "verified", let instance = authInfo.document["server_id"] as? String,
           UUID(uuidString: instance) != nil {
            result.serverInstanceID = instance
        }
        async let discovery = authInfo.status == "verified" ? try? await projects(worktree: worktree) : nil
        if let projectID = result.projectID {
            let bound = await observation(cli, ["project", "show", "--json"], cwd: worktree)
            let receipt = bound["binding"] as? JSON ?? bound
            if receipt["project_id"] as? String == projectID {
                let actualOrigin = receipt["origin"] as? String
                let expectedOrigin = result.serverOrigin?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let actualOrigin, let expectedOrigin, actualOrigin != expectedOrigin {
                    result.projectID = nil
                    result.notes.append("现有 Git 绑定属于另一台 FormSy Server。")
                } else if let instance = result.serverInstanceID, let actualOrigin, actualOrigin == expectedOrigin,
                          receipt["server_id"] as? String == instance {
                    result.projectScope = FormSyProjectScope(serverID: instance, projectID: projectID)
                }
            }
        }
        result.matchingProjects = await discovery
        result.projectName = result.matchingProjects?.first { $0.id == result.projectID }?.name
        if let binding = projectInfo["binding"] as? JSON, let reason = binding["reason"] as? String,
           binding["status"] as? String != "ready" {
            result.notes.append(reason)
        }
        if kit["installed"] as? Bool != true {
            result.notes.append("Codex FormSy Development Kit 未就绪。")
        }
        _ = await readLocalDiagnostics(cli, capture: await capture, worktree: worktree, sessionID: sessionID,
                                       traceConnections: traceConnections, exactSessionWorktree: exactSessionWorktree, result: &result)
        return result
    }

    func refreshLocalDiagnostics(worktree: URL, sessionID: String?, traceConnections: [String: String],
                                 using verified: FormSyDiagnostics, exactSessionWorktree: Bool = false) async -> FormSyDiagnostics? {
        guard let cli = Self.cli else { return nil }
        var result = verified
        result.captureEnabled = nil
        result.workerState = "not_checked"
        result.captureHeartbeatAt = nil
        result.sessionBound = false
        result.sessionBindingState = "not_checked"
        result.sessionBindingProblem = nil
        result.activities = nil
        result.hasCapturedActivities = false
        result.formsySessionID = nil
        result.connectionID = nil
        result.uploadState = "not_checked"
        result.uploadEvidenceUnavailable = false
        result.gitConfirmed = false
        result.gitReceipt = nil
        result.gitOID = nil
        result.serverIngested = "not_checked"
        result.webState = .notChecked
        let capture = await captureObservations(cli, worktree: worktree, sessionID: sessionID)
        guard await readLocalDiagnostics(cli, capture: capture, worktree: worktree, sessionID: sessionID,
                                         traceConnections: traceConnections, exactSessionWorktree: exactSessionWorktree,
                                         result: &result) else { return nil }
        return result
    }

    private func captureObservations(_ cli: URL, worktree: URL, sessionID: String?) async -> (scoped: JSON, fallback: JSON) {
        let fallback = await captureFallback(cli, worktree: worktree, sessionID: sessionID)
        if let sessionID, fallback["worker"] as? String == "running",
           Self.scopedSession(in: fallback, source: sessionID, worktree: worktree) != nil {
            return (fallback, fallback)
        }
        return (await observation(cli, ["capture", "status", "--repo", worktree.path]), fallback)
    }

    private func readLocalDiagnostics(_ cli: URL, capture: (scoped: JSON, fallback: JSON), worktree: URL, sessionID: String?,
                                      traceConnections: [String: String], exactSessionWorktree: Bool,
                                      result: inout FormSyDiagnostics) async -> Bool {
        let captureInfo = capture.scoped.isEmpty ? capture.fallback : capture.scoped
        let captureFileExists = FileManager.default.fileExists(atPath: Self.captureConfig.path)
        var captureAvailable = !capture.scoped.isEmpty || !captureFileExists
        if capture.scoped.isEmpty, captureInfo["worker"] as? String != "unconfirmed", !captureInfo.isEmpty {
            captureAvailable = true
        }
        result.captureEnabled = captureInfo["enabled"] as? Bool
        if result.captureEnabled == nil, !captureFileExists { result.captureEnabled = false }
        result.workerState = captureInfo["worker"] as? String ?? (captureFileExists ? "unavailable" : "not_configured")
        if captureInfo["config_pending"] as? Bool == true { result.workerState = "config_pending" }
        let connectionID = result.projectScope.flatMap { traceConnections[$0.tracePreferenceKey] }
        var sessionRow = sessionID.flatMap { Self.scopedSession(in: captureInfo, source: $0, worktree: worktree) }
        if let sessionID, !capture.scoped.isEmpty {
            if let row = sessionRow, row["upload_state"] as? String == "state_unavailable" {
                if Self.transientLocalState(row["state_error"] as? String) {
                    sessionRow = Self.scopedSession(in: capture.fallback, source: sessionID, worktree: worktree)
                        ?? Self.boundScopedSnapshot(in: capture.scoped, source: sessionID, row: row)
                } else {
                    sessionRow = nil
                }
                if sessionRow == nil { captureAvailable = false }
            } else if sessionRow == nil {
                let rejectedRow = (capture.scoped["session_diagnostics"] as? [String: JSON])?[sessionID] != nil
                let gap = (capture.scoped["session_scope_errors"] as? [String: String])?[sessionID]
                if !rejectedRow, gap == nil || Self.transientLocalState(gap) {
                    sessionRow = Self.scopedSession(in: capture.fallback, source: sessionID, worktree: worktree)
                    if gap != nil, sessionRow == nil { captureAvailable = false }
                } else {
                    captureAvailable = false
                }
            }
        }
        if !exactSessionWorktree, let sessionID, captureAvailable, sessionRow == nil,
           result.captureEnabled == true, !capture.scoped.isEmpty {
            let localStatus = await observation(cli, ["capture", "status"])
            if localStatus.isEmpty { captureAvailable = false }
            sessionRow = Self.pendingRegistration(in: localStatus, source: sessionID, worktree: worktree)
        }
        if let sessionID, let row = sessionRow {
            result.sessionBindingState = row["binding_status"] as? String ?? "not_checked"
            result.sessionBound = result.sessionBindingState == "bound"
            if result.sessionBound, result.captureEnabled == true, result.workerState == "running" {
                result.captureHeartbeatAt = capture.fallback["heartbeat_at"] as? Date
            }
            result.activities = (row["collection"] as? JSON)?["activities"] as? Int
                ?? ((captureInfo["sessions"] as? [String: JSON])?[sessionID])?["activities"] as? Int
            result.hasCapturedActivities = (result.activities ?? 0) > 0 || row["has_captured_activities"] as? Bool == true
            result.formsySessionID = row["session_id"] as? String
            result.uploadState = row["upload_state"] as? String ?? "not_checked"
            result.gitConfirmed = row["git_confirmed"] as? Bool ?? false
            if connectionID != nil { result.gitConfirmed = false }
        } else if sessionID != nil, !captureInfo.isEmpty {
            result.sessionBindingState = "not_collected"
        }
        if let sessionID, result.sessionBound {
            let uploadAvailable = await readStandaloneReceipt(cli, sessionID: sessionID, worktree: worktree,
                                                               worktreeID: sessionRow?["worktree_id"] as? String,
                                                               connectionID: connectionID, result: &result)
            return captureAvailable && (uploadAvailable || result.uploadEvidenceUnavailable)
        }
        return captureAvailable
    }

    private func readStandaloneReceipt(_ cli: URL, sessionID: String, worktree: URL,
                                       worktreeID: String?, connectionID: String?, result: inout FormSyDiagnostics) async -> Bool {
        guard let project = result.projectID else { return true }
        guard Self.identifier(sessionID) else { return false }
        guard let state = try? Self.statePath(sessionID) else {
            result.uploadEvidenceUnavailable = true
            return false
        }
        let serverID = result.serverInstanceID ?? result.projectScope?.serverID
        let args = ["upload-status", "--state", state, "--source-session", sessionID, "--capture-repo", worktree.path]
        let timeout: TimeInterval = result.projectVerified ? 3 : 19
        guard let output = try? await CommandRunner.run(cli, args, cwd: worktree, environment: Self.environment, timeout: timeout) else {
            result.uploadEvidenceUnavailable = !Task.isCancelled
            return false
        }
        guard output.status == 0 else {
            let reason = String(decoding: output.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            result.uploadEvidenceUnavailable = Self.transientLocalState(reason)
            return false
        }
        let upload = try? Self.document(output.stdout)
        guard let upload, !upload.isEmpty else {
            result.uploadEvidenceUnavailable = output.stdout.isEmpty || upload?.isEmpty == true
            return false
        }
        guard let consent = upload["consent"] as? JSON else { return true }
        guard consent["source_session_id"] as? String == sessionID else { return false }
        if (upload["consent_activities_exported"] as? Int ?? 0) > 0 {
            result.hasCapturedActivities = true
            if result.activities == 0 { result.activities = nil }
        }
        if !result.gitConfirmed {
            if let connectionID, let serverID, let worktreeID,
               Self.matchesUploadConsent(upload, serverID: serverID, projectID: project,
                                         connectionID: connectionID, worktreeID: worktreeID) {
                result.connectionID = connectionID
                result.uploadState = upload["upload_revoked"] as? Bool == true ? "revoked" : "authorized_waiting_publication"
            } else if connectionID == nil, upload["upload_revoked"] as? Bool != true {
                result.uploadState = "authorized_waiting_publication"
            }
        }
        let all = upload["confirmed_receipts"] as? [JSON] ?? []
        let confirmed = all.filter { item in
            guard item["status"] as? String == "git_confirmed", let scope = item["scope"] as? JSON,
                  scope["project_id"] as? String == project, let instance = serverID else { return false }
            return scope["server_id"] as? String == instance
                && (worktreeID == nil || scope["worktree_id"] as? String == worktreeID)
                && (connectionID == nil || scope["connection_id"] as? String == connectionID)
        }.max { ($0["confirmed_at"] as? String ?? "") < ($1["confirmed_at"] as? String ?? "") }
        guard let confirmed, let scope = confirmed["scope"] as? JSON,
              let connection = scope["connection_id"] as? String, Self.identifier(connection),
              let reference = confirmed["reference"] as? JSON, let oid = reference["oid"] as? String, Self.gitObjectID(oid),
              let ref = reference["ref"] as? String, ref.hasPrefix("refs/formsy/streams/"),
              let sequence = confirmed["stream_sequence"] as? Int, sequence > 0 else { return true }
        result.gitConfirmed = true
        result.gitOID = oid
        result.connectionID = connection
        result.uploadState = upload["upload_revoked"] as? Bool == true ? "revoked" : "git_confirmed"
        let stream = String(ref.dropFirst("refs/formsy/streams/".count))
        guard let instance = serverID, let origin = result.serverOrigin, ConnectorSettings.origin(origin) != nil,
              Self.identifier(project), let nativeSession = result.formsySessionID,
              Self.identifier(nativeSession), Self.identifier(stream) else { return true }
        let proof = FormSyGitReceipt(origin: origin, serverID: instance, projectID: project, connectionID: connection,
                                    sessionID: nativeSession, streamID: stream, oid: oid, sequence: sequence)
        result.gitReceipt = proof
        if let worktreeID, Self.worktreeIdentity(worktreeID),
           result.authState == "verified", result.projectScope == .init(serverID: instance, projectID: project) {
            FormSyReceiptStore.write(proof, worktree: worktree, source: sessionID)
        }
        return true
    }

    static func matchesUploadConsent(_ upload: JSON, serverID: String, projectID: String,
                                     connectionID: String, worktreeID: String) -> Bool {
        guard let scope = upload["consent_scope"] as? JSON, let consent = upload["consent"] as? JSON,
              let revision = consent["revision"] as? String, UUID(uuidString: revision) != nil,
              consent["worktree_id"] as? String == worktreeID else { return false }
        return scope["server_id"] as? String == serverID && scope["project_id"] as? String == projectID
            && scope["connection_id"] as? String == connectionID && scope["worktree_id"] as? String == worktreeID
    }

    func checkServer(_ expected: FormSyGitReceipt) async -> String {
        let receipt = await streamReceipt(expected)
        guard Self.matchesStreamReceipt(receipt, expected) else { return receipt.isEmpty ? "unavailable" : "mismatch" }
        switch receipt["status"] as? String {
        case "server_ingested": return "ingested"
        case "pending", "not_found": return "pending"
        default: return "unavailable"
        }
    }

    func streamReceipt(_ expected: FormSyGitReceipt, options: [String] = [], timeout: TimeInterval = 19) async -> JSON {
        guard let cli = Self.cli else { return [:] }
        return await observation(cli, ["native", "stream-receipt", "--server", expected.origin,
            "--expected-server-id", expected.serverID, "--project", expected.projectID, "--connection", expected.connectionID,
            "--session", expected.sessionID, "--stream", expected.streamID, "--expected-oid", expected.oid,
            "--expected-sequence", String(expected.sequence)] + (allowLoopbackHTTP ? ["--allow-loopback-http"] : [])
            + options, timeout: timeout)
    }

    static func matchesStreamReceipt(_ receipt: JSON, _ expected: FormSyGitReceipt) -> Bool {
        receipt["server_origin"] as? String == expected.origin && receipt["server_id"] as? String == expected.serverID
            && receipt["project_id"] as? String == expected.projectID && receipt["connection_id"] as? String == expected.connectionID
            && receipt["session_id"] as? String == expected.sessionID && receipt["stream_id"] as? String == expected.streamID
            && receipt["expected_oid"] as? String == expected.oid && receipt["expected_sequence"] as? Int == expected.sequence
    }

    func login() async throws {
        _ = try await call(["login", "--json"] + targetFlags, timeout: 650)
    }

    func defaultCaptureServer() async -> String? {
        guard let cli = Self.cli else { return nil }
        let result = await observation(cli, ["config", "show"])
        return (result["config"] as? JSON)?["server"] as? String
    }

    func setDefaultCaptureServer(to account: FormSyAccount) async throws {
        guard let cli = Self.cli else { throw FormSyFailure.message("请先安装 FormSy CLI。") }
        let auth = await probeAuth(cli)
        guard auth.status == "verified", auth.document["origin"] as? String == account.serverOrigin,
              auth.document["login"] as? String == account.login,
              let instance = auth.document["server_id"] as? String, UUID(uuidString: instance) != nil else {
            throw FormSyFailure.message("无法核验本次 FormSy 登录，请重新登录后再试。")
        }
        _ = try await call(["config", "set-server", account.serverOrigin, "--expected-server-id", instance]
                           + (account.isLoopback ? ["--allow-loopback-http"] : []))
    }

    func setup(worktree: URL? = nil, upgrade: Bool = false) async throws {
        let status = try await Self.python()
        try FileManager.default.createDirectory(at: Self.codexHome, withIntermediateDirectories: true)
        var args = ["setup", "codex", "--codex-home", Self.codexHome.path, "--python", status.path, "--json"]
        if let worktree { args += ["--worktree", worktree.path] }
        if upgrade { args.append("--upgrade") }
        _ = try await call(args, cwd: worktree ?? Self.home, timeout: 800)
    }

    func projects(worktree: URL) async throws -> [FormSyProject] {
        struct Discovery: Decodable {
            let complete: Bool
            let matches: [FormSyProject]
            let status: String
            let error_code: String?
            let lookup_reason: String?
        }
        let output = try await call(["project", "discover", "--worktree", worktree.path, "--json"] + targetFlags)
        let discovery = try JSONDecoder().decode(Discovery.self, from: output.stdout)
        guard discovery.complete else {
            throw FormSyFailure.message("项目检索未完成：\(discovery.error_code ?? discovery.lookup_reason ?? discovery.status)")
        }
        return discovery.matches
    }

    func bind(worktree: URL, projectID: String) async throws {
        guard Self.identifier(projectID) else { throw FormSyFailure.message("FormSy 项目 ID 无效。") }
        guard try await projects(worktree: worktree).contains(where: { $0.id == projectID }) else {
            throw FormSyFailure.message("已选项目与当前工作树的 Git 仓库不再匹配。")
        }
        _ = try await call(["project", "bind", "--project", projectID, "--json"] + targetFlags, cwd: worktree)
    }

    func setCapture(_ enabled: Bool, worktree: URL) async throws {
        if !enabled {
            _ = try await call(["capture", "disable"], cwd: worktree)
            return
        }
        let current = try? Self.document((try await call(["capture", "status", "--repo", worktree.path])).stdout)
        if current?["enabled"] as? Bool == true {
            if current?["worker"] as? String != "running" { _ = try await call(["capture", "start"], cwd: worktree) }
            return
        }
        _ = try await call(["capture", "install", "--codex-home", Self.codexHome.path], cwd: worktree, timeout: 90)
    }

    func bindSession(worktree: URL, sessionID: String, observedCWD: URL? = nil) async throws {
        guard Self.identifier(sessionID) else { throw FormSyFailure.message("Codex 会话 ID 无效。") }
        let canonical = worktree.resolvingSymlinksInPath().standardizedFileURL.path
        if observedCWD?.resolvingSymlinksInPath().standardizedFileURL.path == canonical {
            guard let cli = Self.cli else { throw FormSyFailure.message("请先安装 FormSy CLI。") }
            // The unscoped status scans other worktrees. An observed cwd lets us resolve this exact source directly.
            var environment = Self.environment
            environment["CODEX_THREAD_ID"] = sessionID
            let output = try await Self.runChecked(cli, ["capture", "context", "--repo", canonical],
                                                   cwd: worktree, environment: environment, timeout: 15)
            let context = try Self.document(output.stdout)
            guard context["source_session_id"] as? String == sessionID, context["repository"] as? String == canonical,
                  let worktreeID = context["worktree_id"] as? String, Self.worktreeIdentity(worktreeID) else {
                throw FormSyFailure.message("会话登记与选定的工作树不匹配。")
            }
            if context["status"] as? String == "bound" { return }
            guard context["status"] as? String == "awaiting_binding",
                  (context["registration"] as? JSON)?["revision"] as? Int == 0,
                  let count = context["pending_activities"] as? Int, count > 0 else {
                throw FormSyFailure.message("这条会话还没有可绑定的本地活动。")
            }
        } else {
            let status = try Self.document((try await call(["capture", "status"], cwd: worktree)).stdout)
            if let row = Self.scopedSession(in: status, source: sessionID, worktree: worktree),
               row["binding_status"] as? String == "bound", row["repository"] as? String == canonical { return }
            guard status["enabled"] as? Bool == true else { throw FormSyFailure.message("请先开启全局采集。") }
            guard Self.pendingRegistration(in: status, source: sessionID, worktree: worktree) != nil else {
                throw FormSyFailure.message("这条会话尚无可绑定的本地采集登记。请先从选定工作树启动或继续对话并刷新。")
            }
        }
        guard !Task.isCancelled else { throw CancellationError() }
        // The documented revision for an observed unbound registration is zero.
        _ = try await call(["capture", "bind", "--repo", canonical, "--source-session", sessionID,
                            "--expected-registration-revision", "0", "--event-id", "connector-bind-\(UUID().uuidString)"], cwd: worktree)
    }

    func historyCandidates(worktree: URL, sessionID: String, after: Int = 0) async throws -> FormSyHistoryPage {
        let state = try Self.statePath(sessionID)
        let output = try await call(["history-candidates", "--state", state, "--source-session", sessionID,
                                     "--repo", worktree.path, "--after", String(after), "--limit", "100"], cwd: worktree)
        return try JSONDecoder().decode(FormSyHistoryPage.self, from: output.stdout)
    }

    func uploadTarget(worktree: URL, sessionID: String) async throws -> FormSyUploadTarget {
        guard Self.identifier(sessionID) else { throw FormSyFailure.message("Codex 会话 ID 无效。") }
        let capture = try Self.document((try await call(["capture", "status", "--repo", worktree.path])).stdout)
        guard let row = (capture["session_diagnostics"] as? [String: JSON])?[sessionID],
              row["binding_status"] as? String == "bound", row["upload_policy_enabled"] as? Bool == true else {
            throw FormSyFailure.message("会话没有已配置的上传连接。请从 FormSy 项目的连接页面配置目标。")
        }
        let bound = try Self.document((try await call(["project", "show", "--json"], cwd: worktree)).stdout)
        let binding = bound["binding"] as? JSON ?? bound
        guard let boundOrigin = binding["origin"] as? String,
              let expectedServerID = binding["server_id"] as? String, UUID(uuidString: expectedServerID) != nil,
              let project = binding["project_id"] as? String, Self.identifier(project),
              server.isEmpty || server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == boundOrigin else {
            throw FormSyFailure.message("已绑定项目的 Server 与当前所选目标不匹配。")
        }
        let targetArgs = ["--server", boundOrigin, "--expected-server-id", expectedServerID, "--project", project]
            + (binding["development_loopback_http"] as? Bool == true ? ["--allow-loopback-http"] : [])
        var inspect = ["capture", "configure-upload", "--inspect", "--repo", worktree.path] + targetArgs
        switch row["upload_policy_scope"] as? String {
        case "worktree": inspect.append("--local-worktree")
        case "repository_default": inspect.append("--repository-default")
        case "shared_legacy": break
        default: throw FormSyFailure.message("无法确认这个会话的上传策略范围。")
        }
        let configured = try Self.document((try await call(inspect, cwd: worktree)).stdout)
        guard configured["status"] as? String == "configured", let revision = configured["context_revision"] as? String,
              !revision.isEmpty, let connection = configured["connection_id"] as? String,
              Self.identifier(connection) else { throw FormSyFailure.message("上传连接已改变，请重新检查项目连接。") }
        let verified = try Self.document((try await call(["native", "upload-context"] + targetArgs + ["--connection", connection])).stdout)
        guard let repository = Self.inspectedUploadRepository(verified, origin: boundOrigin, serverID: expectedServerID,
                                                              project: project, connection: connection, revision: revision) else {
            throw FormSyFailure.message("当前连接未返回可核验的 GitHub Trace 目标。请在 FormSy Web 检查连接权限。")
        }
        let access = try await Self.gitHubRepositoryAccess(repository)
        guard access.visibility == "private", access.canPush else {
            throw FormSyFailure.message("请选择当前 Git 账号有写入权限的私有 Trace 仓库。")
        }
        return FormSyUploadTarget(repositoryURL: "https://github.com/\(repository)", visibility: access.visibility, connectionID: connection)
    }

    static func inspectedUploadRepository(_ reply: JSON, origin: String, serverID: String, project: String,
                                          connection: String, revision: String) -> String? {
        // This probe checks the target. The CLI verifies write access during transfer.
        guard reply["schema_version"] as? Int == 1, reply["server_origin"] as? String == origin,
              reply["upload_authorized"] as? Bool == false,
              let scope = reply["scope"] as? JSON, scope["schema_version"] as? Int == 1,
              scope["server_id"] as? String == serverID, scope["project_id"] as? String == project,
              scope["connection_id"] as? String == connection, scope["context_revision"] as? String == revision,
              scope["transcript_policy"] as? String == "metadata_and_transcript",
              scope["git_write_authorized"] as? Bool == false, let remote = scope["data_remote"] as? String else { return nil }
        return gitHubRepository(remote)
    }

    func uploadHistory(worktree: URL, sessionID: String, selection: FormSyUploadSelection, allowNewConsent: Bool = false,
                       expectedTarget: FormSyUploadTarget? = nil) async throws -> FormSyUploadReceipt {
        _ = try selection.validatedIDs()
        let state = try Self.statePath(sessionID)
        let scope = await diagnose(worktree: worktree, sessionID: sessionID)
        guard scope.sessionBound else { throw FormSyFailure.message("请先绑定这条会话。") }
        guard scope.captureEnabled == true else {
            throw FormSyFailure.message("当前 FormSy CLI 在全局采集暂停时无法准备上传。已有活动仍保存在本机。")
        }
        let approved = ["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(scope.uploadState)
        guard approved || (!selection.isApprovedOnly && allowNewConsent && scope.uploadState == "awaiting_first_upload") else {
            throw FormSyFailure.message("此会话缺少已授权的 FormSy 上传连接。已有活动仍保存在本机。")
        }
        let target = try await uploadTarget(worktree: worktree, sessionID: sessionID)
        guard target.visibility == "private", expectedTarget == nil || expectedTarget == target else {
            throw FormSyFailure.message("Trace 仓库公开或已改变。请选择经过核验的私有 Trace 仓库。")
        }
        let prepared = try Self.document((try await call(["history-prepare", "--config", Self.captureConfig.path,
            "--repo", worktree.path, "--source-session", sessionID, "--allow-upload"], cwd: worktree)).stdout)
        guard prepared["status"] as? String == "ready", prepared["state"] as? String == state,
              prepared["source_session_id"] as? String == sessionID, let consent = prepared["consent"] as? JSON,
              let revision = consent["revision"] as? String, let args = prepared["sync_args"] as? [String], args.first == "sync",
              Self.argument("--source-session", in: args) == sessionID, Self.argument("--state", in: args) == state,
              Self.argument("--connection", in: args) == target.connectionID,
              Self.argument("--capture-repo", in: args) == worktree.path,
              Self.argument("--remote", in: args).flatMap(Self.gitHubRepository)?.lowercased()
                == Self.gitHubRepository(target.repositoryURL)?.lowercased() else {
            throw FormSyFailure.message("CLI 返回的上传范围与已选会话不匹配。")
        }
        let historyOnly = prepared["history_only"] as? Bool == true
        if selection.isFutureOnly {
            guard !historyOnly else { throw FormSyFailure.message("这条会话使用历史专用连接，暂时无法授权后续活动。") }
            return FormSyUploadReceipt(status: "future_authorized", gitOID: nil)
        }
        if selection.includesAll, args.contains("--allow-tool-upload") || args.contains("--allow-material-upload") {
            throw FormSyFailure.message("当前连接配置了工具或材料正文上传。请逐条选择本次活动。")
        }
        if selection.includesAll, historyOnly {
            var after = 0
            var approved = false
            while true {
                try Task.checkCancellation()
                let page = try await historyCandidates(worktree: worktree, sessionID: sessionID, after: after)
                guard page.activities.allSatisfy({ ["user_message", "assistant_message", "delegated_message"].contains($0.kind) }) else {
                    throw FormSyFailure.message("历史专用连接仅支持已核验的对话活动。")
                }
                let ids = page.activities.map(\.id)
                if !ids.isEmpty {
                    try await approveHistory(worktree: worktree, sessionID: sessionID, state: state,
                                             revision: revision, selection: .selected(ids))
                    approved = true
                }
                guard let next = page.nextAfter else { break }
                guard next > after else { throw FormSyFailure.message("FormSy 返回的历史活动分页没有推进。") }
                after = next
            }
            if !approved, prepared["replayed"] as? Bool != true {
                return FormSyUploadReceipt(status: "nothing_to_upload", gitOID: nil)
            }
        } else if !selection.isApprovedOnly {
            try await approveHistory(worktree: worktree, sessionID: sessionID, state: state,
                                     revision: revision, selection: selection)
        }
        var uploadArgs = args
        if historyOnly {
            guard uploadArgs.last == "--history-preview" else { throw FormSyFailure.message("CLI 未提供历史预览协议。") }
            let preview: JSON
            do {
                preview = try Self.document((try await call(uploadArgs, cwd: worktree, timeout: 180)).stdout)
            } catch FormSyFailure.message(let code)
                where (selection.includesAll || selection.isApprovedOnly) && code == "history_selection_empty" {
                return FormSyUploadReceipt(status: "nothing_to_upload", gitOID: nil)
            }
            guard let oid = (preview["reference"] as? JSON)?["oid"] as? String, Self.gitObjectID(oid) else {
                throw FormSyFailure.message("CLI 未确认已选历史的冻结提交。")
            }
            uploadArgs.removeLast()
            uploadArgs += ["--approved-history-oid", oid]
        }
        let receipt = try await syncSession(uploadArgs, worktree: worktree,
                                            followReading: !historyOnly)
        return Self.uploadReceipt(receipt)
    }

    func syncSession(_ args: [String], worktree: URL, followReading: Bool,
                     authorizePublication: () throws -> Void = {}) async throws -> JSON {
        let deadline = ProcessInfo.processInfo.systemUptime + 900
        try authorizePublication()
        let receipt = try Self.document((try await call(args, cwd: worktree, timeout: 540)).stdout)
        guard followReading else { return receipt }
        return try await Self.finishReading(from: receipt, until: deadline) { timeout in
            try authorizePublication()
            return try Self.document((try await call(args, cwd: worktree, timeout: timeout)).stdout)
        }
    }

    static func finishReading(from initial: JSON, until deadline: TimeInterval,
                              sync: (TimeInterval) async throws -> JSON) async throws -> JSON {
        var receipt = initial
        guard let snapshot = receipt["reading_records_snapshot"] as? Int,
              let scope = receipt["scope_revision"] as? String, let consent = receipt["consent_revision"] as? String else {
            return receipt
        }
        // A live session can keep growing. Stop at this operation's first observed snapshot.
        while let previous = pendingReadingCursor(receipt, through: snapshot) {
            let budget = deadline - ProcessInfo.processInfo.systemUptime
            guard budget > 0 else { break }
            let next: JSON
            do {
                next = try await sync(min(budget, 540))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                break
            }
            guard next["scope_revision"] as? String == scope, next["consent_revision"] as? String == consent else { break }
            receipt = next
            guard let cursor = Self.pendingReadingCursor(receipt, through: snapshot), cursor > previous else { break }
        }
        return receipt
    }

    static func pendingReadingCursor(_ receipt: JSON, through snapshot: Int) -> Int? {
        guard receipt["approved_selection_complete"] as? Bool == false,
              let unscanned = receipt["reading_records_unscanned"] as? Int, unscanned > 0,
              let cursor = receipt["reading_sealed_through"] as? Int, cursor >= 0, cursor < snapshot else { return nil }
        return cursor
    }

    func approveHistory(worktree: URL, sessionID: String, state: String, revision: String,
                        selection: FormSyUploadSelection, keyPrefix: String = "connector") async throws {
        let ids = try selection.validatedIDs()
        let args = ["history-approve", "--state", state, "--source-session", sessionID, "--repo", worktree.path]
            + (try selection.historyArguments(revision: revision, keyPrefix: keyPrefix))
        do {
            let reply = try Self.document((try await call(args, cwd: worktree)).stdout)
            guard reply["status"] as? String == "approved", let approved = reply["activity_ids"] as? [String], !approved.isEmpty,
                  selection.includesAll || approved.sorted() == ids else {
                throw FormSyFailure.message("FormSy 未确认所选历史活动。")
            }
        } catch FormSyFailure.message(let code) where selection.includesAll && code == "history_selection_empty" {
            // Existing consent can still have pending new activities, turns or Git relations.
        }
    }

    static func uploadReceipt(_ document: JSON) -> FormSyUploadReceipt {
        let modern = document["stream_oid"] as? String
        let legacy = (document["reference"] as? JSON)?["oid"] as? String
        let committed = [modern, legacy].compactMap { $0 }.first(where: gitObjectID)
        let status = document["status"] as? String ?? "checked"
        if document["approved_selection_complete"] as? Bool == false {
            return FormSyUploadReceipt(status: "history_pending", gitOID: committed)
        }
        if let server = document["server_ingested"] as? String,
           server != "ingested", committed != nil, status != "nothing_to_upload" {
            return FormSyUploadReceipt(status: "git_confirmed_server_pending", gitOID: committed)
        }
        return FormSyUploadReceipt(status: status, gitOID: committed)
    }

    private func probeAuth(_ cli: URL) async -> (status: String, document: JSON) {
        do {
            let output = try await Self.runCLI(cli, ["auth", "status", "--json"] + targetFlags, timeout: 17)
            if output.status == 0 { return ("verified", try Self.document(output.stdout)) }
            let message = String(decoding: output.stderr, as: UTF8.self).lowercased()
            if message.contains("not logged in") || message.contains("unauthenticated") || message.contains("not configured") {
                return ("not_authenticated", [:])
            }
        } catch {}
        return ("unavailable", [:])
    }

    private func observation(_ cli: URL, _ args: [String], cwd: URL? = nil, timeout: TimeInterval = 19) async -> JSON {
        guard let output = try? await Self.runCLI(cli, args, cwd: cwd, timeout: timeout),
              output.status == 0, let row = try? Self.document(output.stdout) else { return [:] }
        return row
    }

    private func captureFallback(_ cli: URL, worktree: URL, sessionID: String?) async -> JSON {
        guard let data = try? Data(contentsOf: Self.captureConfig),
              let policy = try? Self.document(data), policy["mode"] as? String == "global_local",
              let root = policy["runtime_root"] as? String, root.hasPrefix("/") else { return [:] }
        let enabled = policy["disabled"] as? Bool != true
        var result: JSON = ["enabled": enabled, "worker": enabled ? "unconfirmed" : "disabled"]
        let status = URL(fileURLWithPath: root).appendingPathComponent("status.json")
        guard let file = try? FileHandle(forReadingFrom: status) else { return result }
        defer { try? file.close() }
        guard let snapshot = try? file.read(upToCount: 4 * 1024 * 1024),
              let worker = try? Self.document(snapshot), worker["schema_version"] as? Int == 1,
              let pid = worker["pid"] as? Int32, pid > 1,
              let stamp = worker["updated_at"] as? String else { return result }
        if enabled, worker["worker_phase"] as? String == "cycle_complete",
           let updated = Self.recentCaptureHeartbeat(stamp), kill(pid, 0) == 0 {
            result["worker"] = "running"
            result["heartbeat_at"] = updated
        }
        guard let sessionID, let state = try? Self.statePath(sessionID) else { return result }
        let scope = await observation(cli, ["history-candidates", "--state", state, "--source-session", sessionID,
                                            "--repo", worktree.path, "--limit", "1"], cwd: worktree, timeout: 6)
        let workerRow = (worker["sessions"] as? [String: JSON])?[sessionID]
        if let row = Self.boundHistorySnapshot(scope, worker: workerRow, source: sessionID, worktree: worktree) {
            result["session_diagnostics"] = [sessionID: row]
        }
        return result
    }

    static func recentCaptureHeartbeat(_ stamp: String, now: Date = .now) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = format.date(from: stamp), (0...120).contains(now.timeIntervalSince(date)) else { return nil }
        return date
    }

    static func boundHistorySnapshot(_ history: JSON, worker: JSON?, source: String, worktree: URL) -> JSON? {
        // The CLI checks the exact repository against the persisted registration.
        // The worker can still report an older binding or no binding at all.
        guard history["source_session_id"] as? String == source,
              history["local_only"] as? Bool == true,
              let session = history["session_id"] as? String, identifier(session),
              let worktreeID = history["worktree_id"] as? String, worktreeIdentity(worktreeID),
              let event = history["binding_event_id"] as? String, !event.isEmpty else { return nil }
        var row: JSON = ["binding_status": "bound", "session_id": session, "source_session_id": source,
                         "repository": worktree.path, "worktree_id": worktreeID,
                         "has_captured_activities": (history["activities"] as? [JSON])?.isEmpty == false]
        if worker?["source_session_id"] as? String == source, worker?["session_id"] as? String == session,
           worker?["binding_status"] as? String == "bound", let count = worker?["activities"] as? Int {
            row["collection"] = ["activities": count]
        }
        return row
    }

    func call(_ arguments: [String], cwd: URL? = nil, timeout: TimeInterval = 40) async throws -> CommandOutput {
        guard let cli = Self.cli else { throw FormSyFailure.message("请先安装 FormSy CLI。") }
        let output = try await Self.runCLI(cli, arguments, cwd: cwd, timeout: timeout)
        return try Self.checked(output, tool: cli)
    }

    private static func runCLI(_ cli: URL, _ arguments: [String], cwd: URL? = nil, timeout: TimeInterval) async throws -> CommandOutput {
        // Give a started CLI credential rotation its 20-second commit budget after SIGTERM.
        try await CommandRunner.run(cli, arguments, cwd: cwd, environment: Self.environment, timeout: timeout,
                                    terminationGrace: canRefreshLogin(arguments) ? 22 : 1)
    }

    static func canRefreshLogin(_ arguments: [String]) -> Bool {
        switch Array(arguments.prefix(2)) {
        case ["auth", "status"], ["doctor", "project"], ["project", "show"], ["project", "discover"], ["project", "bind"],
             ["native", "collector-identity"], ["native", "upload-context"], ["native", "stream-receipt"]:
            return true
        default: break
        }
        switch arguments.first {
        case "sync", "upload-approve":
            return arguments.contains("--scope-helper")
        case "history-prepare":
            return arguments.contains("--allow-upload")
        case "upload-status":
            return arguments.contains { $0 == "--check-server" || $0 == "--wait-server" || $0.hasPrefix("--wait-server=") }
        default:
            return false
        }
    }

    typealias JSON = [String: Any]

    static func document(_ data: Data) throws -> JSON {
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSON else {
            throw FormSyFailure.message("无法读取 FormSy 的 JSON 回执。")
        }
        return result
    }

    static func runChecked(_ tool: URL, _ arguments: [String], cwd: URL? = nil,
                           environment: [String: String] = [:], timeout: TimeInterval = 45) async throws -> CommandOutput {
        let output = try await CommandRunner.run(tool, arguments, cwd: cwd, environment: environment, timeout: timeout)
        return try checked(output, tool: tool)
    }

    private static func checked(_ output: CommandOutput, tool: URL) throws -> CommandOutput {
        guard output.status == 0 else {
            let raw = String(decoding: output.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
            throw FormSyFailure.message(raw.map(sanitize) ?? "\(tool.lastPathComponent) 退出码 \(output.status)。")
        }
        return output
    }

    static func python() async throws -> URL {
        let paths = [home.appendingPathComponent(".local/bin"), URL(fileURLWithPath: "/opt/homebrew/bin"),
                     URL(fileURLWithPath: "/usr/local/bin")]
        for name in ["python3", "python3.14", "python3.13", "python3.12", "python3.11"] {
            guard let executable = CommandRunner.locate(name, extra: paths.map({ $0.appendingPathComponent(name) })),
                  let result = try? await CommandRunner.run(executable, ["-c", "import sys; sys.exit(sys.version_info < (3, 11))"], timeout: 6),
                  result.status == 0 else { continue }
            return executable
        }
        throw FormSyFailure.message("FormSy SOP 需要 Python 3.11 或更新版本。请从 python.org 安装后重试。")
    }

    private static func sanitize(_ message: String) -> String {
        message.replacingOccurrences(of: #"https?://[^/\s]+@"#, with: "https://[凭据已隐藏]@", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(token|authorization|password|secret)[=:][^\s]+"#,
                                  with: "$1=[已隐藏]", options: .regularExpression)
            .prefix(320).description
    }

    static func statePath(_ sourceID: String) throws -> String {
        guard identifier(sourceID), let data = try? Data(contentsOf: captureConfig),
              let config = try? document(data), let root = config["state_root"] as? String, root.hasPrefix("/") else {
            throw FormSyFailure.message("无法找到这条会话的本地采集状态。")
        }
        return URL(fileURLWithPath: root).appendingPathComponent(sourceID).path
    }

    static func identifier(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#, options: .regularExpression) != nil
    }

    static func gitObjectID(_ value: String) -> Bool {
        value.range(of: #"^[a-f0-9]{40}\z"#, options: .regularExpression) != nil
    }

    private static func argument(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private static func scopedSession(in status: JSON, source: String, worktree: URL) -> JSON? {
        guard let row = (status["session_diagnostics"] as? [String: JSON])?[source] else { return nil }
        if let recordedSource = row["source_session_id"] as? String, recordedSource != source { return nil }
        if let repository = row["repository"] as? String {
            guard repository.hasPrefix("/"), URL(fileURLWithPath: repository).resolvingSymlinksInPath().standardizedFileURL.path
                == worktree.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
        }
        return row
    }

    private static func transientLocalState(_ reason: String?) -> Bool {
        switch reason {
        case "state_busy_or_missing", "state_missing", "state_unavailable": true
        default: false
        }
    }

    static func worktreeIdentity(_ value: String) -> Bool {
        value.range(of: #"^[a-f0-9]{64}\z"#, options: .regularExpression) != nil
    }

    // Scoped CLI status filters its worker snapshot by exact registered worktree before trying the state lock.
    private static func boundScopedSnapshot(in status: JSON, source: String, row: JSON) -> JSON? {
        guard row["source_session_id"] as? String == source, row["repository"] is String,
              let worktreeID = row["worktree_id"] as? String, worktreeIdentity(worktreeID),
              let sessions = (status["status"] as? JSON)?["sessions"] as? [String: JSON], let saved = sessions[source],
              saved["source_session_id"] as? String == source, saved["binding_status"] as? String == "bound",
              let nativeSession = saved["session_id"] as? String, identifier(nativeSession) else { return nil }
        if let currentSession = row["session_id"] as? String, currentSession != nativeSession { return nil }
        var proven = row
        proven["binding_status"] = "bound"
        proven["session_id"] = nativeSession
        proven["collection"] = saved
        return proven
    }

    // The scoped status deliberately excludes all unbound registrations. Use
    // the unscoped local read only to match the selected exact source and Git root.
    private static func pendingRegistration(in status: JSON, source: String, worktree: URL) -> JSON? {
        let root = worktree.resolvingSymlinksInPath().standardizedFileURL.path
        guard let row = (status["session_diagnostics"] as? [String: JSON])?[source], row["source_session_id"] as? String == source,
              row["binding_status"] as? String == "awaiting_binding", row["local"] as? String == "collected",
              let recorded = row["repository"] as? String, recorded.hasPrefix("/"),
              URL(fileURLWithPath: recorded).resolvingSymlinksInPath().standardizedFileURL.path == root else { return nil }
        return row
    }

    private static func safeRemote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if var uri = URLComponents(string: raw), uri.host != nil {
            uri.user = nil
            uri.password = nil
            uri.query = nil
            uri.fragment = nil
            return uri.string
        }
        if let separator = raw.firstIndex(of: "@") { return String(raw[raw.index(after: separator)...]) }
        return raw
    }

    static func gitHubRepository(_ remote: String) -> String? {
        let path: String
        if remote.hasPrefix("git@github.com:") {
            path = String(remote.dropFirst("git@github.com:".count))
        } else {
            guard let components = URLComponents(string: remote), components.host?.lowercased() == "github.com",
                  ["https", "ssh"].contains(components.scheme), components.port == nil, components.password == nil,
                  components.query == nil, components.fragment == nil else { return nil }
            path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let name = path.replacingOccurrences(of: #"\.git$"#, with: "", options: .regularExpression)
        return name.range(of: #"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) == nil ? nil : name
    }

    private static func repositoryName(_ remote: String?) -> String? {
        guard let remote else { return nil }
        let path = URLComponents(string: remote)?.path ?? remote
        let pieces = path.split(separator: "/").suffix(2)
        return pieces.isEmpty ? nil : pieces.joined(separator: "/").replacingOccurrences(of: #"\.git$"#, with: "", options: .regularExpression)
    }
}
