import CryptoKit
import Darwin
import Foundation

struct FormSySplitTarget: Equatable, Sendable {
    let target: FormSyUploadTarget
    let origin: String
    let instance: String
    let project: String
    let connection: String
    let revision: String
    let remote: String

    fileprivate let source: String?
    fileprivate let worktreeID: String?
    fileprivate let repositoryIdentity: String
    fileprivate let loopback: Bool

    var repositoryURL: String { target.repositoryURL }
    var visibility: String { target.visibility }
    var connectionID: String { connection }

    fileprivate var scopeArguments: [String] {
        ["--server", origin, "--expected-server-id", instance, "--project", project, "--connection", connection]
            + (loopback ? ["--allow-loopback-http"] : [])
    }
}

private struct FormSyStreamHead: Hashable {
    let ref: String
    let oid: String
    let sequence: Int
}

private final class FormSyGitHubMetadataRequest: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension FormSyService {
    func splitUploadTarget(worktree: URL, sessionID: String, connectionID: String) async throws -> FormSySplitTarget {
        guard Self.identifier(sessionID) else { throw FormSyFailure.message("FormSy 会话 ID 无效。") }
        let state = try Self.statePath(sessionID)
        let history = try await splitDocument(["history-candidates", "--state", state, "--source-session", sessionID,
                                               "--repo", worktree.path, "--limit", "1"], cwd: worktree)
        guard history["source_session_id"] as? String == sessionID,
              let sourceRepository = history["repository_identity"] as? String, sourceRepository.hasPrefix("git:"),
              let worktreeID = history["worktree_id"] as? String, Self.splitDigest(worktreeID) else {
            throw FormSyFailure.message("会话与当前工作树不匹配。")
        }
        return try await privateTraceTarget(worktree: worktree, connectionID: connectionID, sessionID: sessionID,
                                            sourceRepository: sourceRepository, worktreeID: worktreeID)
    }

    func verifyProjectTrace(worktree: URL, project: FormSyProjectScope, connectionID: String) async throws -> FormSyUploadTarget {
        try await privateTraceTarget(worktree: worktree, connectionID: connectionID, expectedProject: project).target
    }

    private func privateTraceTarget(worktree: URL, connectionID: String, expectedProject: FormSyProjectScope? = nil,
                                    sessionID: String? = nil, sourceRepository: String? = nil,
                                    worktreeID: String? = nil) async throws -> FormSySplitTarget {
        guard Self.identifier(connectionID) else { throw FormSyFailure.message("FormSy 连接 ID 无效。") }
        let receipt = try await splitDocument(["project", "show", "--json"], cwd: worktree)
        let binding = receipt["binding"] as? JSON ?? receipt
        let code = try await splitDocument(["project", "local-identity", "--worktree", worktree.path], cwd: worktree)
        let selectedServer = server.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let origin = binding["origin"] as? String, selectedServer.isEmpty || selectedServer == origin,
              let instance = binding["server_id"] as? String, UUID(uuidString: instance) != nil,
              let project = binding["project_id"] as? String, Self.identifier(project),
              expectedProject == nil || expectedProject == FormSyProjectScope(serverID: instance, projectID: project),
              let repositoryID = binding["repository_id"] as? String,
              let checkoutRemote = code["remote_url"] as? String, let checkoutRepository = Self.gitHubRepository(checkoutRemote) else {
            throw FormSyFailure.message("请先核验选定会话、工作树和 Git 仓库对应的 FormSy 项目。")
        }
        let loopback = binding["development_loopback_http"] as? Bool == true
        guard !loopback || allowLoopbackHTTP else { throw FormSyFailure.message("当前配置没有启用本地测试 Server。") }
        let scopeFlags = ["--server", origin, "--expected-server-id", instance, "--project", project, "--connection", connectionID]
            + (loopback ? ["--allow-loopback-http"] : [])
        let result = try await splitDocument(["native", "upload-context"] + scopeFlags)
        guard result["server_origin"] as? String == origin, result["upload_authorized"] as? Bool == false,
              let scope = result["scope"] as? JSON, scope["server_id"] as? String == instance,
              scope["project_id"] as? String == project, scope["connection_id"] as? String == connectionID,
              scope["repository_id"] as? String == repositoryID, scope["provider"] as? String == "github",
              scope["provider_instance"] as? String == "https://github.com",
              scope["transcript_policy"] as? String == "metadata_and_transcript", scope["git_write_authorized"] as? Bool == false,
              let revision = scope["context_revision"] as? String, Self.splitDigest(revision),
              let codeRemote = scope["code_remote"] as? String, let codeRepository = Self.gitHubRepository(codeRemote),
              codeRepository.caseInsensitiveCompare(checkoutRepository) == .orderedSame,
              let dataRemote = scope["data_remote"] as? String, dataRemote.hasPrefix("https://github.com/"),
              let dataRepository = Self.gitHubRepository(dataRemote), dataRepository.caseInsensitiveCompare(codeRepository) != .orderedSame else {
            throw FormSyFailure.message("这个连接没有为选定代码仓库使用独立的 GitHub Trace 目标，或未启用正文同步。")
        }
        let repositoryIdentity = "git:" + Self.splitSHA(codeRemote.hasSuffix(".git") ? String(codeRemote.dropLast(4)) : codeRemote)
        guard sourceRepository == nil || sourceRepository == repositoryIdentity else {
            throw FormSyFailure.message("会话的代码仓库与 Trace 连接不匹配。")
        }
        let access = try await Self.gitHubRepositoryAccess(dataRepository)
        guard access.visibility == "private", access.canPush else {
            throw FormSyFailure.message("请选择当前 Git 账号有写入权限的私有 Trace 仓库。")
        }
        let target = FormSyUploadTarget(repositoryURL: "https://github.com/\(dataRepository)", visibility: "private", connectionID: connectionID)
        return FormSySplitTarget(target: target, origin: origin, instance: instance, project: project, connection: connectionID,
                                 revision: revision, remote: dataRemote, source: sessionID, worktreeID: worktreeID,
                                 repositoryIdentity: repositoryIdentity, loopback: loopback)
    }

