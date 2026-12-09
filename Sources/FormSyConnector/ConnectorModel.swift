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

enum CaptureAction {
    case setup, resume, reconnect, newChat, continueChat, none
}

private struct LinkFileStamp: Equatable {
    let url: URL
    let modified: Date?
    let size: Int?

    init(_ url: URL) {
        self.url = url
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        modified = values?.contentModificationDate
        size = values?.fileSize
    }
}

private struct LinkWorkspaceStamp: Equatable {
    let server: String
    let files: [LinkFileStamp]

    init(worktree: URL, server: String) {
        self.server = server
        let config = Self.configurationDirectory
        let marker = worktree.appendingPathComponent(".git")
        let git = Self.gitDirectory(marker) ?? marker
        let commonMarker = git.appendingPathComponent("commondir")
        let common = Self.pathFile(commonMarker).map { Self.resolve($0, in: git) } ?? git
        var paths = [marker, commonMarker, common.appendingPathComponent("config"), git.appendingPathComponent("config.worktree"),
                     config.appendingPathComponent("formsy-server.json"), Self.captureConfiguration]
        let logins = config.appendingPathComponent("formsy-login", isDirectory: true)
        paths.append(logins)
        if let profiles = try? FileManager.default.contentsOfDirectory(at: logins, includingPropertiesForKeys: nil) {
            paths += profiles.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        }
        if let cli = FormSyService.cli { paths.append(cli.resolvingSymlinksInPath()) }
        files = paths.map(LinkFileStamp.init)
    }

    private static var configurationDirectory: URL {
        let path = FormSyService.environment["FORMSY_CONFIG_DIR"] ?? ProcessInfo.processInfo.environment["FORMSY_CONFIG_DIR"]
            ?? FormSyService.home.appendingPathComponent(".config/formsy").path
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static var captureConfiguration: URL {
        let path = FormSyService.environment["FORMSY_CAPTURE_CONFIG"] ?? ProcessInfo.processInfo.environment["FORMSY_CAPTURE_CONFIG"]
        return path.map { URL(fileURLWithPath: $0) } ?? configurationDirectory.appendingPathComponent("capture.json")
    }

    static var captureIsEnabled: Bool {
        guard let data = try? Data(contentsOf: captureConfiguration),
              let config = try? FormSyService.document(data) else { return false }
        return config["disabled"] as? Bool != true && config["mode"] as? String == "global_local"
    }

    static func captureWorkerPID(confirmHeartbeat: Bool = false) -> Int32? {
        guard let config = try? FormSyService.document(Data(contentsOf: captureConfiguration)),
              config["disabled"] as? Bool != true, let root = config["runtime_root"] as? String, root.hasPrefix("/"),
              let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: root).appendingPathComponent("status.json")) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 4 * 1024 * 1024),
              let status = try? FormSyService.document(bytes), let pid = status["pid"] as? Int32,
              pid > 1, status["worker_phase"] as? String != "interrupted", kill(pid, 0) == 0 else { return nil }
        if confirmHeartbeat, status["worker_phase"] as? String != "cycle_complete" { return nil }
        if let value = status["updated_at"] as? String {
            guard let time = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                    ?? (try? Date.ISO8601FormatStyle().parse(value)),
                  (0...120).contains(Date().timeIntervalSince(time)) else { return nil }
        } else if confirmHeartbeat {
            return nil
        }
        return pid
    }

    private static func gitDirectory(_ marker: URL) -> URL? {
        guard let path = pathFile(marker), path.hasPrefix("gitdir: ") else { return nil }
        return resolve(String(path.dropFirst("gitdir: ".count)), in: marker.deletingLastPathComponent())
    }

    private static func pathFile(_ url: URL) -> String? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              size.isRegularFile == true, let count = size.fileSize, count > 0, count <= 4096 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resolve(_ path: String, in directory: URL) -> URL {
        let base = URL(fileURLWithPath: directory.path, isDirectory: true)
        return URL(fileURLWithPath: path, isDirectory: true, relativeTo: base)
            .standardizedFileURL.resolvingSymlinksInPath()
    }
}

private struct LinkSessionKey: Hashable {
    let worktree: URL
    let source: String?
}

private struct LinkWorkspaceEvidence {
    let stamp: LinkWorkspaceStamp
    let diagnostics: FormSyDiagnostics
    let verifiedAt: Date
}

private struct LinkSessionEvidence {
    let workspace: LinkWorkspaceStamp
    let files: [LinkFileStamp]
    let captureWorkerPID: Int32?
    let traceConnection: String?
    let web: String
    let diagnostics: FormSyDiagnostics
    let checkedAt: Date
    let webCheckedAt: Date?
}

struct ConnectorWorktreeGroup: Identifiable, Codable {
    var id: String { root.path }
    var name: String
    let root: URL
    var worktrees: [CodexWorktree]
    fileprivate var accessLocation: URL? = nil
}

struct PendingCodexChat {
    enum Match: Equatable {
        case waiting, expired, ambiguous
        case found(CodexSession)
    }

