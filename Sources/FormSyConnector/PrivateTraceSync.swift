import Darwin
import Foundation
import OSLog
import ServiceManagement

struct PrivateTraceGrant: Equatable {
    let project: FormSyProjectScope
    let connection: String
    let worktreeID: String
    let revision: String

    init?(_ status: FormSyService.JSON, source: String, configuredConnections: [String: String]) {
        guard status["upload_revoked"] as? Bool == false, status["requires_reauthorization"] as? Int == 0,
              let consent = status["consent"] as? FormSyService.JSON,
              consent["source_session_id"] as? String == source, consent["tool_upload"] as? Bool == false,
              let revision = consent["revision"] as? String, UUID(uuidString: revision) != nil,
              let scope = status["consent_scope"] as? FormSyService.JSON,
              let server = scope["server_id"] as? String, let projectID = scope["project_id"] as? String,
              let connection = scope["connection_id"] as? String, let worktree = scope["worktree_id"] as? String,
              UUID(uuidString: server) != nil, FormSyService.identifier(projectID),
              FormSyService.identifier(connection), FormSyService.worktreeIdentity(worktree) else { return nil }
        let project = FormSyProjectScope(serverID: server, projectID: projectID)
        guard configuredConnections[project.tracePreferenceKey] == connection,
              FormSyService.matchesUploadConsent(status, serverID: server, projectID: projectID,
                                                 connectionID: connection, worktreeID: worktree) else { return nil }
        self.project = project
        self.connection = connection
        self.worktreeID = worktree
        self.revision = revision
    }
}

enum PrivateTraceSync {
    static let label = "com.formsy.connector.trace-sync"
    private static let log = Logger(subsystem: "com.formsy.connector", category: "private-trace-sync")
    @MainActor private static var attemptedRegistration = false
    static var agent: SMAppService { .agent(plistName: "\(label).plist") }

    private static var directory: URL {
        FormSyService.home.appendingPathComponent("Library/Application Support/FormSy Connector/private-trace-sync",
                                                 isDirectory: true)
    }

    private static var scheduledStart: URL { directory.appendingPathComponent("scheduled-start") }

    static func canUseBackgroundAgent(_ status: SMAppService.Status, lastStart: Date?, now: Date = .now) -> Bool {
        guard status == .enabled, let lastStart else { return false }
        return (0...150).contains(now.timeIntervalSince(lastStart))
    }

    private static func canUseBackgroundAgent(_ status: SMAppService.Status) -> Bool {
        canUseBackgroundAgent(status, lastStart: FileStamp(scheduledStart).date)
    }

