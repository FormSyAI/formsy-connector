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
    var sessionBound = false
    var sessionBindingState = "not_checked"
    var sessionBindingProblem: String?
    var activities: Int?
    var projectID: String?
    var projectName: String?
    var matchingProjects: [FormSyProject]?
    var projectVerified = false
    var connectionID: String?
    var uploadState = "not_checked"
    var gitConfirmed = false
    var gitReceipt: FormSyGitReceipt?
    var serverIngested = "not_checked"
    var webState: FormSyWebState = .notChecked
    var remote: String?
    var gitOID: String?
    var formsySessionID: String?
    var repository: String?
    var serverOrigin: String?
    var notes = [String]()
}

struct FormSyGitReceipt: Equatable {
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

    private static var isolatedHome: URL? {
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

    private static var captureConfig: URL {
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

    func diagnose(worktree: URL, sessionID: String? = nil, connectionID: String? = nil) async -> FormSyDiagnostics {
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
        async let capture = observation(cli, ["capture", "status", "--repo", worktree.path])

        let versionInfo = await version
        let runtimeInfo = await runtime
        let kit = await doctor
        let workspaceIdentity = await identity
        let projectInfo = await project
        let liveCapture = await capture
        var captureInfo = liveCapture.isEmpty ? await captureFallback(cli, worktree: worktree, sessionID: sessionID) : liveCapture
        if let sessionID, let rows = captureInfo["session_diagnostics"] as? [String: JSON],
           rows[sessionID]?["upload_state"] as? String == "state_unavailable" {
            let fallback = await captureFallback(cli, worktree: worktree, sessionID: sessionID)
            if let local = (fallback["session_diagnostics"] as? [String: JSON])?[sessionID] {
                var corrected = rows
                corrected[sessionID] = local
                captureInfo["session_diagnostics"] = corrected
            }
        }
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
        result.captureEnabled = captureInfo["enabled"] as? Bool
        let captureFileExists = FileManager.default.fileExists(atPath: Self.captureConfig.path)
        if result.captureEnabled == nil, !captureFileExists { result.captureEnabled = false }
        result.workerState = captureInfo["worker"] as? String ?? (captureFileExists ? "unavailable" : "not_configured")
        if captureInfo["config_pending"] as? Bool == true { result.workerState = "config_pending" }
        if authInfo.status == "verified" { result.matchingProjects = try? await projects(worktree: worktree) }
        if let projectID = result.projectID {
            let bound = await observation(cli, ["project", "show", "--json"], cwd: worktree)
            let receipt = bound["binding"] as? JSON ?? bound
            if receipt["project_id"] as? String == projectID {
                let actualOrigin = receipt["origin"] as? String
                let expectedOrigin = result.serverOrigin?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let actualOrigin, let expectedOrigin, actualOrigin != expectedOrigin {
                    result.projectID = nil
                    result.notes.append("现有 Git 绑定属于另一台 FormSy Server。")
                } else if let match = result.matchingProjects?.first(where: { $0.id == projectID }) {
                    result.projectName = match.name
                    if let instance = authInfo.document["server_id"] as? String {
                        result.projectVerified = actualOrigin != nil && actualOrigin == expectedOrigin
                            && receipt["server_id"] as? String == instance
                    }
                }
            }
        }
        if let binding = projectInfo["binding"] as? JSON, let reason = binding["reason"] as? String,
           binding["status"] as? String != "ready" {
            result.notes.append(reason)
        }
        if kit["installed"] as? Bool != true {
            result.notes.append("Codex FormSy Development Kit 未就绪。")
        }
        var sessionRow = sessionID.flatMap { (captureInfo["session_diagnostics"] as? [String: JSON])?[$0] }
        if let sessionID, sessionRow == nil, result.captureEnabled == true, !liveCapture.isEmpty {
            let localStatus = await observation(cli, ["capture", "status"])
            sessionRow = Self.pendingRegistration(in: localStatus, source: sessionID, worktree: worktree)
        }
        if let sessionID, let row = sessionRow {
            result.sessionBindingState = row["binding_status"] as? String ?? "not_checked"
            result.sessionBound = result.sessionBindingState == "bound"
            result.activities = (row["collection"] as? JSON)?["activities"] as? Int
                ?? ((captureInfo["sessions"] as? [String: JSON])?[sessionID])?["activities"] as? Int
            result.formsySessionID = row["session_id"] as? String
            result.uploadState = row["upload_state"] as? String ?? "not_checked"
            result.gitConfirmed = row["git_confirmed"] as? Bool ?? false
            if connectionID != nil { result.gitConfirmed = false }
        } else if sessionID != nil, !captureInfo.isEmpty {
            result.sessionBindingState = "not_collected"
        }
        if let sessionID, result.sessionBound {
            await readStandaloneReceipt(cli, sessionID: sessionID, worktree: worktree,
                                        serverID: authInfo.document["server_id"] as? String,
                                        connectionID: connectionID, result: &result)
        }
        return result
    }

    private func readStandaloneReceipt(_ cli: URL, sessionID: String, worktree: URL, serverID: String?,
                                       connectionID: String?, result: inout FormSyDiagnostics) async {
        guard let state = try? Self.statePath(sessionID), let project = result.projectID else { return }
        let upload = await observation(cli, ["upload-status", "--state", state, "--source-session", sessionID,
                                             "--capture-repo", worktree.path], cwd: worktree)
        guard let consent = upload["consent"] as? JSON, consent["source_session_id"] as? String == sessionID else { return }
        if !result.gitConfirmed, connectionID == nil, upload["upload_revoked"] as? Bool != true {
            result.uploadState = "authorized_waiting_publication"
        }
        let all = upload["confirmed_receipts"] as? [JSON] ?? []
        let confirmed = all.filter { item in
            guard item["status"] as? String == "git_confirmed", let scope = item["scope"] as? JSON,
                  scope["project_id"] as? String == project, let instance = serverID else { return false }
            return scope["server_id"] as? String == instance
                && (connectionID == nil || scope["connection_id"] as? String == connectionID)
        }.max { ($0["confirmed_at"] as? String ?? "") < ($1["confirmed_at"] as? String ?? "") }
        guard let confirmed, let scope = confirmed["scope"] as? JSON,
              let connection = scope["connection_id"] as? String, Self.identifier(connection),
              let reference = confirmed["reference"] as? JSON, let oid = reference["oid"] as? String, Self.gitObjectID(oid),
              let ref = reference["ref"] as? String, ref.hasPrefix("refs/formsy/streams/"),
              let sequence = confirmed["stream_sequence"] as? Int, sequence > 0 else { return }
        result.gitConfirmed = true
        result.gitOID = oid
        result.connectionID = connection
        result.uploadState = upload["upload_revoked"] as? Bool == true ? "revoked" : "git_confirmed"
        let stream = String(ref.dropFirst("refs/formsy/streams/".count))
        guard let instance = serverID, let origin = result.serverOrigin, ConnectorSettings.origin(origin) != nil,
              Self.identifier(project), let nativeSession = result.formsySessionID,
              Self.identifier(nativeSession), Self.identifier(stream) else { return }
        result.gitReceipt = .init(origin: origin, serverID: instance, projectID: project, connectionID: connection,
                                  sessionID: nativeSession, streamID: stream, oid: oid, sequence: sequence)
    }

    func checkServer(_ expected: FormSyGitReceipt) async -> String {
        guard let cli = Self.cli else { return "unavailable" }
        let receipt = await observation(cli, ["native", "stream-receipt", "--server", expected.origin,
            "--expected-server-id", expected.serverID, "--project", expected.projectID, "--connection", expected.connectionID,
            "--session", expected.sessionID, "--stream", expected.streamID, "--expected-oid", expected.oid,
            "--expected-sequence", String(expected.sequence)] + (allowLoopbackHTTP ? ["--allow-loopback-http"] : []))
        guard receipt["server_origin"] as? String == expected.origin, receipt["server_id"] as? String == expected.serverID,
              receipt["project_id"] as? String == expected.projectID, receipt["connection_id"] as? String == expected.connectionID,
              receipt["session_id"] as? String == expected.sessionID, receipt["stream_id"] as? String == expected.streamID,
              receipt["expected_oid"] as? String == expected.oid, receipt["expected_sequence"] as? Int == expected.sequence else {
            return receipt.isEmpty ? "unavailable" : "mismatch"
        }
        switch receipt["status"] as? String {
        case "server_ingested": return "ingested"
        case "pending", "not_found": return "pending"
        default: return "unavailable"
        }
    }

    func login() async throws {
        _ = try await call(["login", "--json"] + targetFlags, timeout: 650)
    }

    func setup(worktree: URL, upgrade: Bool = false) async throws {
        let status = try await Self.python()
        try FileManager.default.createDirectory(at: Self.codexHome, withIntermediateDirectories: true)
        let args = ["setup", "codex", "--codex-home", Self.codexHome.path, "--worktree", worktree.path,
                    "--python", status.path, "--json"] + (upgrade ? ["--upgrade"] : [])
        _ = try await call(args, cwd: worktree, timeout: 800)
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

    func bindSession(worktree: URL, sessionID: String) async throws {
        guard Self.identifier(sessionID) else { throw FormSyFailure.message("Codex 会话 ID 无效。") }
        let canonical = worktree.resolvingSymlinksInPath().standardizedFileURL.path
        let status = try Self.document((try await call(["capture", "status"], cwd: worktree)).stdout)
        if let row = (status["session_diagnostics"] as? [String: JSON])?[sessionID],
           row["source_session_id"] as? String == sessionID, row["binding_status"] as? String == "bound",
           row["repository"] as? String == canonical { return }
        guard status["enabled"] as? Bool == true,
              Self.pendingRegistration(in: status, source: sessionID, worktree: worktree) != nil else {
            throw FormSyFailure.message("这条会话尚无可绑定的本地采集登记。请先从选定工作树启动或继续对话并刷新。")
        }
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

    func uploadHistory(worktree: URL, sessionID: String, activityIDs: [String], allowNewConsent: Bool = false,
                       expectedTarget: FormSyUploadTarget? = nil) async throws -> FormSyUploadReceipt {
        let ids = Array(Set(activityIDs)).sorted()
        guard !ids.isEmpty, ids.count <= 100, ids.allSatisfy({ $0.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }) else {
            throw FormSyFailure.message("请选择 1 到 100 条有效活动。")
        }
        let state = try Self.statePath(sessionID)
        let scope = await diagnose(worktree: worktree, sessionID: sessionID)
        guard scope.sessionBound else { throw FormSyFailure.message("请先绑定这条会话。") }
        guard scope.captureEnabled == true else {
            throw FormSyFailure.message("当前 FormSy CLI 在全局采集暂停时无法准备上传。已有活动仍保存在本机。")
        }
        let approved = ["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(scope.uploadState)
        guard approved || (allowNewConsent && scope.uploadState == "awaiting_first_upload") else {
            throw FormSyFailure.message("此会话缺少已授权的 FormSy 上传连接。已有活动仍保存在本机。")
        }
        let target = try await uploadTarget(worktree: worktree, sessionID: sessionID)
        guard target.visibility == "private" || target.visibility == "internal", expectedTarget == nil || expectedTarget == target else {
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
        let approvalHash = SHA256.hash(data: Data((revision + ids.joined()).utf8)).map { String(format: "%02x", $0) }.joined()
        _ = try await call(["history-approve", "--state", state, "--source-session", sessionID, "--repo", worktree.path,
                            "--consent-revision", revision, "--id", "connector-\(approvalHash)", "--activity-ids", ids.joined(separator: ","),
                            "--approve-history", "--allow-upload"], cwd: worktree)
        var uploadArgs = args
        if prepared["history_only"] as? Bool == true {
            guard uploadArgs.last == "--history-preview" else { throw FormSyFailure.message("CLI 未提供历史预览协议。") }
            let preview = try Self.document((try await call(uploadArgs, cwd: worktree, timeout: 180)).stdout)
            guard let oid = (preview["reference"] as? JSON)?["oid"] as? String, Self.gitObjectID(oid) else {
                throw FormSyFailure.message("CLI 未确认已选历史的冻结提交。")
            }
            uploadArgs.removeLast()
            uploadArgs += ["--approved-history-oid", oid]
        }
        let receipt = try Self.document((try await call(uploadArgs, cwd: worktree, timeout: 180)).stdout)
        return Self.uploadReceipt(receipt)
    }

    static func uploadReceipt(_ document: JSON) -> FormSyUploadReceipt {
        let modern = document["stream_oid"] as? String
        let legacy = (document["reference"] as? JSON)?["oid"] as? String
        let committed = [modern, legacy].compactMap { $0 }.first(where: gitObjectID)
        return FormSyUploadReceipt(status: document["status"] as? String ?? "checked", gitOID: committed)
    }

    private func probeAuth(_ cli: URL) async -> (status: String, document: JSON) {
        do {
            let output = try await CommandRunner.run(cli, ["auth", "status", "--json"] + targetFlags,
                                                     environment: Self.environment, timeout: 17)
            if output.status == 0 { return ("verified", try Self.document(output.stdout)) }
            let message = String(decoding: output.stderr, as: UTF8.self).lowercased()
            if message.contains("not logged in") || message.contains("unauthenticated") || message.contains("not configured") {
                return ("not_authenticated", [:])
            }
        } catch {}
        return ("unavailable", [:])
    }

    private func observation(_ cli: URL, _ args: [String], cwd: URL? = nil) async -> JSON {
        guard let output = try? await CommandRunner.run(cli, args, cwd: cwd, environment: Self.environment, timeout: 19),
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
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if enabled, worker["worker_phase"] as? String == "cycle_complete",
           let updated = format.date(from: stamp), (0...120).contains(Date().timeIntervalSince(updated)), kill(pid, 0) == 0 {
            result["worker"] = "running"
        }
        guard let sessionID, let state = try? Self.statePath(sessionID),
              let row = (worker["sessions"] as? [String: JSON])?[sessionID], row["source_session_id"] as? String == sessionID,
              row["binding_status"] as? String == "bound" else { return result }
        let scope = await observation(cli, ["history-candidates", "--state", state, "--source-session", sessionID,
                                            "--repo", worktree.path, "--limit", "1"], cwd: worktree)
        guard scope["source_session_id"] as? String == sessionID, scope["worktree_id"] is String,
              scope["binding_event_id"] is String else { return result }
        result["session_diagnostics"] = [sessionID: ["binding_status": "bound", "session_id": row["session_id"] ?? NSNull(),
                                                      "collection": ["activities": row["activities"] ?? NSNull()]]]
        return result
    }

    func call(_ arguments: [String], cwd: URL? = nil, timeout: TimeInterval = 40) async throws -> CommandOutput {
        guard let cli = Self.cli else { throw FormSyFailure.message("请先安装 FormSy CLI。") }
        return try await Self.runChecked(cli, arguments, cwd: cwd, environment: Self.environment, timeout: timeout)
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
        value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
    }

    static func gitObjectID(_ value: String) -> Bool {
        value.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil
    }

    private static func argument(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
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
