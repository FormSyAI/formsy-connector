import AppKit
import SwiftUI

// Use the SwiftUI property wrapper on CLT builds that lack the SwiftUI State macro plugin.
typealias ConnectorState<Value> = SwiftUI.State<Value>

@main
enum ConnectorEntry {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--scheduled-trace-sync") {
            Task {
                await PrivateTraceSync.runScheduled()
                exit(EXIT_SUCCESS)
            }
            dispatchMain()
        }
        if CommandLine.arguments.contains("--scheduled-update") {
            Task {
                await DailyUpdates.scheduled()
                exit(EXIT_SUCCESS)
            }
            dispatchMain()
        }
        ConnectorApp.main()
    }
}

@MainActor
struct ConnectorApp: App {
    @ConnectorState private var model = ConnectorModel(arguments: CommandLine.arguments)

    var body: some Scene {
        WindowGroup("FormSy Connector", id: "connector") {
            ConnectorView(model: model)
                .frame(minWidth: 910, minHeight: 640)
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开 Git 仓库…") { Task { await model.chooseRepository() } }
                    .keyboardShortcut("o")
            }
        }
    }
}

enum ConnectorSheet: Identifiable {
    case settings, setup, project, rename(CodexSession)
    case upload(CodexWorktree, CodexSession)
    case projectTrace(FormSyProjectScope, CodexWorktree)
    case codexWorktrees([CodexWorktreeProject])
    case newWorktree(CodexWorktree)

    var id: String {
        switch self {
        case .settings: "settings"
        case .setup: "setup"
        case .project: "project"
        case .projectTrace(let project, _): "project-trace:\(project.tracePreferenceKey)"
        case .upload(let worktree, let chat): "upload:\(worktree.id):\(chat.id)"
        case .rename(let session): "rename:\(session.id)"
        case .codexWorktrees: "codex-worktrees"
        case .newWorktree(let tree): "create-worktree:\(tree.id)"
        }
    }
}