    let worktreeID: String
    let existingSessionIDs: Set<String>
    let openedAt: Date

    func hasExpired(at now: Date) -> Bool { now.timeIntervalSince(openedAt) >= 300 }

    func match(_ sessions: [CodexSession], in worktree: CodexWorktree, now: Date) -> Match {
        guard worktree.id == worktreeID, !hasExpired(at: now) else { return .expired }
        // The Codex app server reports creation times in whole seconds.
        let firstSecond = Date(timeIntervalSince1970: openedAt.timeIntervalSince1970.rounded(.down))
        let candidates = sessions.filter { session in
            session.cwd.path == worktreeID && !existingSessionIDs.contains(session.id) &&
                (session.createdAt.map { $0 >= firstSecond } ?? false)
        }
        guard let first = candidates.first else { return .waiting }
        return candidates.count == 1 ? .found(first) : .ambiguous
    }
}

@MainActor @Observable
final class ConnectorModel {
    var settings = ConnectorSettings()
    private var repositoryGroups: [ConnectorWorktreeGroup] = []
    var worktreeGroups: [ConnectorWorktreeGroup] {
        repositoryGroups.compactMap { group in
            var visible = group
            visible.worktrees = group.worktrees.filter { !untrackedWorktreeIDs.contains($0.id) }
            return visible.worktrees.isEmpty ? nil : visible
        }
    }
    var worktrees: [CodexWorktree] { worktreeGroups.flatMap(\.worktrees) }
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
    private(set) var recoveringCapture = false
    private(set) var verifyingSession = false
    private var sessionVerificationReceipt: FormSyGitReceipt?
    private var sessionVerificationAccount: FormSyAccount?
    private var sessionVerificationResult: FormSySessionVerificationResult?
    var updateStatus = DailyUpdates.status
    var updateResult = ConnectorSettings.defaults.string(forKey: "lastDailyResult")
    var componentUpdateAvailable = false
    var componentInstallationNeeded = false
    var applicationUpdate: AppUpdate?
    private var checkingUpdates = false
    private var lastUpdateCheck: Date?

    let codex = CodexService()
    private var untrackedWorktreeIDs = Set(ConnectorSettings.defaults.stringArray(forKey: "untrackedWorktreeIDs") ?? [])
    private var selectionRevision = UUID()
    private var legacyTraceScope: (worktree: String, server: String, override: Bool)?
    @ObservationIgnored private let repositoryAccess = RepositoryAccess()
    @ObservationIgnored private var worktreeEvidence: [URL: LinkWorkspaceEvidence] = [:]
    @ObservationIgnored private var sessionEvidence: [LinkSessionKey: LinkSessionEvidence] = [:]
    @ObservationIgnored private var openingChat: UUID?
    @ObservationIgnored private var pendingNewChat: PendingCodexChat?
    var chatLaunchStatus: String?
    @ObservationIgnored private var requiresSessionChoice = false
    private var refreshingLinks = false
    private var nextCaptureAttempt: ContinuousClock.Instant?

    init(arguments: [String]) {
        if let data = ConnectorSettings.defaults.data(forKey: "repositoryWorktreeGroups"),
           let saved = try? JSONDecoder().decode([ConnectorWorktreeGroup].self, from: data) {
            repositoryGroups = saved
        }
        settings.applyArguments(arguments)
        if !settings.legacyTraceConnectionID.isEmpty, !settings.worktreePath.isEmpty {
            let path = URL(fileURLWithPath: settings.worktreePath).resolvingSymlinksInPath().standardizedFileURL.path
            legacyTraceScope = (path, settings.server, arguments.contains("--trace-connection"))
        }
        settings.save()
    }

    var traceConnectionID: String {
        guard let project = snapshot?.projectScope else { return "" }
        return settings.traceConnections[project.tracePreferenceKey] ?? ""
    }

