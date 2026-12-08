import AppKit
import Foundation
import Observation

enum LinkStage: Int, CaseIterable, Identifiable {
    case capture, project, approval, git, server, web

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .capture: "Codex → 本机"
        case .project: "工作树 → 项目"
        case .approval: "会话 → 上传授权"
        case .git: "CLI → GitHub"
        case .server: "GitHub → Server"
        case .web: "Server → Web"
        }
    }

    var shortTitle: String {
        switch self {
        case .capture: "本机"
        case .project: "项目"
        case .approval: "授权"
        case .git: "GitHub"
        case .server: "Server"
        case .web: "Web"
        }
    }

    var symbol: String {
        switch self {
        case .capture: "command"
        case .project: "arrow.triangle.branch"
        case .approval: "lock.shield"
        case .git: "arrow.up.to.line"
        case .server: "externaldrive.connected.to.line.below"
        case .web: "macwindow"
        }
    }
}

enum LinkTone { case good, warning, neutral }

struct LinkStatus {
    let label: String
    let detail: String
    let tone: LinkTone
}

@MainActor @Observable
final class ConnectorModel {
    var settings = ConnectorSettings()
    var worktrees: [CodexWorktree] = []
    var worktree: CodexWorktree?
    var loadingWorkspace = false
    var sessions: [CodexSession] = []
    var session: CodexSession?
    var snapshot: FormSyDiagnostics?
    var account: FormSyAccount?
    var stage: LinkStage = .project
    var operation: String?
    var notice: String?
    var problem: String?
    var sessionsProblem: String?
    var lastRead: Date?
    var checkingLinks = false
    var updateStatus = DailyUpdates.status
    var updateResult = ConnectorSettings.defaults.string(forKey: "lastDailyResult")
    var componentUpdateAvailable = false
    var applicationUpdate: AppUpdate?
    private var checkingUpdates = false
    private var lastUpdateCheck: Date?

    let codex = CodexService()
    private var selectionRevision = UUID()

    init(arguments: [String]) {
        settings.applyArguments(arguments)
        settings.save()
    }