private enum ConnectorAppearance: String {
    case system, light, dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension LinkTone {
    func color(in scheme: ColorScheme) -> Color {
        switch self {
        case .good: scheme == .dark ? .mint : Color(red: 0.07, green: 0.51, blue: 0.36)
        case .warning: scheme == .dark ? .orange : Color(red: 0.61, green: 0.35, blue: 0.04)
        case .neutral: .secondary
        }
    }
}

extension LinkStatus {
    static func localCapture(_ data: FormSyDiagnostics?, recovering: Bool) -> LinkStatus {
        if data?.captureEnabled == false {
            if data?.workerState == "not_configured" {
                return .init(label: "采集待设置", detail: "开启全局采集后可记录本机 Codex 会话。", tone: .neutral)
            }
            return .init(label: "采集已暂停", detail: "已采集的活动保留在本机。", tone: .neutral)
        }
        if recovering {
            return .init(label: "正在恢复监听", detail: "正在等待本机监听发出新的采集心跳。", tone: .neutral)
        }
        guard let data else {
            return .init(label: "正在检查采集", detail: "正在读取本机监听状态。", tone: .neutral)
        }
        switch data.workerState {
        case "running" where data.captureEnabled == true:
            return .init(label: "采集正常", detail: "本机监听正在运行。上传和入库状态见连接链路。", tone: .good)
        case "not_running", "interrupted", "stopped":
            return .init(label: "监听已断开", detail: "Connector 会自动重试，也可点「重新连接」立即检查。", tone: .warning)
        case "config_pending":
            return .init(label: "正在更新采集设置", detail: "正在等待本机监听应用最新设置。", tone: .neutral)
        default:
            return .init(label: "采集待核验", detail: "Connector 会继续检查本机监听状态。", tone: .neutral)
        }
    }
}

struct LinkBadge: View {
    let status: LinkStatus
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(status.label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(status.tone.color(in: colorScheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(status.tone.color(in: colorScheme).opacity(0.11), in: Capsule())
            .fixedSize()
    }
}

@MainActor
struct ConnectorView: View {
    let model: ConnectorModel
    @ConnectorState private var sheet: ConnectorSheet?
    @ConnectorState private var didLoadWorkspace = false
    @ConnectorState private var readingCodexWorktrees = false
    @ConnectorState private var collapsedWorktreeID: String?
    @AppStorage("appearance", store: ConnectorSettings.defaults) private var appearance = ConnectorAppearance.system
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 233)
            Divider()
            VStack(spacing: 0) {
                toolbar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        hero
                        if model.loadingWorkspace && model.worktree == nil {
                            HStack { ProgressView().controlSize(.small); Text("正在读取工作树") }
                                .padding(14).frame(maxWidth: .infinity, alignment: .leading).connectorCard()
                        } else if model.worktree == nil {
                            ContentUnavailableView {
                                Label("选择一个 Git 仓库", systemImage: "folder.badge.plus")
                            } description: {
                                Text("选择后即可查看工作树、Codex 会话和 FormSy 连接状态。")
                            } actions: {
                                Button("打开仓库…") { Task { await model.chooseRepository() } }
                                    .buttonStyle(.borderedProminent)
                            }
                            .frame(maxWidth: .infinity, minHeight: 245)
                            .connectorCard()
                        } else {
                            captureBar
                            if model.snapshot.map({ $0.cliVersion == nil || !$0.sopReady }) == true { missingTools }
                            HStack(alignment: .top, spacing: 14) {
                                chain.frame(maxWidth: .infinity)
                                detail.frame(minWidth: 265, idealWidth: 330, maxWidth: 400)
                            }
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: 1400)
                }
                statusBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(appearance.colorScheme)
        .sheet(item: $sheet) { destination in
            switch destination {
            case .settings: SettingsSheet(model: model)
            case .setup: SetupSheet(model: model)
            case .project: ProjectSheet(model: model)
            case .projectTrace(let project, let tree): ProjectTraceSheet(model: model, project: project, worktree: tree)
            case .upload(let worktree, let chat): UploadSheet(model: model, tree: worktree, chat: chat)
            case .rename(let session): RenameSheet(model: model, session: session)
            case .codexWorktrees(let projects):
                CodexWorktreesSheet(projects: projects) { selected in
                    await model.importCodexProjects(selected)
                }
            case .newWorktree(let tree):
                NewWorktreeSheet(worktree: tree) { branch in
                    let created = try await model.codex.createWorktree(from: tree, branch: branch)
                    try await model.openRepository(at: created.worktree.url, rememberAccess: false)
                    model.notice = "已创建并打开工作树「\(branch)」。"
                    if let warning = created.warning { model.problem = "工作树已创建，Git 检出报告异常。\(warning)" }
                }
            }
        }
        .alert("FormSy Connector", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("好") { model.problem = nil }
        } message: { Text(model.problem ?? "") }
        .task {
            guard !didLoadWorkspace else { return }
            if CommandLine.arguments.contains("--enable-daily-updates") {
                do { try DailyUpdates.setEnabled(true) }
                catch { model.problem = error.localizedDescription }
            }
            await model.loadWorkspace()
            if !Task.isCancelled { didLoadWorkspace = true }
        }
        .task(id: model.settings.server) { await model.refreshAccount() }
        .task { await model.checkUpdates() }
        .task { await PrivateTraceSync.runWhileOpen() }
        .task {
            while !Task.isCancelled {
                await model.recoverCaptureAutomatically()
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
                await model.refreshObservedLinks()
            }
        }
        .onChange(of: phase) { _, next in
            if next == .active, model.operation == nil {
                Task { await model.checkUpdates() }
                if model.worktree != nil { Task { await model.refreshObservedLinks(reloadSessions: true) } }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 13) {
            wordmark.padding(.vertical, 4)
            VStack(spacing: 6) {
                Button { Task { await model.chooseRepository() } } label: {
                    Label("打开 Git 仓库…", systemImage: "folder.badge.plus").frame(maxWidth: .infinity, alignment: .leading)
                }
                Button { Task { await readCodexWorktrees() } } label: {
                    Label(readingCodexWorktrees ? "正在读取 Codex…" : "读取 Codex 工作树", systemImage: "arrow.down.folder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .disabled(model.operation != nil || readingCodexWorktrees)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("工作树").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            if let tree = model.worktree { sheet = .newWorktree(tree) }
                        } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("新建工作树")
                        .help("从当前工作树创建 Git 工作树")
                        .disabled(model.worktree == nil || model.operation != nil)
                    }
                    .padding(.top, 5)
                    ForEach(model.worktreeGroups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.name).font(.caption.weight(.semibold)).lineLimit(1)
                                .help(group.root.path)
                                .padding(.horizontal, 6).padding(.top, 3)
                            ForEach(group.worktrees) { tree in worktreeRow(tree, root: group.root) }
                        }
                    }
                }
                .padding(.trailing, 1)
            }