    func setProjectTrace(_ connection: String, for project: FormSyProjectScope, worktree: CodexWorktree) async throws {
        let currentSettings = settings
        guard snapshot?.projectScope == project, self.worktree == worktree else {
            throw FormSyFailure.message("当前 FormSy 项目已变化，请重新打开配置。")
        }
        if !connection.isEmpty {
            _ = try await currentSettings.service.verifyProjectTrace(worktree: worktree.url, project: project, connectionID: connection)
        }
        guard settings == currentSettings, snapshot?.projectScope == project, self.worktree == worktree else {
            throw FormSyFailure.message("当前 FormSy 项目已变化，请重新打开配置。")
        }
        settings.traceConnections[project.tracePreferenceKey] = connection.isEmpty ? nil : connection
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
            try await openRepository(at: url)
        } catch { problem = error.localizedDescription }
    }

    func openRepository(at url: URL, rememberAccess: Bool = true) async throws {
        repositoryAccess.restore(url)
        let candidates = try await codex.worktrees(in: url)
        guard let primary = candidates.first else { throw ConnectorError.message("没有找到可用的 Git 工作树。") }
        let location = url.resolvingSymlinksInPath().standardizedFileURL
        let selected = candidates.first { $0.id == location.path }
        if rememberAccess { repositoryAccess.remember(url) }
        if let selected, untrackedWorktreeIDs.remove(selected.id) != nil { saveUntrackedWorktrees() }
        let existing = repositoryGroups.first { $0.id == primary.id }
        let accessLocation = rememberAccess && primary.id == location.path ? location : existing?.accessLocation ?? location
        let project = ConnectorWorktreeGroup(name: existing?.name ?? primary.name, root: primary.url,
                                             worktrees: candidates, accessLocation: accessLocation)
        storeWorktreeGroup(project)
        saveWorktreeGroups()
        let visible = candidates.first { !untrackedWorktreeIDs.contains($0.id) }
        await selectWorktree(selected ?? visible ?? worktree ?? worktrees.first)
    }

    func loadWorkspace() async {
        let requestedWorktree = settings.worktreePath
        if let selected = worktrees.first(where: { $0.id == requestedWorktree }) {
            await selectWorktree(selected)
            return
        }
        guard !settings.repositoryPath.isEmpty else {
            if let first = worktrees.first { await selectWorktree(first) }
            return
        }
        loadingWorkspace = true
        defer { loadingWorkspace = false }
        let selection = selectionRevision
        do {
            let location = URL(fileURLWithPath: settings.repositoryPath, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
            if !repositoryGroups.contains(where: { group in
                group.root.path == location.path || group.accessLocation?.path == location.path ||
                    group.worktrees.contains { $0.id == location.path }
            }) {
                repositoryAccess.restore(location)
                let candidates = try await codex.worktrees(in: location)
                if let primary = candidates.first {
                    storeWorktreeGroup(.init(name: primary.name, root: primary.url, worktrees: candidates, accessLocation: location))
                    saveWorktreeGroups()
                }
            }
        } catch is CancellationError {
            return
        } catch { problem = error.localizedDescription }
        guard selectionRevision == selection, !Task.isCancelled else { return }
        await selectWorktree(worktrees.first { $0.id == requestedWorktree } ?? worktrees.first)
    }

    func importCodexProjects(_ projects: [CodexWorktreeProject]) async {
        for project in projects where !project.worktrees.isEmpty {
            var group = repositoryGroups.first { $0.id == project.root.path }
                ?? ConnectorWorktreeGroup(name: project.name, root: project.root, worktrees: [])
            group.name = project.name
            for tree in project.worktrees {
                if let index = group.worktrees.firstIndex(where: { $0.id == tree.id }) {
                    let previous = group.worktrees[index]
                    group.worktrees[index] = .init(url: tree.url, name: tree.name, branch: tree.branch ?? previous.branch)
                } else {
                    group.worktrees.append(tree)
                }
            }
            storeWorktreeGroup(group)
        }
        saveWorktreeGroups()
        if worktree == nil, let first = worktrees.first { await selectWorktree(first) }
    }

    private func storeWorktreeGroup(_ group: ConnectorWorktreeGroup) {
        if let index = repositoryGroups.firstIndex(where: { $0.id == group.id }) {
            repositoryGroups[index] = group
        } else {
            repositoryGroups.append(group)
        }
    }

    private func saveWorktreeGroups() {
        if let data = try? JSONEncoder().encode(repositoryGroups) {
            ConnectorSettings.defaults.set(data, forKey: "repositoryWorktreeGroups")
        }
    }

    private func saveUntrackedWorktrees() {
        ConnectorSettings.defaults.set(untrackedWorktreeIDs.sorted(), forKey: "untrackedWorktreeIDs")
    }

    func stopTrackingWorktree(_ tree: CodexWorktree) async {
        guard operation == nil, worktrees.contains(tree) else { return }
        untrackedWorktreeIDs.insert(tree.id)
        saveUntrackedWorktrees()
        worktreeEvidence.removeValue(forKey: tree.url)
        sessionEvidence = sessionEvidence.filter { $0.key.worktree != tree.url }
        if worktree?.id == tree.id {
            let group = repositoryGroups.first { $0.worktrees.contains { $0.id == tree.id } }
            let next = group?.worktrees.first { !untrackedWorktreeIDs.contains($0.id) }
            await selectWorktree(next ?? worktrees.first)
        }
    }

    func selectWorktree(_ selected: CodexWorktree?) async {
        if let selected, untrackedWorktreeIDs.contains(selected.id) { return }
        openingChat = nil
        pendingNewChat = nil
        chatLaunchStatus = nil
        requiresSessionChoice = false
        selectionRevision = UUID()
        refreshingLinks = false
        checkingLinks = false
        worktree = selected
        let group = selected.flatMap { tree in repositoryGroups.first { $0.worktrees.contains { $0.id == tree.id } } }
        let location = group.map { $0.accessLocation ?? $0.root }
        settings.repositoryPath = location?.path ?? ""
        settings.worktreePath = selected?.url.path ?? ""
        settings.save()
        sessions = []
        session = nil
        snapshot = nil
        sessionsProblem = nil
        lastRead = nil
        stage = .project
        if let selected {
            if let location { repositoryAccess.restore(location) }
            repositoryAccess.restore(selected.url)
            await refresh(force: false)
        }
    }

    func selectSession(_ selected: CodexSession) async {
        guard let worktree else { return }
        openingChat = nil
        pendingNewChat = nil
        chatLaunchStatus = nil
        requiresSessionChoice = false
        guard session?.id != selected.id else { return }
        session = selected
        rememberSession(selected.id, in: worktree)
        restoreLinkEvidence()
        await refresh(reloadSessions: false, force: false)
    }

    func refresh(reloadSessions: Bool = true, force: Bool = true, recheckLocal: Bool = false) async {
        updateStatus = DailyUpdates.status
        updateResult = ConnectorSettings.defaults.string(forKey: "lastDailyResult") ?? updateResult
        guard let worktree else { return }
        let revision = UUID()
        selectionRevision = revision
        refreshingLinks = true
        checkingLinks = snapshot == nil || force
        defer {
            if selectionRevision == revision { checkingLinks = false; refreshingLinks = false }
        }
        var currentSettings = settings
        let initial = snapshot == nil
        if reloadSessions {
            do {
                let available = try await codex.sessions(in: worktree.url)
                guard selectionRevision == revision else { return }
                let existingID = session?.id
                let preferredID = existingID ?? ConnectorSettings.defaults.dictionary(forKey: "selectedSessionByWorktree")?[worktree.url.path] as? String
                sessions = available
                let preferred = available.first { $0.id == preferredID }
                session = preferred
                if let pending = pendingNewChat {
                    switch pending.match(available, in: worktree, now: .now) {
                    case .waiting: break
                    case .expired:
                        pendingNewChat = nil
                        chatLaunchStatus = "尚未检测到新会话。可在 Codex 为当前工作树新建聊天。"
                    case .ambiguous:
                        pendingNewChat = nil
                        requiresSessionChoice = true
                        chatLaunchStatus = "发现多个新会话，请选择要查看的会话。"
                    case .found(let newChat):
                        pendingNewChat = nil
                        chatLaunchStatus = nil
                        session = newChat
                    }
                }
                if session == nil, pendingNewChat == nil, !requiresSessionChoice { session = available.first }
                if let session { rememberSession(session.id, in: worktree) }
                if session?.id != existingID { restoreLinkEvidence() }
                sessionsProblem = nil
            } catch {
                guard selectionRevision == revision else { return }
                sessionsProblem = error.localizedDescription
            }
        }
        let service = currentSettings.service
        let sessionID = session?.id
        let exactSessionWorktree = session?.cwd == worktree.url
        let key = LinkSessionKey(worktree: worktree.url, source: sessionID)
        let stamp = LinkWorkspaceStamp(worktree: worktree.url, server: currentSettings.server)
        let observedFiles = localSessionFiles(sessionID)
        let workerPID = LinkWorkspaceStamp.captureWorkerPID()
        let previous = matchingEvidence(key, stamp: stamp, settings: currentSettings)
        let base = worktreeEvidence[worktree.url].flatMap { evidence in
            evidence.stamp == stamp && Date().timeIntervalSince(evidence.verifiedAt) < 300 ? evidence : nil
        }
        if !force, !recheckLocal, let base, let previous, previous.files == observedFiles, previous.captureWorkerPID == workerPID,
           previous.web == currentSettings.web {
            let data = previous.diagnostics
            let age = Date().timeIntervalSince(previous.checkedAt)
            let pollingServer = data.gitReceipt != nil && ["pending", "unavailable"].contains(data.serverIngested)
            let pollingCapture = data.captureEnabled == true && sessionID != nil && !data.hasCapturedActivities
            let webExpired = previous.webCheckedAt.map { Date().timeIntervalSince($0) >= 300 } ?? false
            if age < 12 || (!pollingServer && !pollingCapture && !webExpired && Date().timeIntervalSince(base.verifiedAt) < 300) {
                return
            }
        }
        var diagnostics: FormSyDiagnostics?
        var checkedWorkspace = false
        if !force, let base, !recheckLocal || base.diagnostics.projectVerified {
            if let observed = await service.refreshLocalDiagnostics(worktree: worktree.url, sessionID: sessionID,
                        traceConnections: currentSettings.traceConnections, using: base.diagnostics,
                        exactSessionWorktree: exactSessionWorktree) {
                diagnostics = observed
            } else if let previous, previous.files == observedFiles, previous.diagnostics.gitReceipt != nil,
                      ["pending", "unavailable"].contains(previous.diagnostics.serverIngested) {
                diagnostics = previous.diagnostics
            } else if !recheckLocal { return }
        }
        if diagnostics == nil {
            checkedWorkspace = true
            checkingLinks = true
            diagnostics = await service.diagnose(worktree: worktree.url, sessionID: sessionID,
                                                 traceConnections: currentSettings.traceConnections,
                                                 exactSessionWorktree: exactSessionWorktree)
        }
        guard var diagnostics, selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
        if let legacy = legacyTraceScope, legacy.worktree == worktree.url.path, legacy.server == currentSettings.server,
           let project = diagnostics.projectScope {
            let candidate = currentSettings.legacyTraceConnectionID
            if (legacy.override || currentSettings.traceConnections[project.tracePreferenceKey] == nil),
               !candidate.isEmpty,
               (try? await service.verifyProjectTrace(worktree: worktree.url, project: project, connectionID: candidate)) != nil {
                guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
                settings.traceConnections[project.tracePreferenceKey] = candidate
                settings.legacyTraceConnectionID = ""
                if ConnectorSettings.defaults.string(forKey: "traceConnectionID") == candidate {
                    ConnectorSettings.defaults.removeObject(forKey: "traceConnectionID")
                }
                settings.save()
                currentSettings = settings
                diagnostics = await service.diagnose(worktree: worktree.url, sessionID: sessionID,
                                                     traceConnections: currentSettings.traceConnections,
                                                     exactSessionWorktree: exactSessionWorktree)
            }
            guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            legacyTraceScope = nil
        }
        if let chat = session, chat.id == sessionID, diagnostics.projectVerified, diagnostics.captureEnabled == true,
           diagnostics.sessionBindingState == "awaiting_binding" ||
            (diagnostics.sessionBindingState == "not_collected" && chat.cwd == worktree.url) {
            if let previous = snapshot, previous.sessionBindingState == "awaiting_binding", !reloadSessions,
               let problem = previous.sessionBindingProblem {
                diagnostics.sessionBindingProblem = problem
            } else {
                do {
                    try await service.bindSession(worktree: worktree.url, sessionID: chat.id, observedCWD: chat.cwd)
                    if let rebound = await service.refreshLocalDiagnostics(worktree: worktree.url, sessionID: chat.id,
                            traceConnections: currentSettings.traceConnections, using: diagnostics,
                            exactSessionWorktree: exactSessionWorktree) { diagnostics = rebound }
                } catch {
                    diagnostics.sessionBindingProblem = error.localizedDescription
                }
                guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            }
        }
        let verifiedStamp = LinkWorkspaceStamp(worktree: worktree.url, server: currentSettings.server)
        if checkedWorkspace {
            worktreeEvidence[worktree.url] = LinkWorkspaceEvidence(stamp: verifiedStamp, diagnostics: diagnostics, verifiedAt: .now)
        }
        if diagnostics.gitReceipt == nil, diagnostics.uploadEvidenceUnavailable, diagnostics.sessionBound,
           diagnostics.authState == "verified", let project = diagnostics.projectScope, let sessionID,
           let receipt = FormSyReceiptStore.read(worktree: worktree.url, source: sessionID),
           receipt.sessionID == diagnostics.formsySessionID, receipt.serverID == project.serverID,
           receipt.projectID == project.projectID, receipt.connectionID == currentSettings.traceConnections[project.tracePreferenceKey],
           receipt.origin == diagnostics.serverOrigin {
            diagnostics.gitReceipt = receipt
            diagnostics.gitConfirmed = true
            diagnostics.connectionID = receipt.connectionID
            diagnostics.gitOID = receipt.oid
        }
        let sameReceipt = diagnostics.gitReceipt != nil && diagnostics.gitReceipt == previous?.diagnostics.gitReceipt
        if !force, let receipt = diagnostics.gitReceipt, let sessionID {
            if sameReceipt, previous?.diagnostics.serverIngested == "ingested" {
                diagnostics.serverIngested = "ingested"
            } else if !recheckLocal, previous == nil,
                      FormSyReceiptStore.hasServerConfirmation(receipt, worktree: worktree.url, source: sessionID) {
                diagnostics.serverIngested = "ingested"
            }
        }
        var webCheckedAt: Date?
        if !force, sameReceipt, diagnostics.serverIngested == "ingested", let previous,
           previous.web == currentSettings.web, let checked = previous.webCheckedAt, Date().timeIntervalSince(checked) < 300 {
            diagnostics.webState = previous.diagnostics.webState
            webCheckedAt = checked
        }
        showDiagnostics(diagnostics, focusFirst: initial)
        if let receipt = diagnostics.gitReceipt, diagnostics.serverIngested != "ingested" {
            checkingLinks = true
            diagnostics.serverIngested = await service.checkServer(receipt)
            guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            if let sessionID, diagnostics.serverIngested == "ingested" {
                FormSyReceiptStore.confirmServer(receipt, worktree: worktree.url, source: sessionID)
            } else if let sessionID, ["mismatch", "pending"].contains(diagnostics.serverIngested) {
                FormSyReceiptStore.clearServerConfirmation(receipt, worktree: worktree.url, source: sessionID)
            }
            showDiagnostics(diagnostics)
        }
        if let receipt = diagnostics.gitReceipt, diagnostics.serverIngested == "ingested",
           webCheckedAt == nil, !hasSameOriginVerification,
           let origin = ConnectorSettings.origin(currentSettings.web.isEmpty ? receipt.origin : currentSettings.web) {
            checkingLinks = true
            diagnostics.webState = await service.checkWeb(origin: origin, receipt: receipt)
            guard selectionRevision == revision, settings == currentSettings, !Task.isCancelled else { return }
            webCheckedAt = .now
            showDiagnostics(diagnostics)
        }
        lastRead = .now
        sessionEvidence[key] = LinkSessionEvidence(workspace: verifiedStamp, files: observedFiles, captureWorkerPID: workerPID,
            traceConnection: diagnostics.projectScope.flatMap { currentSettings.traceConnections[$0.tracePreferenceKey] },
            web: currentSettings.web, diagnostics: diagnostics, checkedAt: .now, webCheckedAt: webCheckedAt)
    }

    func refreshObservedLinks(reloadSessions: Bool = false) async {
        guard !refreshingLinks, operation == nil, worktree != nil else { return }
        await refresh(reloadSessions: reloadSessions || session == nil || pendingNewChat != nil, force: false)
    }

    func recoverCaptureAutomatically() async {
        guard operation == nil else { return }
        if (try? await recoverCapture(automatic: true)) == true, operation == nil {
            notice = "本机监听已自动恢复。"
            await refreshObservedLinks()
        }
    }

    private func recoverCapture(automatic: Bool) async throws -> Bool {
        guard !recoveringCapture, !Task.isCancelled, LinkWorkspaceStamp.captureIsEnabled,
              LinkWorkspaceStamp.captureWorkerPID() == nil, FormSyService.cli != nil else { return false }
        if automatic, let nextCaptureAttempt, ContinuousClock.now < nextCaptureAttempt { return false }
        recoveringCapture = true
        defer {
            recoveringCapture = false
            nextCaptureAttempt = .now + .seconds(45)
        }
        _ = try await settings.service.call(["capture", "start"], cwd: worktree?.url ?? FormSyService.home, timeout: 15)
        for _ in 0..<16 {
            guard LinkWorkspaceStamp.captureIsEnabled else { return false }
            if LinkWorkspaceStamp.captureWorkerPID(confirmHeartbeat: true) != nil { return true }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    func reconnect() async {
        guard let worktree, !recoveringCapture else { return }
        await perform("正在重新连接", refreshAfter: false) {
            var restoredCapture = false
            var startError: Error?
            do { restoredCapture = try await recoverCapture(automatic: false) }
            catch { startError = error }
            guard self.worktree == worktree else { throw CancellationError() }
            await refresh(force: startError != nil, recheckLocal: true)
            guard self.worktree == worktree else { throw CancellationError() }
            if startError == nil, !restoredCapture, captureAction == .reconnect ||
                (snapshot?.projectVerified == true && session != nil && snapshot?.sessionBindingState == "not_checked") {
                await refresh(reloadSessions: false)
                guard self.worktree == worktree else { throw CancellationError() }
            }
            if snapshot?.captureEnabled == true, snapshot?.workerState != "running" {
                if let startError { throw FormSyFailure.message("本机监听未能恢复。\(startError.localizedDescription)") }
                return restoredCapture ? "本机监听已恢复，正在等待会话状态更新。" : "本机监听状态待确认，Connector 会继续检查。"
            }
            if snapshot?.serverIngested == "ingested", snapshot?.workerState == "running" { return "本机监听正在运行，已恢复会话及入库回执。" }
            if restoredCapture { return "本机监听已恢复，Connector 会继续检查会话链路。" }
            if session == nil, snapshot?.projectVerified == true { return "项目已连接。请从当前工作树新建 Codex 对话。" }
            if captureAction == .continueChat { return "本机监听正在运行。请继续所选 Codex 对话。" }
            return "已重新检查。请按节点详情处理下一步。"
        }
    }

    private func restoreLinkEvidence() {
        guard let worktree else { snapshot = nil; lastRead = nil; return }
        let key = LinkSessionKey(worktree: worktree.url, source: session?.id)
        let stamp = LinkWorkspaceStamp(worktree: worktree.url, server: settings.server)
        let evidence = matchingEvidence(key, stamp: stamp, settings: settings)
        snapshot = evidence?.diagnostics
        if evidence?.web != settings.web { snapshot?.webState = .notChecked }
        lastRead = evidence?.checkedAt
    }

    private func rememberSession(_ id: String, in worktree: CodexWorktree) {
        let defaults = ConnectorSettings.defaults
        var saved = defaults.dictionary(forKey: "selectedSessionByWorktree") as? [String: String] ?? [:]
        guard saved[worktree.url.path] != id else { return }
        saved[worktree.url.path] = id
        defaults.set(saved, forKey: "selectedSessionByWorktree")
    }

    private func matchingEvidence(_ key: LinkSessionKey, stamp: LinkWorkspaceStamp,
                                  settings: ConnectorSettings) -> LinkSessionEvidence? {
        guard let evidence = sessionEvidence[key], evidence.workspace == stamp,
              evidence.traceConnection == evidence.diagnostics.projectScope.flatMap({ settings.traceConnections[$0.tracePreferenceKey] }) else { return nil }
        return evidence
    }

    private func localSessionFiles(_ sessionID: String?) -> [LinkFileStamp] {
        guard let sessionID, let path = try? FormSyService.statePath(sessionID) else { return [] }
        let state = URL(fileURLWithPath: path, isDirectory: true)
        return ["state.json", "native.sqlite", "native.sqlite-wal"].map { LinkFileStamp(state.appendingPathComponent($0)) }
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
        await perform(apply ? "正在安装或更新 CLI 和 SOP" : "正在比较上游版本", refreshAfter: apply) {
            let result = try await DailyUpdates.run(apply: apply)
            componentUpdateAvailable = result.updateAvailable
            componentInstallationNeeded = !apply && result.changed && !result.updateAvailable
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
        async let components = try? DailyUpdates.run(apply: false)
        if let result = await components {
            componentUpdateAvailable = result.updateAvailable
            componentInstallationNeeded = result.changed && !result.updateAvailable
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
        guard openingChat == nil, let worktree, let url = codex.newChatURL(in: worktree.url) else { return }
        let request = UUID()
        openingChat = request
        pendingNewChat = nil
        requiresSessionChoice = false
        notice = nil
        chatLaunchStatus = "正在向 Codex 请求新建对话…"
        Task {
            let baseline = try? await codex.sessions(in: worktree.url)
            guard openingChat == request else { return }
            defer { if openingChat == request { openingChat = nil } }
            pendingNewChat = baseline.map {
                PendingCodexChat(worktreeID: worktree.id, existingSessionIDs: Set($0.map(\.id)), openedAt: .now)
            }
            let workspace = NSWorkspace.shared
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
            let appURL = running.first(where: \.isActive)?.bundleURL
                ?? (running.count == 1 ? running.first?.bundleURL : nil)
                ?? workspace.urlForApplication(toOpen: url)
            do {
                guard let appURL else { throw FormSyFailure.message("未找到 Codex 桌面应用。") }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                _ = try await workspace.open([url], withApplicationAt: appURL, configuration: configuration)
                guard openingChat == request else { return }
                if pendingNewChat != nil {
                    chatLaunchStatus = "等待检测 Codex 新会话。请在新聊天中发送第一条消息。"
                } else if baseline == nil {
                    chatLaunchStatus = "已发起新建请求。请在 Codex 确认是新聊天，再回到这里选择会话。"
                }
            } catch {
                guard openingChat == request else { return }
                pendingNewChat = nil
                chatLaunchStatus = nil
                problem = "无法打开 Codex 新对话。请确认 ChatGPT 桌面应用已安装并打开 Codex。"
            }
        }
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

    var webSessionURL: URL? { webSessionURL(view: "reading") }
    var webActivitiesURL: URL? { webSessionURL(view: "activities") }

    var sessionVerification: FormSySessionVerificationResult? {
        guard snapshot?.gitReceipt == sessionVerificationReceipt, account == sessionVerificationAccount else { return nil }
        return sessionVerificationResult
    }

    private var hasSameOriginVerification: Bool {
        guard case .report = sessionVerification, let receipt = snapshot?.gitReceipt,
              let origin = ConnectorSettings.origin(receipt.origin) else { return false }
        return settings.web.isEmpty || ConnectorSettings.origin(settings.web) == origin
    }

    var webCommitsURL: URL? {
        guard hasSameOriginVerification, let receipt = snapshot?.gitReceipt,
              let origin = ConnectorSettings.origin(receipt.origin) else { return nil }
        return origin.appendingPathComponent("projects").appendingPathComponent(receipt.projectID)
            .appendingPathComponent("commits")
    }

    func webCommitURL(_ oid: String) -> URL? {
        guard FormSyService.gitObjectID(oid) || FormSyService.worktreeIdentity(oid) else { return nil }
        return webCommitsURL?.appendingPathComponent(oid)
    }

    func verifySelectedSession() async {
        stage = .web
        guard !verifyingSession, let receipt = snapshot?.gitReceipt, let session, let worktree else { return }
        verifyingSession = true
        defer { verifyingSession = false }
        let currentSettings = settings
        let currentAccount = account
        let result = await currentSettings.service.verifySession(receipt, source: session.id, worktree: worktree.url)
        guard self.worktree?.url == worktree.url, self.session?.id == session.id,
              settings == currentSettings, account == currentAccount,
              snapshot?.gitReceipt == receipt, !Task.isCancelled else { return }
        sessionVerificationReceipt = receipt
        sessionVerificationAccount = currentAccount
        sessionVerificationResult = result
    }

    private func webSessionURL(view: String) -> URL? {
        guard let snapshot, snapshot.serverIngested == "ingested", let projectID = snapshot.projectID,
              let sessionID = snapshot.formsySessionID, let connectionID = snapshot.connectionID,
              let origin = ConnectorSettings.origin(settings.web.isEmpty ? snapshot.serverOrigin ?? settings.server : settings.web) else { return nil }
        let path = origin.appendingPathComponent("projects").appendingPathComponent(projectID)
            .appendingPathComponent("sessions").appendingPathComponent(sessionID)
        var link = URLComponents(url: path, resolvingAgainstBaseURL: false)
        link?.queryItems = [.init(name: "source", value: "native"), .init(name: "connection", value: connectionID),
                            .init(name: "view", value: view)]
        return link?.url
    }

    private var webEvidenceKey: String? {
        guard let snapshot, let link = webSessionURL, let oid = snapshot.gitOID else { return nil }
        return "web:\(link.absoluteString)#\(oid)"
    }

    var webVerified: Bool {
        webEvidenceKey.map { ConnectorSettings.defaults.bool(forKey: $0) } == true || snapshot?.webState == .verified
    }

    var captureAction: CaptureAction {
        guard let data = snapshot else { return .none }
        if data.cliVersion == nil { return .setup }
        if data.captureEnabled == false { return .resume }
        if data.workerState != "running" { return .reconnect }
        if session == nil { return .newChat }
        return data.hasCapturedActivities ? .none : .continueChat
    }

    func link(_ item: LinkStage) -> LinkStatus {
        if item == .capture, recoveringCapture {
            return .init(label: "正在恢复监听", detail: "正在启动本机监听并等待新的采集心跳", tone: .neutral)
        }
        guard let data = snapshot else {
            return LinkStatus(label: "待检查", detail: "选择工作树后读取实际状态", tone: .neutral)
        }
        switch item {
        case .capture:
            switch captureAction {
            case .setup:
                return .init(label: "缺少 CLI", detail: "安装 FormSy CLI 后即可设置本机采集", tone: .warning)
            case .resume:
                if data.workerState == "not_configured" {
                    return .init(label: "采集待设置", detail: "开启全局采集后即可记录 Codex 对话", tone: .warning)
                }
                return .init(label: "已暂停", detail: "开启全局采集后会自动检查新活动", tone: .warning)
            case .reconnect:
                return .init(label: "监听待恢复", detail: "Connector 会自动重试，也可点「重新连接」立即重试", tone: .warning)
            case .newChat:
                return .init(label: "暂无会话", detail: "从当前工作树新建 Codex 对话并发送第一条消息", tone: .neutral)
            case .continueChat:
                return .init(label: "等候活动", detail: "监听正在运行。打开所选对话并发送一条消息", tone: .warning)
            case .none:
                let detail = data.activities.map { "这条会话的 \($0) 条活动已保存在本机" } ?? "这条会话的活动已保存在本机"
                return .init(label: "已有采集", detail: detail, tone: .good)
            }
        case .project:
            if let project = data.projectName ?? data.projectID {
                if data.projectVerified && session == nil { return .init(label: "项目已绑定", detail: project, tone: .good) }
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
            if session == nil { return .init(label: "暂无会话", detail: "选择会话后检查授权", tone: .neutral) }
            guard data.sessionBound, data.projectID != nil else {
                return .init(label: "等待关联", detail: "会话与项目关联后检查授权", tone: .neutral)
            }
            if data.uploadState == "revoked" { return .init(label: "授权已撤销", detail: "如需继续上传，请重新确认上传范围", tone: .warning) }
            if data.uploadEvidenceUnavailable { return .init(label: "授权待读取", detail: "本机采集正在占用状态，保存的回执仍可查看", tone: .neutral) }
            let confirmed = Self.uploadAuthorized(data.uploadState)
            return .init(label: confirmed ? "已有授权" : "待授权", detail: confirmed ? "此会话已有上传范围" : "可按范围选择已采集的活动", tone: confirmed ? .good : .neutral)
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
            if hasSameOriginVerification, case .report(let report) = sessionVerification {
                if let project = report.projectCommits, project.missingCount > 0 {
                    return .init(label: "正式站有缺项", detail: "已核对项目提交首页 \(project.checked) 条，其中 \(project.missingCount) 条有缺项", tone: .warning)
                }
                if report.hasSessionGaps {
                    return .init(label: "正式站有缺项", detail: "当前会话的采集账号、可读轮次或关联提交有缺项", tone: .warning)
                }
                if let project = report.projectCommits, project.pendingCount > 0 {
                    return .init(label: "关联待确认", detail: "已核对项目提交首页，仍有 \(project.pendingCount) 条关联待确认", tone: .warning)
                }
                if report.sessionFullyChecked, let project = report.projectCommits, project.checked > 0, !project.hasMore {
                    return .init(label: "正式站核验通过", detail: "已核验当前会话和项目的 \(project.checked) 条提交", tone: .good)
                }
                return .init(label: "已核对部分数据", detail: "查看快速校验结果和已核对范围", tone: .neutral)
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