    func splitUpload(target: FormSySplitTarget, worktree: URL, sessionID: String, selection: FormSyUploadSelection,
                     allowNewConsent: Bool) async throws -> FormSyUploadReceipt {
        try await splitUpload(target: target, worktree: worktree, sessionID: sessionID, selection: selection,
                              allowNewConsent: allowNewConsent, savedGrant: nil, authorizePublication: {})
    }

    func syncAuthorizedPrivateTrace(worktree: URL, source: String, configuredConnections: [String: String],
                                    mayPublish: (PrivateTraceGrant) -> Bool) async throws -> FormSyUploadReceipt? {
        let state = try Self.statePath(source)
        let status = try await splitLocalDocument(["upload-status", "--state", state, "--source-session", source,
                                                  "--capture-repo", worktree.path], cwd: worktree)
        guard let grant = PrivateTraceGrant(status, source: source, configuredConnections: configuredConnections),
              mayPublish(grant) else { return nil }
        let target = try await splitUploadTarget(worktree: worktree, sessionID: source, connectionID: grant.connection)
        return try await splitUpload(target: target, worktree: worktree, sessionID: source, selection: .approvedOnly,
                                     allowNewConsent: false, savedGrant: grant) {
            guard mayPublish(grant) else { throw CancellationError() }
        }
    }