            Divider()
            Button { sheet = .settings } label: {
                Label("设置与每日更新", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.borderless)
            if model.componentUpdateAvailable {
                updateRow("CLI 与 SOP 有更新") { Task { await model.applyUpdates(true) } }
            }
            if let update = model.applicationUpdate {
                updateRow("下载 Connector \(update.version)") { Task { await model.updateApplication() } }
                    .help("下载并验证正式发布包，然后重新打开 Connector")
            }
            accountRow
        }
        .padding(14)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.36))
    }

    private var wordmark: some View {
        let ink = colorScheme == .dark
            ? Color(red: 238 / 255, green: 242 / 255, blue: 248 / 255)
            : Color(red: 24 / 255, green: 35 / 255, blue: 53 / 255)
        let blue = colorScheme == .dark
            ? Color(red: 163 / 255, green: 201 / 255, blue: 1)
            : Color(red: 34 / 255, green: 93 / 255, blue: 166 / 255)
        let form = Text("FORM").foregroundColor(ink)
        let sy = Text("SY").foregroundColor(blue)
        return VStack(alignment: .leading, spacing: 1) {
            Text("\(form)\(sy)")
                .font(.system(size: 24, weight: .heavy))
                .tracking(-0.72)
                .accessibilityLabel("FormSy")
            Text("Connector").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func updateRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: "arrow.down.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .disabled(model.operation != nil)
    }

    private var accountRow: some View {
        Button {
            if FormSyService.cli == nil { sheet = .setup }
            else if model.account != nil || (model.settings.server.isEmpty && model.snapshot?.serverOrigin == nil) {
                sheet = .settings
            } else { Task { await model.login() } }
        } label: {
            HStack(spacing: 8) {
                if let avatar = model.account?.avatarURL {
                    AsyncImage(url: avatar) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { avatarPlaceholder }
                    }
                    .frame(width: 29, height: 29)
                    .clipShape(Circle())
                } else { avatarPlaceholder }
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.account?.login ?? "登录 FormSy").font(.callout.weight(.semibold)).lineLimit(1)
                    if model.account?.isLoopback == true || model.settings.allowLoopbackHTTP {
                        Text("本地测试").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.account?.serverOrigin ?? "登录或选择 FormSy Server")
        .disabled(model.operation != nil)
    }

    private var avatarPlaceholder: some View {
        Image(systemName: "person.crop.circle.fill").font(.system(size: 26)).foregroundStyle(.secondary)
            .frame(width: 29, height: 29)
    }

    private func sidebarRow(_ title: String, subtitle: String?, icon: String, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(selected ? Color.accentColor : .secondary).frame(width: 19)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(selected ? .semibold : .regular)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7).padding(.horizontal, 6)
        .background(selected ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }

    private var toolbar: some View {
        HStack(spacing: 11) {
            Label("连接诊断", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
            Spacer()
            let targetAppearance = colorScheme == .dark ? "切换到日间模式" : "切换到夜间模式"
            Button { appearance = colorScheme == .dark ? .light : .dark } label: {
                Image(systemName: colorScheme == .dark ? "sun.max" : "moon")
            }
            .accessibilityLabel(targetAppearance)
            .help(targetAppearance)
            Button { sheet = .setup } label: { Label("组件状态", systemImage: "shippingbox") }
            if model.worktree != nil {
                Button { Task { await model.reconnect() } } label: { Label("重新连接", systemImage: "arrow.clockwise.circle") }
                    .help("恢复本机监听并继续检查所选会话，优先沿用已有回执")
                    .disabled(model.operation != nil || model.recoveringCapture)
            }
            Button { Task { await model.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r")
                .disabled(model.worktree == nil || model.operation != nil)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func readCodexWorktrees() async {
        readingCodexWorktrees = true
        defer { readingCodexWorktrees = false }
        do {
            let projects = try await model.codex.codexWorktreeProjects()
            if projects.isEmpty {
                model.notice = "没有找到关联工作树的本机 Codex 项目。"
            } else {
                sheet = .codexWorktrees(projects)
            }
        } catch { model.problem = error.localizedDescription }
    }

    private func presentUpload() {
        guard let worktree = model.worktree, let chat = model.session else { return }
        sheet = .upload(worktree, chat)
    }

    private var hero: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("连接诊断").font(.system(size: 34, weight: .bold, design: .default))
                Text(model.worktree?.name ?? "本机工作空间").font(.callout.weight(.medium)).foregroundStyle(Color.white.opacity(0.8))
                HStack(spacing: 8) {
                    Button { model.openNewChat() } label: { Label("新建 Codex 对话", systemImage: "plus") }
                        .disabled(model.worktree == nil)
                    Button(action: presentUpload) { Label("上传会话…", systemImage: "arrow.up") }
                        .disabled(model.session == nil || model.operation != nil)
                    Button { Task { await model.verifySelectedSession() } } label: {
                        Label("快速校验", systemImage: "checkmark.shield")
                    }
                    .help("核对正式站的采集账号、可读轮次和关联提交")
                    .disabled(model.session == nil || model.operation != nil || model.verifyingSession)
                }
                .controlSize(.large)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                ForEach(LinkStage.allCases) { stage in
                    let status = model.link(stage)
                    Button { model.stage = stage } label: {
                        VStack(spacing: 6) {
                            Image(systemName: stage.symbol).font(.system(size: 16, weight: .semibold))
                            Text(stage.shortTitle).font(.caption2.weight(.medium)).lineLimit(1)
                        }
                        .frame(minWidth: 41, idealWidth: 54, maxWidth: 65, minHeight: 57)
                        .background(.white.opacity(model.stage == stage ? 0.2 : 0.09), in: RoundedRectangle(cornerRadius: 9))
                        .foregroundStyle(status.tone == .good ? Color.mint : status.tone == .warning ? Color.yellow : Color.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .help("\(stage.title) · \(status.label)")
                }
            }
        }
        .foregroundStyle(.white)
        .padding(22)
        .background(LinearGradient(colors: [Color(red: 0.06, green: 0.11, blue: 0.24), Color(red: 0.14, green: 0.25, blue: 0.48)], startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 15))
    }

    private var captureBar: some View {
        let data = model.snapshot
        let status = LinkStatus.localCapture(data, recovering: model.recoveringCapture)
        return HStack(spacing: 12) {
            Image(systemName: "waveform.path").font(.headline).foregroundStyle(Color.accentColor).frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text("本机自动采集").font(.headline)
                Text(status.detail).font(.caption).foregroundStyle(.secondary)
                if model.session != nil, data?.sessionBound == true {
                    if let count = data?.activities {
                        Text("当前会话已在本机采集 \(count) 条活动").font(.caption).foregroundStyle(.secondary)
                    }
                    if let heartbeat = data?.captureHeartbeatAt {
                        Text("最近监听心跳 \(heartbeat.formatted(date: .omitted, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            LinkBadge(status: status)
            if let enabled = data?.captureEnabled {
                Toggle("全局自动采集", isOn: Binding(get: { enabled }, set: { value in Task { await model.setCapture(value) } }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(model.operation != nil)
            } else {
                Button("设置采集…") { sheet = .setup }
                    .disabled(model.operation != nil || data == nil)
            }
        }
        .padding(14)
        .connectorCard()
    }

    private var missingTools: some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox").foregroundStyle(.orange)
            Text(model.snapshot?.cliVersion == nil ? "缺少 FormSy CLI" : "当前工作树尚未就绪 · SOP")
            Spacer()
            Button("安装到 Codex…") { sheet = .setup }.buttonStyle(.borderedProminent)
                .disabled(model.operation != nil)
        }
        .padding(12)
        .connectorCard()
    }

    private var chain: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("连接链路").font(.headline)
                Spacer()
                if model.checkingLinks {
                    ProgressView().controlSize(.small).accessibilityLabel("正在自动检查链路")
                }
                if let chat = model.session {
                    Button { model.open(chat) } label: { Image(systemName: "arrow.up.right.square") }
                        .buttonStyle(.borderless).help("在 Codex 打开所选会话")
                }
            }
            .padding(.bottom, 4)
            ForEach(LinkStage.allCases) { item in
                let status = model.link(item)
                Button { model.stage = item } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.symbol).frame(width: 24).foregroundStyle(status.tone.color(in: colorScheme))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.callout.weight(.semibold))
                            Text(status.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 3)
                        LinkBadge(status: status)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(7)
                    .background(model.stage == item ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .connectorCard()
    }

    private var detail: some View {
        let selected = model.stage
        let data = model.snapshot
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("节点详情").font(.headline)
                Spacer()
                LinkBadge(status: model.link(selected))
            }
            Divider()
            Text(selected.title).font(.title3.weight(.semibold))
            Text(model.link(selected).detail).font(.callout).foregroundStyle(.secondary)
            if let info = data {
                switch selected {
                case .capture:
                    facts([("CLI", info.cliVersion ?? "未安装"), ("SOP", info.sopVersion ?? "未就绪"),
                           ("会话活动", info.activities.map { "\($0) 条" } ?? (info.hasCapturedActivities ? "已采集" : "尚未发现"))])
                    captureNextStep
                case .project:
                    facts([("工作树", model.worktree?.name ?? "—"), ("Git 仓库", info.repository ?? info.remote ?? "尚未读取"), ("项目", info.projectName ?? info.projectID ?? "未关联"), ("会话绑定", model.session == nil ? "未选择会话" : info.sessionBound ? "已绑定" : "待核验")])
                    if info.projectID == nil {
                        if info.authState == "not_authenticated" {
                            Button("登录 FormSy") { Task { await model.login() } }
                        } else {
                            Button("查看匹配项目…") { sheet = .project }
                        }
                    } else if info.sessionBindingState == "awaiting_binding" || info.sessionBindingProblem != nil,
                              let tree = model.worktree,
                              let chat = model.session, !model.checkingLinks {
                        if let problem = info.sessionBindingProblem {
                            Text(problem).font(.caption).foregroundStyle(.secondary)
                        }
                        Button("绑定所选会话") {
                            Task {
                                await model.perform("正在关联当前会话") {
                                    try await model.settings.service.bindSession(worktree: tree.url, sessionID: chat.id, observedCWD: chat.cwd)
                                    return "FormSy 已处理所选会话的绑定。"
                                }
                            }
                        }
                    } else if !info.sessionBound {
                        Text("发送第一条 Codex 消息后，应用会自动检查采集和绑定。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let project = info.projectScope, let tree = model.worktree {
                        Button(model.traceConnectionID.isEmpty ? "配置项目私有 Trace…" : "更改项目私有 Trace…") {
                            sheet = .projectTrace(project, tree)
                        }
                    }
                case .approval:
                    facts([("FormSy 账号", info.account ?? info.authState), ("上传状态", info.uploadState), ("会话", model.session?.title ?? "未选择")])
                    Button("上传会话…", action: presentUpload).disabled(!info.sessionBound || info.projectID == nil)
                case .git:
                    facts([("连接", info.connectionID ?? "待配置"), ("Git 提交", info.gitOID ?? "等待回执")])
                case .server:
                    facts([("入库", model.link(.server).label), ("Git 提交", info.gitOID ?? "等待回执")])
                case .web:
                    facts([("Web 会话", info.formsySessionID ?? "等待入库"), ("核验", model.link(.web).label)])
                    sessionVerification(info)
                    if let link = model.webSessionURL, let activities = model.webActivitiesURL {
                        HStack {
                            Link("打开轮次阅读", destination: link)
                            Link("打开全部活动", destination: activities)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .disabled(model.operation != nil)
        .connectorCard()
    }

    @ViewBuilder private func sessionVerification(_ info: FormSyDiagnostics) -> some View {
        if model.verifyingSession {
            ProgressView("正在核对正式站数据…").controlSize(.small)
        } else if case .report(let report) = model.sessionVerification {
            let count = report.exactReadableCount ? "\(report.readableTurns)" : "至少 \(report.readableTurns)"
            let links = report.exactLinkedCount ? "\(report.linkedCommits)" : "至少 \(report.linkedCommits)"
            let collectorStatus: String = switch report.collectorStatus {
            case .matched: "与本机登录一致"
            case .missing: "未记录采集账号"
            case .mismatch: "与本机登录不同"
            case .unavailable: "暂不能比对身份"
            }
            let collector = report.collectorLogin.map { "@\($0) · \(collectorStatus)" } ?? collectorStatus
            let missingLinks = report.comparedCommits.map {
                $0 > 0 ? "\(report.missingLinks.count) 条 · 已核对 \($0) 条" : "暂无本机提交可对照"
            } ?? (report.comparisonLimited ? "提交超出单次校验上限" : "未核对")
            facts([("采集账号", collector), ("可读轮次", "\(count) / \(report.indexedTurns) 轮"),
                   ("关联代码提交", "\(links) 条"), ("正式站未关联", missingLinks),
                   ("提交缺少采集账号", report.comparedCommits.map { $0 > 0 ? "\(report.missingCommitCollectors.count) 条" : "未核对" } ?? "未核对")])
            if !report.missingLinks.isEmpty || !report.missingCommitCollectors.isEmpty {
                DisclosureGroup("查看待补记录") {
                    if !report.missingLinks.isEmpty {
                        Text("缺少关联 · " + report.missingLinks.map { String($0.prefix(12)) }.joined(separator: "、"))
                    }
                    if !report.missingCommitCollectors.isEmpty {
                        Text("缺少采集账号 · " + report.missingCommitCollectors.map { String($0.prefix(12)) }.joined(separator: "、"))
                    }
                }
                .font(.caption)
                .textSelection(.enabled)
            }
            projectCommitVerification(report)
        } else if let result = model.sessionVerification {
            let text: String = switch result {
            case .pending: "当前批次仍在入库，稍后可再次校验。"
            case .unsupported: "当前服务版本尚未提供会话校验回执。"
            case .comparisonLimit: "本机关联提交超出单次校验上限，暂时无法逐条核对。"
            case .authenticationRequired: "FormSy 登录已失效，请重新登录后校验。"
            case .unavailable: "暂时无法读取会话校验回执，请检查 CLI、登录状态或网络。"
            case .mismatch: "回执与当前会话或上传批次不匹配，请刷新后重试。"
            case .report: ""
            }
            Text(text).font(.caption).foregroundStyle(.secondary)
        } else if model.session != nil, info.gitReceipt == nil {
            Text("取得当前会话的提交回执后可快速校验。").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func projectCommitVerification(_ report: FormSySessionVerification) -> some View {
        Divider()
        Text("正式站项目提交").font(.subheadline.weight(.semibold))
        if model.webCommitsURL == nil {
            Text("校验回执与当前 Web 地址不匹配。").font(.caption).foregroundStyle(.secondary)
        } else if let project = report.projectCommits {
            if project.checked == 0 {
                Text("项目暂无提交可核对。").font(.caption).foregroundStyle(.secondary)
            } else {
                let scope = project.hasMore ? "列表首页 \(project.checked) 条 · 还有提交未核对" : "\(project.checked) 条"
                facts([("已核对", scope), ("有缺项", "\(project.missingCount) 条")] +
                      (project.pendingCount > 0 ? [("关联待确认", "\(project.pendingCount) 条")] : []))
            }
            if !project.gaps.isEmpty {
                DisclosureGroup("查看缺项与待确认记录") {
                    ForEach(project.gaps) { gap in
                        let title = String(gap.oid.prefix(12))
                        HStack(alignment: .firstTextBaseline) {
                            if let url = model.webCommitURL(gap.oid) {
                                Link(title, destination: url)
                            } else {
                                Text(title)
                            }
                            Spacer()
                            Text(gap.missing.map(\.label).joined(separator: " · "))
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.caption)
            }
            if project.hasMore, let url = model.webCommitsURL {
                Link("在 Web 查看全部代码提交", destination: url).font(.caption)
            }
        } else {
            Text(report.projectCheckUnavailable ? "项目提交暂时无法核对，可稍后重试。" : "当前版本未返回项目提交核验结果。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var captureNextStep: some View {
        switch model.captureAction {
        case .setup:
            Button("安装 FormSy CLI…") { sheet = .setup }
        case .resume:
            Button("开启全局采集") { Task { await model.setCapture(true) } }
        case .reconnect:
            Button("重新连接") { Task { await model.reconnect() } }.disabled(model.recoveringCapture)
        case .newChat:
            Button("新建 Codex 对话") { model.openNewChat() }
        case .continueChat:
            Text("收到活动后，Connector 会自动继续检查项目绑定。")
                .font(.caption).foregroundStyle(.secondary)
            if let chat = model.session {
                Button("打开所选 Codex 对话") { model.open(chat) }
                    .buttonStyle(.borderedProminent)
            }
            Button("已发消息，重新检查") { Task { await model.refresh(force: false, recheckLocal: true) } }
        case .none:
            EmptyView()
        }
    }

    private func worktreeRow(_ tree: CodexWorktree, root: URL) -> some View {
        let selected = model.worktree?.id == tree.id
        let expanded = selected && collapsedWorktreeID != tree.id
        let linkedLabel = tree.branch == nil ? "链接工作树 · \(tree.url.deletingLastPathComponent().lastPathComponent)" : "链接工作树"
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if selected {
                    collapsedWorktreeID = expanded ? tree.id : nil
                } else {
                    collapsedWorktreeID = nil
                    Task { await model.selectWorktree(tree) }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2).foregroundStyle(.secondary).frame(width: 12)
                    sidebarRow(tree.branch ?? tree.name, subtitle: tree.id == root.path ? "主工作树" : linkedLabel,
                               icon: "arrow.triangle.branch", selected: selected)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tree.url.path)
            .accessibilityValue(expanded ? "会话已展开" : "会话已收起")
            .contextMenu {
                Button("移除并停止追踪", systemImage: "minus.circle") {
                    Task { await model.stopTrackingWorktree(tree) }
                }
                .disabled(model.operation != nil || sheet != nil)
            }
            .disabled(model.operation != nil)

            if expanded { nestedSessions.padding(.leading, 25).padding(.bottom, 4) }
        }
    }

    private var nestedSessions: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let issue = model.sessionsProblem {
                Text(issue).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if model.sessions.isEmpty {
                Text(model.checkingLinks ? "正在读取会话…" : "暂无会话")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.sessions) { chat in
                Button { Task { await model.selectSession(chat) } } label: {
                    sidebarRow(chat.title, subtitle: chat.updatedAt?.formatted(date: .abbreviated, time: .shortened),
                               icon: "bubble.left", selected: model.session?.id == chat.id)
                }
                .buttonStyle(.plain)
                .help(chat.title)
                .contextMenu {
                    Button("在 Codex 打开") { model.open(chat) }
                    Button("重命名…") { sheet = .rename(chat) }
                }
                .disabled(model.operation != nil)
            }
        }
    }

    private func facts(_ entries: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(entries, id: \.0) { label, value in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(label).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(value).fontWeight(.medium).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                .font(.caption)
            }
        }
        .padding(9)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            if let running = model.operation {
                ProgressView().controlSize(.small)
                Text(running)
            } else if let notice = model.notice {
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
                Text(notice).lineLimit(1).help(notice)
            } else if let pending = model.chatLaunchStatus {
                Image(systemName: "clock")
                Text(pending).lineLimit(1).help(pending)
            } else if let date = model.lastRead {
                Text("检查于 \(date.formatted(date: .omitted, time: .standard))")
            }
            Spacer(minLength: 4)
            if let endpoint = model.snapshot?.serverOrigin, !endpoint.isEmpty { Text(endpoint).lineLimit(1) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(minHeight: 22)
        .padding(.horizontal, 20).padding(.vertical, 5)
    }
}

extension View {
    func connectorCard() -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }
}
