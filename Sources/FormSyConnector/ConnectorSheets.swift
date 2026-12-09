import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct CodexWorktreesSheet: View {
    let projects: [CodexWorktreeProject]
    let add: ([CodexWorktreeProject]) async -> Void

    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var opening = false
    @ConnectorState private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入 Codex 项目").font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(projects) { project in
                        Toggle(isOn: Binding(get: { selected.contains(project.id) }, set: { checked in
                            if checked { selected.insert(project.id) } else { selected.remove(project.id) }
                        })) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(project.name).font(.callout.weight(.semibold))
                                    Text(project.root.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text("\(project.worktrees.count) 棵工作树").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
            .frame(maxHeight: 360)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("加入选中的项目") {
                    Task {
                        opening = true
                        defer { opening = false }
                        await add(projects.filter { selected.contains($0.id) })
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 550)
        .disabled(opening)
        .interactiveDismissDisabled(opening)
    }
}

@MainActor
struct SettingsSheet: View {
    let model: ConnectorModel
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var server = ""
    @ConnectorState private var web = ""
    @ConnectorState private var updateStatus = DailyUpdates.status
    @ConnectorState private var error: String?
    @ConnectorState private var captureServer: String?
    @ConnectorState private var settingCaptureServer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("连接与更新设置").font(.title2.weight(.semibold))
            Form {
                TextField("FormSy Server", text: $server, prompt: Text("沿用 CLI 默认 Server"))
                TextField("FormSy Web", text: $web, prompt: Text("与 Server 同域"))
                if let captureServer { LabeledContent("本机新会话采集 Server", value: captureServer) }
                if let account = model.account, captureServer != account.serverOrigin,
                   ConnectorSettings.origin(server)?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == account.serverOrigin {
                    Button("用当前登录 Server 采集新会话") { Task { await setCaptureServer(account) } }
                        .disabled(settingCaptureServer)
                }
                LabeledContent("每日自动更新", value: updateStatus)
                if let previous = ConnectorSettings.defaults.object(forKey: "lastDailyUpdate") as? Date {
                    LabeledContent("上次自动检查", value: previous.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Text("每天 08:00 检查 FormSy CLI 和 SOP 上游版本，有更新时安装到本机。")
                .font(.callout).foregroundStyle(.secondary)
            if let latest = model.updateResult { Text(latest).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                if DailyUpdates.agent.status == .requiresApproval {
                    Button("打开后台运行设置") { SMAppService.openSystemSettingsLoginItems() }
                }
                if DailyUpdates.agent.status == .enabled || DailyUpdates.agent.status == .requiresApproval {
                    Button("停用每日更新") { toggleUpdates(false) }
                } else {
                    Button("启用每日更新") { toggleUpdates(true) }
                }
                Spacer()
                if FormSyService.cli != nil && model.account == nil {
                    Button("保存并登录") { if saveOrigins() { dismiss(); Task { await model.login() } } }
                }
                Button("取消", role: .cancel) { dismiss() }
                Button("保存") { if saveOrigins() { dismiss(); Task { await model.refresh() } } }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 530)
        .onAppear {
            server = model.settings.server
            web = model.settings.web
            updateStatus = DailyUpdates.status
        }
        .task { captureServer = await model.settings.service.defaultCaptureServer() }
    }

    private func setCaptureServer(_ account: FormSyAccount) async {
        settingCaptureServer = true
        defer { settingCaptureServer = false }
        do {
            try await model.settings.service.setDefaultCaptureServer(to: account)
            captureServer = await model.settings.service.defaultCaptureServer()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func saveOrigins() -> Bool {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let web = web.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [server, web].allSatisfy({ $0.isEmpty || ConnectorSettings.origin($0) != nil }) else {
            error = "请填写 HTTPS 站点地址，或填写 http://127.0.0.1:端口 进行本地测试。"
            return false
        }
        if model.settings.server != server { model.account = nil }
        model.settings.server = server
        model.settings.web = web
        model.settings.save()
        error = nil
        return true
    }

    private func toggleUpdates(_ enabled: Bool) {
        error = nil
        do { try DailyUpdates.setEnabled(enabled) }
        catch { self.error = error.localizedDescription }
        updateStatus = DailyUpdates.status
        model.updateStatus = updateStatus
    }
}

@MainActor
struct ProjectTraceSheet: View {
    let model: ConnectorModel
    let project: FormSyProjectScope
    let worktree: CodexWorktree

    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var connection = ""
    @ConnectorState private var saving = false
    @ConnectorState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("项目私有 Trace").font(.title2.weight(.semibold))
            Text(model.snapshot?.projectName ?? project.projectID).font(.callout).foregroundStyle(.secondary)
            TextField("私有 Trace 连接 ID", text: $connection, prompt: Text("从此项目的连接页面复制"))
            if let snapshot = model.snapshot,
               let origin = ConnectorSettings.origin(model.settings.web.isEmpty ? snapshot.serverOrigin ?? "" : model.settings.web) {
                Link("在 FormSy 查看项目连接", destination: origin.appendingPathComponent("projects")
                    .appendingPathComponent(project.projectID).appendingPathComponent("connections"))
            }
            Text("该选择由项目下的工作树共享。每次上传都会核对所选会话和工作树。")
                .font(.caption).foregroundStyle(.secondary)
            if let issue { Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button(connection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "清除选择" : "核验并保存") {
                    Task { await save() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 470)
        .disabled(saving)
        .onAppear { connection = model.traceConnectionID }
    }

    private func save() async {
        saving = true
        issue = nil
        defer { saving = false }
        do {
            let value = connection.trimmingCharacters(in: .whitespacesAndNewlines)
            try await model.setProjectTrace(value, for: project, worktree: worktree)
            dismiss()
            await model.refresh(reloadSessions: false)
        } catch {
            issue = error.localizedDescription
        }
    }
}

@MainActor
struct SetupSheet: View {
    let model: ConnectorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("组件状态").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Codex", value: model.codex.isInstalled ? "已安装" : "未找到")
                LabeledContent("FormSy CLI", value: model.snapshot?.cliVersion ?? (FormSyService.cli != nil ? "已找到" : "未安装"))
                LabeledContent("SOP", value: sopStatus)
                LabeledContent("自动更新", value: model.updateStatus)
            }
            .padding(11)
            .connectorCard()
            Text("CLI 与 SOP 来自 FormSyAI 上游仓库。首次安装需要能访问仓库，Codex 会根据自身设置提示确认 Hook 信任。")
                .font(.callout).foregroundStyle(.secondary)
            if !model.codex.isInstalled, let download = URL(string: "https://chatgpt.com/download/") {
                Link("下载 ChatGPT 桌面应用以使用 Codex", destination: download)
            }
            if let status = model.operation {
                HStack { ProgressView().controlSize(.small); Text(status) }.font(.callout)
            }
            if let result = model.updateResult { Text(result).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let problem = model.problem { Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("检查版本") { Task { await model.checkUpdates(force: true) } }
                if FormSyService.cli != nil, model.worktree != nil, model.snapshot?.sopReady == false {
                    Button("装配所选工作树") { Task { await model.setup() } }
                }
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }
                if FormSyService.cli == nil || model.componentInstallationNeeded || model.componentUpdateAvailable {
                    Button(model.componentUpdateAvailable ? "更新 CLI 与 SOP" : "安装 CLI 与 SOP") {
                        Task { await model.applyUpdates(true) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(model.operation != nil)
        }
        .padding(22)
        .frame(width: 570)
    }

    private var sopStatus: String {
        guard let version = model.snapshot?.sopVersion else { return "待安装" }
        return model.snapshot?.sopReady == true ? version : "待安装 · \(version)"
    }
}

@MainActor
struct ProjectSheet: View {
    let model: ConnectorModel
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var projects: [FormSyProject] = []
    @ConnectorState private var selected: String?
    @ConnectorState private var loading = true
    @ConnectorState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("绑定 FormSy 项目").font(.title2.weight(.semibold))
            Text(model.worktree?.url.path ?? "尚未选择工作树").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if loading {
                HStack { ProgressView().controlSize(.small); Text("正在按 Git 远端查找项目") }
            } else if let error {
                Text(error).foregroundStyle(.secondary)
                HStack {
                    Button("登录并重试") { Task { await model.login(); await load() } }
                    Button("重新检查") { Task { await load() } }
                }
            } else if projects.isEmpty {
                Text("当前账号没有与此 Git 仓库精确匹配的 FormSy 项目。")
                if let origin = ConnectorSettings.origin(model.settings.web.isEmpty ? model.snapshot?.serverOrigin ?? model.settings.server : model.settings.web) {
                    Link("在 FormSy Web 接入仓库", destination: origin.appendingPathComponent("projects/new"))
                }
            } else {
                Picker("项目", selection: $selected) {
                    ForEach(projects) { project in Text(project.name).tag(Optional(project.id)) }
                }
                Text("绑定后可在会话的上传步骤单独选择范围。").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("确认绑定") { Task { await bind() } }.keyboardShortcut(.defaultAction)
                    .disabled(loading || selected == nil)
            }
        }
        .padding(22)
        .frame(width: 495)
        .task {
            if let matches = model.snapshot?.matchingProjects {
                projects = matches
                selected = matches.first?.id
                loading = false
            } else {
                await load()
            }
        }
    }

    private func load() async {
        guard let tree = model.worktree else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            projects = try await model.settings.service.projects(worktree: tree.url)
            selected = projects.first?.id
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func bind() async {
        guard let tree = model.worktree, let selected else { return }
        loading = true
        defer { loading = false }
        do {
            try await model.settings.service.bind(worktree: tree.url, projectID: selected)
            model.notice = "FormSy 项目绑定成功。"
            dismiss()
            await model.refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

@MainActor
struct RenameSheet: View {
    let model: ConnectorModel
    let session: CodexSession
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var title = ""
    @ConnectorState private var error: String?
    @ConnectorState private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("修改 Codex 会话标题").font(.title2.weight(.semibold))
            TextField("新标题", text: $title).textFieldStyle(.roundedBorder)
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button(saving ? "保存中…" : "保存") { Task { await rename() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear { title = session.title }
    }

    private func rename() async {
        saving = true
        defer { saving = false }
        do {
            try await model.codex.rename(session, to: title)
            model.notice = "Codex 已保存会话标题。"
            dismiss()
            await model.refresh()
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
struct UploadSheet: View {
    let model: ConnectorModel
    let tree: CodexWorktree
    let chat: CodexSession
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var chooseActivities = false
    @ConnectorState private var activitiesLoaded = false
    @ConnectorState private var activities: [FormSyActivity] = []
    @ConnectorState private var selected = Set<String>()
    @ConnectorState private var target: FormSyUploadTarget?
    @ConnectorState private var splitTarget: FormSySplitTarget?
    @ConnectorState private var nextAfter: Int?
    @ConnectorState private var allowFuture = false
    @ConnectorState private var loadingMessage: String? = "正在核验会话与私有 Trace"
    @ConnectorState private var issue: String?

    private var loading: Bool { loadingMessage != nil }

    private var firstApproval: Bool {
        guard model.session?.id == chat.id, model.worktree?.id == tree.id else { return true }
        if splitTarget != nil {
            return !["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(model.snapshot?.uploadState ?? "")
        }
        return model.snapshot?.uploadState == "awaiting_first_upload"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("上传会话").font(.title2.weight(.semibold))
            Text(chat.title).font(.callout).foregroundStyle(.secondary)
            if let target {
                LabeledContent("Trace 目标", value: target.repositoryURL)
                LabeledContent("可见性", value: target.visibility)
            }
            if let loadingMessage { HStack { ProgressView().controlSize(.small); Text(loadingMessage) } }
            if let issue { Text(issue).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            if target == nil, let link = connectionsURL {
                Link("在 FormSy Web 查看项目连接", destination: link)
            }
            if target != nil {
                Toggle("逐条选择历史活动", isOn: $chooseActivities).disabled(loading)
                if !chooseActivities {
                    Text("默认上传本会话所有符合授权范围的活动、轮次和关联提交。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if chooseActivities && !activities.isEmpty {
                HStack {
                    Button(nextAfter == nil && activities.count <= 100 ? "全选" : "全选已加载") {
                        let remaining = activities.lazy.map(\.id).filter { !selected.contains($0) }
                        let additions = Array(remaining.prefix(max(0, 100 - selected.count)))
                        selected.formUnion(additions)
                    }
                    .disabled(loading || selected.count >= min(100, activities.count))
                    Button("清空选择") { selected.removeAll() }.disabled(loading || selected.isEmpty)
                    if activities.count > 100 || nextAfter != nil {
                        Text("逐条最多选 100 条。关闭逐条选择可上传全部。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(activities) { activity in
                            Toggle(isOn: Binding(get: { selected.contains(activity.id) }, set: { on in
                                if on { selected.insert(activity.id) } else { selected.remove(activity.id) }
                            })) {
                                HStack {
                                    Text("\(activity.sequence) · \(activity.kind)")
                                    Spacer()
                                    Text(activity.occurredAt ?? "").foregroundStyle(.secondary).font(.caption)
                                }
                            }
                            .disabled(loading || (!selected.contains(activity.id) && selected.count >= 100))
                        }
                    }.padding(5)
                }
                .frame(height: min(220, CGFloat(activities.count * 27 + 8)))
            } else if chooseActivities && activitiesLoaded && !loading && issue == nil {
                Text("这条会话当前没有可补传的历史活动。").foregroundStyle(.secondary)
            }
            if chooseActivities && nextAfter != nil { Button("加载更多活动") { Task { await loadActivities() } }.disabled(loading) }
            if firstApproval, target != nil {
                Toggle("同时授权此会话后续新活动上传到同一目标", isOn: $allowFuture)
                    .help("当前 CLI 的首次上传授权同时适用于该会话的后续增量。")
                    .disabled(loading)
            } else if splitTarget != nil {
                Text("同步也会处理此会话已有授权范围内的待传增量。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if chooseActivities { Text("已选 \(selected.count) 条").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                if firstApproval, target != nil {
                    Button("仅授权后续活动") { Task { await upload(.futureOnly) } }
                        .disabled(loading)
                        .help("为这条会话保存后续上传权限。这次不会发送活动。")
                } else if target != nil {
                    Button("同步已授权") { Task { await upload(.approvedOnly) } }
                        .disabled(loading)
                        .help("同步已经批准的记录和轮次。")
                }
                Button(chooseActivities ? "上传所选" : "上传全部") {
                    Task { await upload(chooseActivities ? .selected(Array(selected)) : .all) }
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading || target == nil || (chooseActivities && selected.isEmpty) || (firstApproval && !allowFuture))
            }
        }
        .padding(22)
        .frame(width: 550)
        .task { await loadTarget() }
        .onChange(of: chooseActivities) { _, manual in
            if manual && !activitiesLoaded { Task { await loadActivities() } }
        }
    }

    private var connectionsURL: URL? {
        guard let snapshot = model.snapshot, let id = snapshot.projectID,
              let origin = ConnectorSettings.origin(model.settings.web.isEmpty ? snapshot.serverOrigin ?? model.settings.server : model.settings.web) else { return nil }
        return origin.appendingPathComponent("projects").appendingPathComponent(id).appendingPathComponent("connections")
    }

    private func loadTarget() async {
        loadingMessage = "正在核验会话与私有 Trace"
        issue = nil
        defer { loadingMessage = nil }
        let service = model.settings.service
        let selectedConnection = model.traceConnectionID
        do {
            if selectedConnection.isEmpty {
                target = try await service.uploadTarget(worktree: tree.url, sessionID: chat.id)
            } else {
                let split = try await service.splitUploadTarget(worktree: tree.url, sessionID: chat.id, connectionID: selectedConnection)
                splitTarget = split
                target = split.target
            }
        } catch { issue = error.localizedDescription }
    }

    private func loadActivities() async {
        guard !loading else { return }
        loadingMessage = "正在读取可选的历史活动"
        issue = nil
        defer { loadingMessage = nil }
        do {
            let page = try await model.settings.service.historyCandidates(worktree: tree.url, sessionID: chat.id, after: nextAfter ?? 0)
            let known = Set(activities.map(\.id))
            activities += page.activities.filter {
                !known.contains($0.id) && (splitTarget == nil || ["user_message", "assistant_message", "delegated_message"].contains($0.kind))
            }
            nextAfter = page.nextAfter
            activitiesLoaded = true
        } catch { issue = error.localizedDescription }
    }

    private func upload(_ selection: FormSyUploadSelection) async {
        guard !loading, let target else { return }
        loadingMessage = selection.isFutureOnly ? "正在保存后续活动授权" : "正在处理会话上传"
        issue = nil
        defer { loadingMessage = nil }
        do {
            let service = model.settings.service
            let result: FormSyUploadReceipt
            let allowNewConsent = selection.isFutureOnly || (!selection.isApprovedOnly && allowFuture)
            if let splitTarget {
                result = try await service.splitUpload(target: splitTarget, worktree: tree.url, sessionID: chat.id,
                                                       selection: selection, allowNewConsent: allowNewConsent)
            } else {
                result = try await service.uploadHistory(worktree: tree.url, sessionID: chat.id, selection: selection,
                                                         allowNewConsent: allowNewConsent, expectedTarget: target)
            }
            switch result.status {
            case "future_authorized": model.notice = "已保存此会话的后续活动授权。等待可上传内容。"
            case "nothing_to_upload": model.notice = "此会话暂无新的可上传内容。"
            case "history_pending":
                model.notice = result.gitOID.map { "Git 回执 · \($0) · 仍有已授权内容待上传" } ?? "仍有已授权内容待上传。"
            case "git_confirmed_server_pending":
                model.notice = result.gitOID.map { "Git 回执 · \($0) · 等待 Server 入库" } ?? "正在等待 Server 入库。"
            default:
                model.notice = result.gitOID.map { "Git 回执 · \($0)" } ?? "上传处理状态 · \(result.status)"
            }
            model.stage = selection.isFutureOnly ? .approval : .git
            dismiss()
            await model.refresh(reloadSessions: false)
        } catch { issue = error.localizedDescription }
    }
}