    private func splitUpload(target: FormSySplitTarget, worktree: URL, sessionID: String, selection: FormSyUploadSelection,
                             allowNewConsent: Bool, savedGrant: PrivateTraceGrant?,
                             authorizePublication: () throws -> Void) async throws -> FormSyUploadReceipt {
        let ids = try selection.validatedIDs()
        guard target.source == sessionID, let worktreeID = target.worktreeID else {
            throw FormSyFailure.message("已确认的上传目标不属于这条会话。")
        }
        if savedGrant == nil {
            let current = try await splitUploadTarget(worktree: worktree, sessionID: sessionID, connectionID: target.connection)
            guard current == target else { throw FormSyFailure.message("已确认的 Trace 目标发生变化，请重新选择。") }
        }
        let state = try Self.statePath(sessionID)
        guard let helper = Self.cli, let git = CommandRunner.locate("git") else {
            throw FormSyFailure.message("需要可用的 FormSy CLI 和 Git 才能发布会话。")
        }

        let directory = Self.home.appendingPathComponent("Library/Application Support/FormSy Connector/trace-checkouts", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appendingPathComponent(".upload-\(sessionID).lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw FormSyFailure.message("无法打开会话上传锁。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw FormSyFailure.message("此会话已有上传正在处理。") }

        let sourceArgs = ["--state", state, "--source-session", sessionID]
        let readArgs = sourceArgs + ["--capture-repo", worktree.path]
        let status = try await splitLocalDocument(["upload-status"] + readArgs, cwd: worktree)
        if let savedGrant {
            guard target.instance == savedGrant.project.serverID, target.project == savedGrant.project.projectID,
                  target.connection == savedGrant.connection, worktreeID == savedGrant.worktreeID,
                  PrivateTraceGrant(status, source: sessionID,
                                    configuredConnections: [savedGrant.project.tracePreferenceKey: target.connection]) == savedGrant else {
                throw FormSyFailure.message("原有私有 Trace 授权已变更。")
            }
        }
        try authorizePublication()
        guard status["upload_revoked"] as? Bool == false, status["requires_reauthorization"] as? Int == 0 else {
            throw FormSyFailure.message("这条会话的上传授权已撤销或需要重新授权。")
        }
        guard let pending = status["pending"] as? Int, pending >= 0 else {
            throw FormSyFailure.message("无法读取此会话的待传状态。")
        }
        let existing = status["consent"] as? JSON
        guard pending == 0 || existing != nil else {
            throw FormSyFailure.message("此会话有待确认的发布，但未能核验对应授权。")
        }
        guard existing != nil || (!selection.isApprovedOnly && allowNewConsent) else {
            throw FormSyFailure.message("首次上传需要明确授权当前会话的后续活动。")
        }
        if let existing {
            guard status["scope_revision"] as? String == target.revision, existing["source_session_id"] as? String == sessionID,
                  existing["repository_identity"] as? String == target.repositoryIdentity,
                  existing["worktree_id"] as? String == worktreeID, existing["tool_upload"] as? Bool == false,
                  let revision = existing["revision"] as? String, UUID(uuidString: revision) != nil else {
                throw FormSyFailure.message("已有上传授权与当前工作树、目标或消息范围不同。")
            }
        }
        if selection.isFutureOnly, existing != nil {
            return FormSyUploadReceipt(status: "future_authorized", gitOID: nil)
        }
        if case .selected = selection { try await checkSplitHistory(ids, worktree: worktree, sessionID: sessionID) }

        let context = try await splitLocalDocument(["context"] + sourceArgs + ["--repo", worktree.path], cwd: worktree)
        let taskArgs = try Self.uploadTaskArguments(context, source: sessionID, worktree: worktree,
                                                    repositoryIdentity: target.repositoryIdentity, worktreeID: worktreeID)
        if let captured = context["actor"] as? JSON,
           let identity = try? await splitDocument(["native", "collector-identity", "--server", target.origin,
                "--expected-server-id", target.instance] + (target.loopback ? ["--allow-loopback-http"] : []), cwd: worktree),
           let current = identity["actor"] as? JSON, Self.collectorsDiffer(captured, current) {
            throw FormSyFailure.message(Self.captureIdentityMismatch)
        }
        let data = try await Self.splitDataCheckout(remote: target.remote, directory: directory, git: git)
        let transport = readArgs + ["--repo", data.path, "--remote", target.remote, "--scope-helper", helper.path]
            + target.scopeArguments + ["--scope-revision", target.revision, "--allow-upload"] + taskArgs
        let consent: String
        if let previous = existing?["revision"] as? String {
            consent = previous
        } else {
            guard let policy = status["capture_privacy_policy"] as? String,
                  ["native-v2-bounded-redaction-v1", "native-v2-bounded-redaction-v2"].contains(policy) else {
                throw FormSyFailure.message("当前会话的隐私策略无法核验。")
            }
            let key = Self.splitSHA("\(sessionID):\(target.revision)")
            let historyFlag = selection.includesAll ? ["--approve-history"] : selection.isFutureOnly ? ["--future-only"] : []
            let approval = try await splitDocument(["upload-approve"] + transport + ["--id", "connector-first-\(key)",
                                                       "--privacy-policy", policy] + historyFlag, cwd: worktree, timeout: 75)
            guard approval["status"] as? String == "approved", let granted = approval["consent"] as? JSON,
                  granted["source_session_id"] as? String == sessionID,
                  granted["repository_identity"] as? String == target.repositoryIdentity,
                  granted["worktree_id"] as? String == worktreeID,
                  granted["history_approved"] as? Bool == selection.includesAll,
                  granted["tool_upload"] as? Bool == false,
                  let revision = granted["revision"] as? String, UUID(uuidString: revision) != nil else {
                throw FormSyFailure.message("FormSy 未返回与当前会话和范围相符的授权回执。")
            }
            consent = revision
        }

        if selection.isFutureOnly { return FormSyUploadReceipt(status: "future_authorized", gitOID: nil) }

        let syncArgs = ["sync"] + transport + ["--consent-revision", consent]
        if pending > 0 {
            try authorizePublication()
            let retry = try await splitDocument(syncArgs + ["--frozen-only"], cwd: worktree, timeout: 540)
            guard retry["status"] as? String == "frozen_refs_confirmed" || retry["git_uploaded"] as? Bool == true else {
                throw FormSyFailure.message("原有 Git 发布尚未确认。")
            }
        }
        if !selection.isApprovedOnly && (existing != nil || !selection.includesAll) {
            try await approveHistory(worktree: worktree, sessionID: sessionID, state: state,
                                     revision: consent, selection: selection, keyPrefix: "connector-history")
        }

        let receipt: JSON
        do {
            receipt = try await syncSession(syncArgs, worktree: worktree, followReading: true,
                                            authorizePublication: authorizePublication)
        } catch is CancellationError {
            throw CancellationError()
        } catch FormSyFailure.message("native_publication_actor_changed") {
            throw FormSyFailure.message(Self.captureIdentityMismatch)
        } catch {
            throw FormSyFailure.message("Git 发布结果待核验。请先刷新回执，再处理本次上传。")
        }
        let previous = Set(Self.splitStreamHeads(status))
        let heads = Self.splitStreamHeads(receipt).filter { !previous.contains($0) }
        let historyPending = receipt["approved_selection_complete"] as? Bool == false
        if heads.isEmpty, receipt["uploaded_now"] as? Int == 0,
           receipt["status"] as? String == "nothing_to_upload" || receipt["approved_selection_complete"] is Bool {
            return FormSyUploadReceipt(status: historyPending ? "history_pending" : "nothing_to_upload", gitOID: nil)
        }
        guard receipt["git_uploaded"] as? Bool == true else {
            throw FormSyFailure.message("CLI 尚未确认本次 Git 发布。已有授权与排队数据仍可查验，请先刷新回执。")
        }
        guard let newest = heads.first else {
            throw FormSyFailure.message("CLI 尚未返回本次发布的新 Git 流回执。请先刷新回执。")
        }
        for head in heads {
            let remote = try? await Self.runChecked(git, ["ls-remote", target.remote, head.ref], cwd: data, timeout: 15)
            guard remote?.text.split(whereSeparator: \.isNewline).map(String.init).contains("\(head.oid)\t\(head.ref)") == true else {
                throw FormSyFailure.message("远端 Git 尚未核对到本次回执的提交。请先刷新回执，已有发布不会自动重复提交。")
            }
        }

        let result = try? await splitDocument(["upload-status"] + readArgs + ["--repo", data.path,
            "--scope-helper", helper.path, "--wait-server", "12s"], cwd: worktree, timeout: 20)
        let confirmations = (result?["server_confirmation"] as? JSON)?["results"] as? [JSON] ?? []
        let confirmed = heads.allSatisfy { head in confirmations.contains { item in
            item["status"] as? String == "ingested" && item["ref"] as? String == head.ref &&
                item["oid"] as? String == head.oid && item["expected_sequence"] as? Int == head.sequence
        } }
        let transferStatus = historyPending ? "history_pending" : confirmed ? "server_ingested" : "git_confirmed_server_pending"
        return FormSyUploadReceipt(status: transferStatus, gitOID: newest.oid)
    }

    private static let captureIdentityMismatch = "这条会话的采集账号与所选 Server 的 FormSy 登录不一致。记录仍保存在本机。可在设置中核对本机采集 Server，再用正确账号新建对话。"

    static func collectorsDiffer(_ captured: JSON, _ current: JSON) -> Bool {
        let keys = ["provider", "provider_instance", "id"]
        let previous = keys.compactMap { captured[$0] as? String }
        let verified = keys.compactMap { current[$0] as? String }
        return previous.count == keys.count && verified.count == keys.count && previous != verified
    }

    static func uploadTaskArguments(_ context: JSON, source: String, worktree: URL,
                                    repositoryIdentity: String, worktreeID: String) throws -> [String] {
        let target = context["target"] as? JSON ?? context
        guard context["source_session_id"] as? String == source,
              target["repository_identity"] as? String == repositoryIdentity,
              target["worktree_id"] as? String == worktreeID,
              let path = target["repository"] as? String, path.hasPrefix("/"),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == worktree.path,
              let scopeRevision = target["scope_context_revision"] as? Int, scopeRevision >= 0,
              let activeScopeRevision = context["scope_context_revision"] as? Int, activeScopeRevision >= 0 else {
            throw FormSyFailure.message("任务上下文与当前会话或工作树不匹配。请在 Codex 打开所选工作树后重试。")
        }
        let requiredRevision = max(scopeRevision, activeScopeRevision)
        if requiredRevision == 0, context["active_task_id"] is NSNull { return [] }
        let active = context["active_task_id"] is NSNull ? "none" : context["active_task_id"] as? String
        // Upload selects a repository scope, while the CAS follows the whole session.
        guard let revision = context["context_revision"] as? Int, revision >= requiredRevision,
              let active, active == "none" || UUID(uuidString: active) != nil else {
            throw FormSyFailure.message("无法核验当前任务上下文。请刷新后重试。")
        }
        return ["--expected-context-revision", String(revision), "--expected-task", active]
    }

    private func splitLocalDocument(_ args: [String], cwd: URL) async throws -> JSON {
        for _ in 0..<12 {
            do { return try await splitDocument(args, cwd: cwd) }
            catch FormSyFailure.message("state_busy_or_missing") { try await Task.sleep(for: .milliseconds(350)) }
        }
        return try await splitDocument(args, cwd: cwd)
    }

    private func checkSplitHistory(_ ids: [String], worktree: URL, sessionID: String) async throws {
        let dialogue = Set(["user_message", "assistant_message", "delegated_message"])
        var missing = Set(ids)
        var after = 0
        while !missing.isEmpty {
            try Task.checkCancellation()
            let page = try await historyCandidates(worktree: worktree, sessionID: sessionID, after: after)
            for item in page.activities where dialogue.contains(item.kind) { missing.remove(item.id) }
            if missing.isEmpty { return }
            guard let next = page.nextAfter, next > after else {
                throw FormSyFailure.message("有活动不再属于这条会话可补传的历史消息，请刷新选择。")
            }
            after = next
        }
    }

    private func splitDocument(_ arguments: [String], cwd: URL? = nil, timeout: TimeInterval = 40) async throws -> JSON {
        try Self.document((try await call(arguments, cwd: cwd, timeout: timeout)).stdout)
    }

    private static func splitDigest(_ value: String) -> Bool {
        value.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil
    }

    private static func splitSHA(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func gitHubRepositoryAccess(_ repository: String) async throws -> (visibility: String, canPush: Bool) {
        guard gitHubRepository("https://github.com/\(repository)") == repository,
              let url = URL(string: "https://api.github.com/repos/\(repository)"), let git = CommandRunner.locate("git") else {
            throw FormSyFailure.message("需要 Git 才能核验 Trace 仓库。")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let credential = try? splitGitHubCredential(git: git, repository: repository) {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request, delegate: FormSyGitHubMetadataRequest())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              let metadata = try? document(data),
              (metadata["full_name"] as? String)?.caseInsensitiveCompare(repository) == .orderedSame,
              let visibility = metadata["visibility"] as? String, ["private", "public", "internal"].contains(visibility) else {
            throw FormSyFailure.message("GitHub 尚未核验 Trace 仓库。请检查系统 Git 登录和仓库权限。")
        }
        return (visibility, (metadata["permissions"] as? JSON)?["push"] as? Bool == true)
    }

    private static func splitGitHubCredential(git: URL, repository: String) throws -> String {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = git
        process.arguments = ["credential", "fill"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_TRACE") && $0.key != "GIT_CURL_VERBOSE" }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        process.environment = environment
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data("protocol=https\nhost=github.com\npath=\(repository).git\n\n".utf8))
        try input.fileHandleForWriting.close()
        let limit = ProcessInfo.processInfo.systemUptime + 8
        while process.isRunning, ProcessInfo.processInfo.systemUptime < limit { Thread.sleep(forTimeInterval: 0.025) }
        if process.isRunning {
            process.terminate()
            let grace = ProcessInfo.processInfo.systemUptime + 0.25
            while process.isRunning, ProcessInfo.processInfo.systemUptime < grace { Thread.sleep(forTimeInterval: 0.025) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw FormSyFailure.message("GitHub 登录检查超时，请先在系统 Git 中确认登录。")
        }
        guard process.terminationStatus == 0,
              let data = try output.fileHandleForReading.readToEnd(), data.count <= 8_192,
              let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("password=") }) else {
            throw FormSyFailure.message("请在系统 Git 中登录可写入该私有 Trace 仓库的 GitHub 账号。")
        }
        let token = String(line.dropFirst("password=".count))
        guard !token.isEmpty, token.count <= 1_024, !token.contains(where: \.isWhitespace) else {
            throw FormSyFailure.message("系统 Git 的 GitHub 登录凭据无法使用。")
        }
        return token
    }

    private static func splitStreamHeads(_ result: JSON) -> [FormSyStreamHead] {
        func head(_ ref: String?, _ oid: String?, _ sequence: Int?) -> FormSyStreamHead? {
            let prefix = "refs/formsy/streams/"
            guard let ref, ref.hasPrefix(prefix), identifier(String(ref.dropFirst(prefix.count))),
                  let oid, gitObjectID(oid), let sequence, sequence > 0 else { return nil }
            return FormSyStreamHead(ref: ref, oid: oid, sequence: sequence)
        }
        let main = head(result["stream_ref"] as? String, result["stream_oid"] as? String, result["stream_sequence"] as? Int)
        let others = (result["confirmed_receipts"] as? [JSON] ?? []).compactMap { row in
            let ref = row["reference"] as? JSON
            return head(ref?["ref"] as? String, ref?["oid"] as? String, row["stream_sequence"] as? Int)
        }
        var seen = Set<FormSyStreamHead>()
        return ([main].compactMap { $0 } + others).filter { seen.insert($0).inserted }
    }

    static func splitDataCheckout(remote: String, directory: URL, git: URL) async throws -> URL {
        guard let repository = gitHubRepository(remote), let name = repository.split(separator: "/").last,
              name != ".", name != ".." else { throw FormSyFailure.message("Trace 仓库路径无效。") }
        let key = splitSHA(repository.lowercased())
        let checkout = directory.appendingPathComponent("\(name.lowercased())-\(key)", isDirectory: true)
        let legacy = directory.appendingPathComponent(String(name), isDirectory: true)
        let files = FileManager.default
        if !files.fileExists(atPath: checkout.path) {
            // Older builds may have frozen, unpushed Git objects in the original checkout.
            if files.fileExists(atPath: legacy.path), let existing = try? await verifiedCheckout(legacy, remote: remote, git: git) {
                return existing
            }
            _ = try await runChecked(git, ["-c", "core.hooksPath=/dev/null", "clone", "--no-checkout", "--origin", "origin",
                                            "--", remote, checkout.path], timeout: 70)
        }
        return try await verifiedCheckout(checkout, remote: remote, git: git)
    }

    private static func verifiedCheckout(_ checkout: URL, remote: String, git: URL) async throws -> URL {
        let info = try checkout.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else {
            throw FormSyFailure.message("Trace 本地 checkout 已改变。")
        }
        let root = try await runChecked(git, ["rev-parse", "--show-toplevel"], cwd: checkout).text.trimmingCharacters(in: .newlines)
        let destinations = try await runChecked(git, ["remote", "get-url", "--push", "--all", "origin"], cwd: checkout)
        let canonical = checkout.resolvingSymlinksInPath().standardizedFileURL
        guard root.hasPrefix("/"), URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path == canonical.path,
              destinations.text.split(whereSeparator: \.isNewline).map(String.init) == [remote] else {
            throw FormSyFailure.message("Trace checkout 的 Git 根或推送地址与已确认目标不一致。")
        }
        return canonical
    }
}