    static func runScheduled() async {
        if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try Data().write(to: scheduledStart, options: .atomic)
            } catch {
                log.error("Could not record Private Trace agent startup.")
            }
        }
        await run()
    }

    static var status: String {
        let state = agent.status
        if canUseBackgroundAgent(state) { return "后台每分钟检查 · 已确认启动" }
        if state == .requiresApproval { return "窗口打开期间同步 · 等待 macOS 批准后台运行" }
        if state == .enabled { return "窗口打开期间同步 · 等待确认后台启动" }
        return "窗口打开期间同步"
    }

    @MainActor static func runWhileOpen() async {
        while !Task.isCancelled {
            let service = agent
            let status = service.status
            if !attemptedRegistration, FormSyService.isolatedHome == nil,
               !ConnectorSettings().traceConnections.isEmpty, status == .notRegistered || status == .notFound {
                attemptedRegistration = true
                do {
                    try service.register()
                } catch {
                    let failure = error as NSError
                    log.error("Private Trace agent registration failed (\(failure.domain, privacy: .public), \(failure.code)).")
                }
            }
            if !canUseBackgroundAgent(service.status) { await run() }
            do { try await Task.sleep(for: .seconds(60)) }
            catch { return }
        }
    }

    struct Candidate {
        let source: String
        let worktree: URL
        let accessLocation: URL
        let collected: [Int]

        var key: String { "\(source):\(worktree.path)" }
    }

    struct FileStamp: Codable, Equatable {
        let date: Date?
        let size: Int?

        init(_ url: URL) {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            date = values?.contentModificationDate
            size = values?.fileSize
        }
    }

    struct Watermark: Codable, Equatable {
        let collected: [Int]
        let files: [FileStamp]
        let server: String
        let connections: [String: String]
    }

    struct Attempt: Codable {
        let watermark: Watermark
        let checkedAt: Date
        let retryAt: Date?

        func isDue(for current: Watermark, at now: Date) -> Bool {
            if let retryAt { return now >= retryAt }
            return watermark != current
        }
    }

    private static func captureConfig() -> FormSyService.JSON? {
        guard let data = try? Data(contentsOf: FormSyService.captureConfig),
              let config = try? FormSyService.document(data),
              config["mode"] as? String == "global_local", config["disabled"] as? Bool != true else { return nil }
        return config
    }

    private static func groups(_ defaults: UserDefaults) -> [ConnectorWorktreeGroup] {
        guard let data = defaults.data(forKey: "repositoryWorktreeGroups") else { return [] }
        return (try? JSONDecoder().decode([ConnectorWorktreeGroup].self, from: data)) ?? []
    }

    static func candidates(in status: FormSyService.JSON, groups: [ConnectorWorktreeGroup],
                           untracked: Set<String>) -> [Candidate] {
        guard status["schema_version"] as? Int == 1, let sessions = status["sessions"] as? [String: FormSyService.JSON] else { return [] }
        var groupsByPath: [String: [(URL, URL)]] = [:]
        for group in groups {
            let targets = group.worktrees.filter { !untracked.contains($0.id) }
                .map { ($0.url, group.root) }
            for path in Set([group.root.path] + group.worktrees.map(\.id)) {
                groupsByPath[path, default: []].append(contentsOf: targets)
            }
        }
        return sessions.flatMap { source, row -> [Candidate] in
            guard FormSyService.identifier(source), row["source_session_id"] as? String == source,
                  let repository = row["repository"] as? String, let targets = groupsByPath[repository] else { return [] }
            let collected = ["offset", "activities", "commit_relations", "context_revision"].map { row[$0] as? Int ?? 0 }
            return targets.map { Candidate(source: source, worktree: $0.0, accessLocation: $0.1, collected: collected) }
        }
    }

    private static func stillAllows(_ grant: PrivateTraceGrant, _ candidate: Candidate, server: String) -> Bool {
        let defaults = ConnectorSettings.defaults
        let settings = ConnectorSettings()
        guard settings.server == server, settings.traceConnections[grant.project.tracePreferenceKey] == grant.connection,
              !(defaults.stringArray(forKey: "untrackedWorktreeIDs") ?? []).contains(candidate.worktree.path),
              captureConfig() != nil else { return false }
        return groups(defaults).contains { group in group.worktrees.contains { $0.url == candidate.worktree } }
    }

    private static func watermark(_ candidate: Candidate, settings: ConnectorSettings) -> Watermark? {
        guard let path = try? FormSyService.statePath(candidate.source) else { return nil }
        let state = URL(fileURLWithPath: path, isDirectory: true)
        let stamps = ["state.json", "native.sqlite", "native.sqlite-wal"].map { FileStamp(state.appendingPathComponent($0)) }
        guard stamps.first?.date != nil else { return nil }
        return Watermark(collected: candidate.collected, files: stamps, server: settings.server,
                         connections: settings.traceConnections)
    }

    private static func readBounded(_ url: URL, limit: Int) -> Data? {
        guard let input = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? input.close() }
        guard let bytes = try? input.read(upToCount: limit + 1), bytes.count <= limit else { return nil }
        return bytes
    }

    static func run() async {
        let defaults = ConnectorSettings.defaults
        let settings = ConnectorSettings()
        guard !settings.traceConnections.isEmpty, let config = captureConfig(),
              let root = config["runtime_root"] as? String, root.hasPrefix("/") else { return }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return }
        let lock = open(directory.appendingPathComponent("run.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }

        guard let bytes = readBounded(URL(fileURLWithPath: root).appendingPathComponent("status.json"), limit: 4 * 1024 * 1024),
              let snapshot = try? FormSyService.document(bytes) else { return }
        let candidates = candidates(in: snapshot, groups: groups(defaults),
                                    untracked: Set(defaults.stringArray(forKey: "untrackedWorktreeIDs") ?? []))
        guard !candidates.isEmpty else { return }
        let cache = directory.appendingPathComponent("watermarks.json")
        let existing = readBounded(cache, limit: 4 * 1024 * 1024).flatMap { try? JSONDecoder().decode([String: Attempt].self, from: $0) } ?? [:]
        let keys = Set(candidates.map(\.key))
        var attempts = existing.filter { keys.contains($0.key) }
        let ordered = candidates.sorted {
            let left = existing[$0.key]?.checkedAt ?? .distantPast
            let right = existing[$1.key]?.checkedAt ?? .distantPast
            return left == right ? $0.key < $1.key : left < right
        }
        let access = RepositoryAccess()
        var visited = Set<String>()
        let started = Date()
        var inspected = 0
        for candidate in ordered {
            guard !Task.isCancelled, inspected < 32, Date().timeIntervalSince(started) < 25 else { break }
            guard visited.insert(candidate.key).inserted, let before = watermark(candidate, settings: settings),
                  attempts[candidate.key]?.isDue(for: before, at: Date()) != false else { continue }
            inspected += 1
            access.restore(candidate.accessLocation)
            access.restore(candidate.worktree)
            do {
                let result = try await settings.service.syncAuthorizedPrivateTrace(
                    worktree: candidate.worktree, source: candidate.source, configuredConnections: settings.traceConnections
                ) { grant in
                    stillAllows(grant, candidate, server: settings.server)
                }
                let now = Date()
                // Keep the original collected watermark so events arriving during
                // the command remain eligible next time. The file stamp includes our queue writes.
                let after = watermark(candidate, settings: settings) ?? before
                let moreHistory = result?.status == "history_pending"
                attempts[candidate.key] = Attempt(watermark: after, checkedAt: now,
                                                  retryAt: moreHistory ? now.addingTimeInterval(60) : nil)
                if result != nil { break }
            } catch is CancellationError {
                break
            } catch {
                let now = Date()
                attempts[candidate.key] = Attempt(watermark: before, checkedAt: now, retryAt: now.addingTimeInterval(120))
            }
        }
        if let data = try? JSONEncoder().encode(attempts) { try? data.write(to: cache, options: .atomic) }
    }
}