    func chooseRepository() async {
        let panel = NSOpenPanel()
        panel.title = "选择 Git 仓库或工作树"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        if let worktree { panel.directoryURL = worktree.url }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let candidates = try await codex.worktrees(in: url)
            guard !candidates.isEmpty else { throw ConnectorError.message("没有找到可用的 Git 工作树。") }
            settings.repositoryPath = url.path
            worktrees = candidates
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
            await selectWorktree(candidates.first { $0.url.path == canonical } ?? candidates[0])
        } catch { problem = error.localizedDescription }
    }

    func loadWorkspace() async {
        guard !settings.repositoryPath.isEmpty else { return }
        loadingWorkspace = true
        defer { loadingWorkspace = false }
        do {
            let location = URL(fileURLWithPath: settings.repositoryPath, isDirectory: true)
            let candidates = try await codex.worktrees(in: location)
            worktrees = candidates
            if let selected = candidates.first(where: { $0.url.path == settings.worktreePath }) ?? candidates.first {
                await selectWorktree(selected)
            }
        } catch is CancellationError {
        } catch { problem = error.localizedDescription }
    }

    func selectWorktree(_ selected: CodexWorktree) async {
        worktree = selected
        settings.worktreePath = selected.url.path
        settings.save()
        sessions = []
        session = nil
        snapshot = nil
        await refresh()
    }

    func selectSession(_ selected: CodexSession) async {
        session = selected
        snapshot = nil
        await refresh(reloadSessions: false)
    }

    func refresh(reloadSessions: Bool = true) async {
        updateStatus = DailyUpdates.status
        updateResult = ConnectorSettings.defaults.string(forKey: "lastDailyResult") ?? updateResult
        guard let worktree else { return }
        let revision = UUID()
        selectionRevision = revision
        checkingLinks = true
        defer {
            if selectionRevision == revision { checkingLinks = false }
        }
        let currentSettings = settings
        let initial = snapshot == nil
        if reloadSessions {
            do {
                let available = try await codex.sessions(in: worktree.url)
                guard selectionRevision == revision else { return }
                let existingID = session?.id
                sessions = available
                session = available.first { $0.id == existingID } ?? available.first
                if session?.id != existingID { snapshot = nil }
                sessionsProblem = nil
            } catch {
                guard selectionRevision == revision else { return }
                sessionsProblem = error.localizedDescription
            }
        }
        let service = currentSettings.service
        let sessionID = session?.id
        let connectionID = currentSettings.traceConnectionID.isEmpty ? nil : currentSettings.traceConnectionID
        var diagnostics = await service.diagnose(worktree: worktree.url, sessionID: sessionID, connectionID: connectionID)
        guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
        if let sessionID, diagnostics.projectVerified, diagnostics.captureEnabled == true,
           diagnostics.sessionBindingState == "awaiting_binding" {
            if let previous = snapshot, previous.sessionBindingState == "awaiting_binding", !reloadSessions,
               let problem = previous.sessionBindingProblem {
                diagnostics.sessionBindingProblem = problem
            } else {
                do {
                    try await service.bindSession(worktree: worktree.url, sessionID: sessionID)
                    diagnostics = await service.diagnose(worktree: worktree.url, sessionID: sessionID, connectionID: connectionID)
                } catch {
                    diagnostics.sessionBindingProblem = error.localizedDescription
                }
                guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            }
        }
        if let receipt = diagnostics.gitReceipt, let previous = snapshot, previous.gitReceipt == receipt,
           previous.serverIngested == "ingested" {
            diagnostics.serverIngested = previous.serverIngested
        }
        showDiagnostics(diagnostics, focusFirst: initial)
        if let receipt = diagnostics.gitReceipt, diagnostics.serverIngested != "ingested" {
            diagnostics.serverIngested = await service.checkServer(receipt)
            guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            showDiagnostics(diagnostics)
        }
        if let receipt = diagnostics.gitReceipt, diagnostics.serverIngested == "ingested",
           let origin = ConnectorSettings.origin(currentSettings.web.isEmpty ? receipt.origin : currentSettings.web) {
            diagnostics.webState = await service.checkWeb(origin: origin, receipt: receipt)
            guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            showDiagnostics(diagnostics)
        }
        lastRead = .now
    }

    func refreshPendingLinks() async {
        guard !checkingLinks, operation == nil, let snapshot else { return }
        let waitingForCapture = snapshot.captureEnabled == true && snapshot.workerState == "running"
            && snapshot.sessionBindingProblem == nil && (snapshot.activities ?? 0) == 0
        let waitingForGit = !snapshot.gitConfirmed && Self.uploadAuthorized(snapshot.uploadState)
        let waitingForServer = snapshot.gitReceipt != nil && snapshot.serverIngested == "pending"
        guard waitingForCapture || waitingForGit || waitingForServer else { return }
        await refresh(reloadSessions: session == nil)
    }

    private func showDiagnostics(_ diagnostics: FormSyDiagnostics, focusFirst: Bool = false) {
        let prior = link(stage).tone
        snapshot = diagnostics
        if focusFirst || (prior != .good && link(stage).tone == .good) {
            stage = LinkStage.allCases.first { link($0).tone != .good } ?? .web
        }
    }

    private static func uploadAuthorized(_ state: String) -> Bool {
        ["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(state)
    }

    func perform(_ label: String, refreshAfter: Bool = true, action: () async throws -> String) async {
        guard operation == nil else { return }
        operation = label
        notice = nil
        defer { operation = nil }
        do {
            notice = try await action()
            if refreshAfter { await refresh() }
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }

    func login() async {
        let service = settings.service
        await perform("正在等待浏览器授权") {
            try await service.login()
            await refreshAccount()
            return "FormSy 登录已通过核验。"
        }
    }

    func refreshAccount() async {
        let current = settings.server
        let verified = await settings.service.account()
        if current == settings.server { account = verified }
    }

    func setup() async {
        guard let worktree else { return }
        let service = settings.service
        await perform("正在把 SOP 安装到 Codex") {
            try await service.setup(worktree: worktree.url)
            return "Codex 安装命令已完成。刷新后可查看 SOP 和 Hook 的状态。"
        }
    }

    func applyUpdates(_ apply: Bool) async {
        let selectedSettings = settings
        await perform(apply ? "正在安装或更新 CLI 和 SOP" : "正在比较上游版本", refreshAfter: apply) {
            let result = try await DailyUpdates.run(settings: selectedSettings, apply: apply)
            componentUpdateAvailable = result.updateAvailable
            updateResult = result.summary
            ConnectorSettings.defaults.set(result.summary, forKey: "lastDailyResult")
            return result.summary
        }
    }

    func checkUpdates(force: Bool = false) async {
        guard !checkingUpdates else { return }
        if !force, let lastUpdateCheck, Date().timeIntervalSince(lastUpdateCheck) < 15 * 60 { return }
        checkingUpdates = true
        defer { checkingUpdates = false; lastUpdateCheck = .now }
        async let app = try? AppUpdateService().availableUpdate()
        async let components = try? DailyUpdates.run(settings: settings, apply: false)
        if let result = await components {
            componentUpdateAvailable = result.updateAvailable
            updateResult = result.summary
        }
        applicationUpdate = await app
    }

    func updateApplication() async {
        guard let update = applicationUpdate else { return }
        await perform("正在下载并核验 Connector \(update.version)", refreshAfter: false) {
            let installation = try await AppUpdateService().install(update)
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                _ = try await NSWorkspace.shared.openApplication(at: installation.applicationURL, configuration: configuration)
            } catch {
                try installation.rollback()
                throw error
            }
            try? installation.finish()
            NSApp.terminate(nil)
            return "Connector \(update.version) 已更新。"
        }
    }

    func setCapture(_ enabled: Bool) async {
        guard let worktree else { return }
        let service = settings.service
        await perform(enabled ? "正在开启本机全局采集" : "正在暂停本机全局采集") {
            try await service.setCapture(enabled, worktree: worktree.url)
            return enabled ? "已提交全局采集启用设置。" : "已暂停本机的全局采集。"
        }
    }

    func openNewChat() {
        guard let worktree, let url = codex.newChatURL(in: worktree.url) else { return }
        if NSWorkspace.shared.open(url) {
            notice = "已在 Codex 打开工作树。发送第一条消息后，这里会自动检查采集和绑定状态。"
        } else { problem = "系统无法打开 Codex。请先安装 ChatGPT 桌面应用并打开 Codex。" }
    }

    func open(_ selected: CodexSession) {
        if let url = codex.chatURL(for: selected), !NSWorkspace.shared.open(url) {
            problem = "系统无法打开 Codex 会话。"
        }
    }

    func rename(_ selected: CodexSession, title: String) async {
        await perform("正在更新 Codex 会话标题") {
            try await codex.rename(selected, to: title)
            return "Codex 已保存会话标题。"
        }
    }

    var webSessionURL: URL? {
        guard let snapshot, snapshot.serverIngested == "ingested", let projectID = snapshot.projectID,
              let sessionID = snapshot.formsySessionID, let connectionID = snapshot.connectionID,
              let origin = ConnectorSettings.origin(settings.web.isEmpty ? snapshot.serverOrigin ?? settings.server : settings.web) else { return nil }
        let path = origin.appendingPathComponent("projects").appendingPathComponent(projectID)
            .appendingPathComponent("sessions").appendingPathComponent(sessionID)
        var link = URLComponents(url: path, resolvingAgainstBaseURL: false)
        link?.queryItems = [.init(name: "source", value: "native"), .init(name: "connection", value: connectionID)]
        return link?.url
    }

    private var webEvidenceKey: String? {
        guard let snapshot, let link = webSessionURL, let oid = snapshot.gitOID else { return nil }
        return "web:\(link.absoluteString)#\(oid)"
    }

    var webVerified: Bool {
        webEvidenceKey.map { ConnectorSettings.defaults.bool(forKey: $0) } == true || snapshot?.webState == .verified
    }

    func link(_ item: LinkStage) -> LinkStatus {
        guard let data = snapshot else {
            return LinkStatus(label: "待检查", detail: "选择工作树后读取实际状态", tone: .neutral)
        }
        switch item {
        case .capture:
            if data.cliVersion == nil { return .init(label: "缺少 CLI", detail: "安装 CLI 后检查本机采集", tone: .warning) }
            if let count = data.activities, count > 0 {
                return .init(label: "已有采集", detail: "这条会话的 \(count) 条活动已保存在本机", tone: .good)
            }
            if data.captureEnabled == false { return .init(label: "已暂停", detail: "恢复采集后会自动检查新活动", tone: .warning) }
            return .init(label: data.workerState == "running" ? "等候活动" : "待核验", detail: "本机监听状态 · \(data.workerState)", tone: .warning)
        case .project:
            if let project = data.projectName ?? data.projectID {
                if data.projectVerified && data.sessionBound { return .init(label: "已关联", detail: project, tone: .good) }
                if !data.projectVerified { return .init(label: "待验证项目", detail: project, tone: .warning) }
                return .init(label: data.sessionBindingProblem == nil ? "等候会话绑定" : "绑定需处理", detail: project, tone: .warning)
            }
            if data.authState == "not_authenticated" {
                return .init(label: "待登录", detail: "登录 FormSy 后自动查找匹配项目", tone: .warning)
            }
            if let candidates = data.matchingProjects {
                return .init(label: candidates.isEmpty ? "待接入" : "待确认项目",
                             detail: candidates.isEmpty ? "未找到匹配当前 Git 仓库的项目" : "已找到 \(candidates.count) 个匹配项目", tone: .warning)
            }
            return .init(label: "待绑定", detail: "选择匹配当前 Git 仓库的 FormSy 项目", tone: .warning)
        case .approval:
            guard data.sessionBound, data.projectID != nil else {
                return .init(label: "等待关联", detail: "会话与项目关联后检查授权", tone: .neutral)
            }
            let confirmed = data.gitConfirmed || Self.uploadAuthorized(data.uploadState)
            return .init(label: confirmed ? "已有授权" : "待授权", detail: confirmed ? "此会话已有上传范围或 Git 回执" : "可按范围选择已采集的活动", tone: confirmed ? .good : .neutral)
        case .git:
            return .init(label: data.gitConfirmed ? "Git 已确认" : "待 Git 回执", detail: data.gitOID ?? "等待对应 Git 流的远端提交", tone: data.gitConfirmed ? .good : .neutral)
        case .server:
            switch data.serverIngested {
            case "ingested": return .init(label: "已入库", detail: "Server 已确认本次 Git 提交", tone: .good)
            case "pending": return .init(label: "等待入库", detail: "已查询 Server，将自动重查本次提交", tone: .neutral)
            case "unavailable": return .init(label: "暂无法核验", detail: "未能读取 Server 回执，请检查登录或网络", tone: .warning)
            case "mismatch": return .init(label: "回执不一致", detail: "Server 回执与当前会话或 Git 提交不匹配", tone: .warning)
            default:
                return .init(label: data.gitReceipt != nil && checkingLinks ? "检查中" : data.gitConfirmed ? "缺少核验信息" : "等待 Git 回执",
                             detail: "取得完整 Git 回执后自动检查入库", tone: .neutral)
            }
        case .web:
            guard data.serverIngested == "ingested" else {
                return .init(label: "等待入库", detail: "Server 确认后自动检查 Web 会话", tone: .neutral)
            }
            if webVerified { return .init(label: "已核验", detail: "已核验本次提交的 Web 会话", tone: .good) }
            switch data.webState {
            case .loginRequired: return .init(label: "需网页登录", detail: "Web 接口可用，请用有项目权限的账号打开会话", tone: .warning)
            case .unavailable: return .init(label: "Web 待核验", detail: "应用尚无法确认 Web 中的会话内容", tone: .warning)
            default: return .init(label: "检查中", detail: "正在检查同一会话的 Web 可见性", tone: .neutral)
            }
        }
    }
}
