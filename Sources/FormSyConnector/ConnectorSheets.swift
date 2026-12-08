import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct SettingsSheet: View {
    let model: ConnectorModel
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var server = ""
    @ConnectorState private var web = ""
    @ConnectorState private var traceConnection = ""
    @ConnectorState private var updateStatus = DailyUpdates.status
    @ConnectorState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("连接与更新设置").font(.title2.weight(.semibold))
            Form {
                TextField("FormSy Server", text: $server, prompt: Text("沿用 CLI 默认 Server"))
                TextField("FormSy Web", text: $web, prompt: Text("与 Server 同域"))
                TextField("私有 Trace 连接 ID", text: $traceConnection, prompt: Text("可从正式项目的连接页面复制"))
                LabeledContent("已选工作树", value: model.worktree?.name ?? "未选择")
                LabeledContent("每日自动更新", value: updateStatus)
                if let previous = ConnectorSettings.defaults.object(forKey: "lastDailyUpdate") as? Date {
                    LabeledContent("上次自动检查", value: previous.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Text("后台更新按本机时间 08:00 检查 FormSy CLI 和 SOP 上游版本，有更新时安装到本机并更新所选工作树的 Codex 集成。")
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
                        .disabled(model.worktree == nil)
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
            traceConnection = model.settings.traceConnectionID
            updateStatus = DailyUpdates.status
        }
    }

    private func saveOrigins() -> Bool {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let web = web.trimmingCharacters(in: .whitespacesAndNewlines)
        let trace = traceConnection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [server, web].allSatisfy({ $0.isEmpty || ConnectorSettings.origin($0) != nil }) else {
            error = "请填写 HTTPS 站点地址，或填写 http://127.0.0.1:端口 进行本地测试。"
            return false
        }
        guard trace.isEmpty || FormSyService.identifier(trace) else {
            error = "请输入 FormSy 项目连接页面显示的连接 ID。"
            return false
        }
        if model.settings.server != server { model.account = nil }
        model.settings.server = server
        model.settings.web = web
        model.settings.traceConnectionID = trace
        model.settings.save()
        error = nil
        return true
    }

    private func toggleUpdates(_ enabled: Bool) {
        guard saveOrigins() else { return }
        do { try DailyUpdates.setEnabled(enabled) }
        catch { self.error = error.localizedDescription }
        updateStatus = DailyUpdates.status
        model.updateStatus = updateStatus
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
                    Button("把 SOP 安装到 Codex") { Task { await model.setup() } }
                }
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }
                if FormSyService.cli == nil || model.componentUpdateAvailable {
                    Button(FormSyService.cli == nil ? "安装 CLI 与 SOP" : "更新 CLI 与 SOP") {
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
    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var activities: [FormSyActivity] = []
    @ConnectorState private var selected = Set<String>()
    @ConnectorState private var target: FormSyUploadTarget?
    @ConnectorState private var splitTarget: FormSySplitTarget?
    @ConnectorState private var nextAfter: Int?
    @ConnectorState private var allowFuture = false
    @ConnectorState private var loading = true
    @ConnectorState private var issue: String?

    private var firstApproval: Bool {
        if splitTarget != nil {
            return !["authorized_waiting_publication", "pending_git_upload", "git_confirmed"].contains(model.snapshot?.uploadState ?? "")
        }
        return model.snapshot?.uploadState == "awaiting_first_upload"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("上传已有采集").font(.title2.weight(.semibold))
            Text(model.session?.title ?? "未选择会话").font(.callout).foregroundStyle(.secondary)
            if let target {
                LabeledContent("Trace 目标", value: target.repositoryURL)
                LabeledContent("可见性", value: target.visibility)
            }
            if loading { HStack { ProgressView().controlSize(.small); Text("正在读取活动与连接") } }
            if let issue { Text(issue).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            if target == nil, let link = connectionsURL {
                Link("在 FormSy Web 查看项目连接", destination: link)
            }
            if !activities.isEmpty {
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
                            .disabled(!selected.contains(activity.id) && selected.count >= 100)
                        }
                    }.padding(5)
                }
                .frame(height: min(220, CGFloat(activities.count * 27 + 8)))
            } else if !loading && issue == nil {
                Text("这条会话当前没有可补传的历史活动。").foregroundStyle(.secondary)
            }
            if nextAfter != nil { Button("加载更多活动") { Task { await load(more: true) } }.disabled(loading) }
            if firstApproval, target != nil {
                Toggle("同时授权此会话后续新活动上传到同一目标", isOn: $allowFuture)
                    .help("当前 CLI 的首次上传授权同时适用于该会话的后续增量。")
            } else if splitTarget != nil {
                Text("同步也会处理此会话已有授权范围内的待传增量。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("已选 \(selected.count) 条").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("授权并上传所选") { Task { await upload() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(loading || target == nil || selected.isEmpty || (firstApproval && !allowFuture))
            }
        }
        .padding(22)
        .frame(width: 550)
        .task { await load() }
    }

    private var connectionsURL: URL? {
        guard let snapshot = model.snapshot, let id = snapshot.projectID,
              let origin = ConnectorSettings.origin(model.settings.web.isEmpty ? snapshot.serverOrigin ?? model.settings.server : model.settings.web) else { return nil }
        return origin.appendingPathComponent("projects").appendingPathComponent(id).appendingPathComponent("connections")
    }

    private func load(more: Bool = false) async {
        guard let tree = model.worktree, let chat = model.session else { return }
        loading = true
        issue = nil
        defer { loading = false }
        let service = model.settings.service
        do {
            let page = try await service.historyCandidates(worktree: tree.url, sessionID: chat.id, after: more ? nextAfter ?? 0 : 0)
            let known = Set(activities.map(\.id))
            let selectedConnection = model.settings.traceConnectionID
            activities += page.activities.filter {
                !known.contains($0.id) && (selectedConnection.isEmpty || ["user_message", "assistant_message", "delegated_message"].contains($0.kind))
            }
            nextAfter = page.nextAfter
            if !more {
                if selectedConnection.isEmpty {
                    target = try await service.uploadTarget(worktree: tree.url, sessionID: chat.id)
                } else {
                    let split = try await service.splitUploadTarget(worktree: tree.url, sessionID: chat.id, connectionID: selectedConnection)
                    splitTarget = split
                    target = split.target
                }
            }
        } catch { issue = error.localizedDescription }
    }

    private func upload() async {
        guard let tree = model.worktree, let chat = model.session, let target else { return }
        loading = true
        issue = nil
        defer { loading = false }
        do {
            let service = model.settings.service
            let result: FormSyUploadReceipt
            if let splitTarget {
                result = try await service.splitUpload(target: splitTarget, worktree: tree.url, sessionID: chat.id,
                                                       activityIDs: Array(selected), allowNewConsent: allowFuture)
            } else {
                result = try await service.uploadHistory(worktree: tree.url, sessionID: chat.id, activityIDs: Array(selected),
                                                         allowNewConsent: allowFuture, expectedTarget: target)
            }
            model.notice = result.gitOID.map { "Git 回执 · \($0)" } ?? "上传处理状态 · \(result.status)"
            model.stage = .git
            dismiss()
            await model.refresh(reloadSessions: false)
        } catch { issue = error.localizedDescription }
    }
}
