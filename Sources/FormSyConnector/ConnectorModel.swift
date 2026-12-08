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

    func refresh(reloadSessions: Bool = true, checkServer: Bool = false) async {
        updateStatus = DailyUpdates.status
        updateResult = ConnectorSettings.defaults.string(forKey: "lastDailyResult") ?? updateResult
        guard let worktree else { return }
        let revision = UUID()
        selectionRevision = revision
        if reloadSessions {
            do {
                let available = try await codex.sessions(in: worktree.url)
                guard selectionRevision == revision else { return }
                let existingID = session?.id
                sessions = available
                session = available.first { $0.id == existingID } ?? available.first
                sessionsProblem = nil
            } catch {
                guard selectionRevision == revision else { return }
                sessionsProblem = error.localizedDescription
            }
        }
        var diagnostics = await settings.service.diagnose(worktree: worktree.url, sessionID: session?.id, checkServer: checkServer)
        guard selectionRevision == revision else { return }
        if !checkServer, let previous = snapshot, previous.serverIngested == "ingested",
           let publishedAt = previous.gitConfirmedAt, publishedAt == diagnostics.gitConfirmedAt,
           let source = previous.formsySessionID, source == diagnostics.formsySessionID,
           previous.projectID == diagnostics.projectID, previous.serverOrigin == diagnostics.serverOrigin,
           diagnostics.connectionID == nil || diagnostics.connectionID == previous.connectionID {
            diagnostics.serverIngested = previous.serverIngested
            diagnostics.connectionID = previous.connectionID
            diagnostics.gitOID = previous.gitOID
        }
        snapshot = diagnostics
        lastRead = .now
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
            notice = "已在 Codex 打开工作树。发送第一条消息后，回到这里刷新会话与采集状态。"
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
        webEvidenceKey.map { ConnectorSettings.defaults.bool(forKey: $0) } == true || snapshot?.webVerified == true
    }

    func confirmWeb() {
        guard let key = webEvidenceKey else { return }
        ConnectorSettings.defaults.set(true, forKey: key)
        notice = "已记录你对本次 Git 提交的 Web 显示核验。"
    }

    func link(_ item: LinkStage) -> LinkStatus {
        guard let data = snapshot else {
            return LinkStatus(label: "待检查", detail: "选择工作树后读取实际状态", tone: .neutral)
        }
        switch item {
        case .capture:
            if data.cliVersion == nil { return .init(label: "缺少 CLI", detail: "安装 CLI 后检查本机采集", tone: .warning) }
            if data.captureEnabled == false { return .init(label: "已暂停", detail: "本机已保存 \(data.activities ?? 0) 条活动", tone: .neutral) }
            if data.workerState == "running", let count = data.activities, count > 0 {
                return .init(label: "已有采集", detail: "这条会话的 \(count) 条活动已保存在本机", tone: .good)
            }
            return .init(label: data.workerState == "running" ? "等候活动" : "待核验", detail: "本机监听状态 · \(data.workerState)", tone: .warning)
        case .project:
            if let project = data.projectName ?? data.projectID {
                if data.sessionBound { return .init(label: "已关联", detail: project, tone: .good) }
                return .init(label: "等候会话绑定", detail: project, tone: .warning)
            }
            return .init(label: "待绑定", detail: "选择匹配当前 Git 仓库的 FormSy 项目", tone: .warning)
        case .approval:
            let confirmed = data.gitConfirmed || ["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(data.uploadState)
            return .init(label: confirmed ? "已有授权" : "待授权", detail: confirmed ? "此会话已有上传范围或 Git 回执" : "可按范围选择已采集的活动", tone: confirmed ? .good : .neutral)
        case .git:
            return .init(label: data.gitConfirmed ? "Git 已确认" : "待 Git 回执", detail: data.gitOID ?? "等待对应 Git 流的远端提交", tone: data.gitConfirmed ? .good : .neutral)
        case .server:
            let ingested = data.serverIngested == "ingested"
            return .init(label: ingested ? "已入库" : data.gitConfirmed ? "待入库核验" : "等待 Git 回执", detail: "核对同一项目、连接、会话和 Git 提交", tone: ingested ? .good : .neutral)
        case .web:
            return .init(label: webVerified ? "已核验" : "待 Web 核验", detail: "打开同一 Web 会话并核对最新活动", tone: webVerified ? .good : .neutral)
        }
    }
}
