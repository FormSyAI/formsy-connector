import Darwin
import Foundation

struct CodexWorktree: Identifiable, Hashable, Codable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let branch: String?
}

struct CodexWorktreeProject: Identifiable, Sendable {
    let id: String
    let name: String
    let root: URL
    let worktrees: [CodexWorktree]
}

struct CodexSession: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let cwd: URL
    let updatedAt: Date?
    let createdAt: Date?
}

struct CodexService {
    private let executable: URL?
    let managedWorktreeDirectory: URL

    init(executable: URL? = nil,
         managedWorktreeDirectory: URL = FormSyService.codexHome.appendingPathComponent("worktrees", isDirectory: true)) {
        self.executable = executable ?? Self.findExecutable()
        self.managedWorktreeDirectory = managedWorktreeDirectory
    }

    var isInstalled: Bool { executable != nil }

    func worktrees(in repository: URL) async throws -> [CodexWorktree] {
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let result = try await CommandRunner.run(git, ["worktree", "list", "--porcelain", "-z"], cwd: repository)
        guard result.status == 0 else { throw CodexServiceError.gitWorktreesUnavailable }

        let fields = String(decoding: result.stdout, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
        return fields.split(whereSeparator: \.isEmpty).compactMap { entry in
            guard let path = entry.first, path.hasPrefix("worktree "),
                  !entry.contains(where: { $0 == "bare" || $0.hasPrefix("prunable") }) else { return nil }
            let folder = Self.directory(String(path.dropFirst("worktree ".count)))
            let branchPrefix = "branch refs/heads/"
            let branch = entry.first(where: { $0.hasPrefix(branchPrefix) }).map { String($0.dropFirst(branchPrefix.count)) }
            return CodexWorktree(url: folder, name: folder.lastPathComponent, branch: branch)
        }
    }

    func codexWorktreeProjects() async throws -> [CodexWorktreeProject] {
        let candidates = try Self.managedWorktrees(in: managedWorktreeDirectory)
        guard !candidates.isEmpty else { return [] }
        return try await withServer(experimental: true) { server in
            let projects = try server.pages("project/list", params: ["sortKey": "position", "limit": 100])
                .compactMap { row -> (id: String, name: String, roots: Set<String>)? in
                    guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
                    let roots = (row["roots"] as? [[String: Any]] ?? []).compactMap { root -> String? in
                        guard let path = root["path"] as? String, path.hasPrefix("/") else { return nil }
                        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
                    }
                    return (id, name, Set(roots))
                }
            var owners: [String: Set<String>] = [:]
            for tree in candidates {
                owners[tree.id] = try Self.worktreeOwners(in: Self.appServerPaths(for: tree.url), using: server)
            }
            let threadIDs = Set(owners.values.flatMap { $0 }).sorted()
            var membership: [String: String] = [:]
            for start in stride(from: 0, to: threadIDs.count, by: 100) {
                let batch = Array(threadIDs[start..<min(start + 100, threadIDs.count)])
                let rows = try server.pages("thread/list", params: [
                    "includedThreadIds": batch, "modelProviders": [], "useStateDbOnly": true, "limit": 100,
                ])
                for row in rows {
                    if let thread = row["id"] as? String, let project = row["projectId"] as? String {
                        membership[thread] = project
                    }
                }
            }

            var groups: [String: (position: Int, name: String, root: URL, worktrees: [CodexWorktree])] = [:]
            for tree in candidates {
                guard let ownerIDs = owners[tree.id], !ownerIDs.isEmpty else { continue }
                let root = Self.linkedRepositoryRoot(of: tree) ?? tree.url
                let reportedProjects = Set(ownerIDs.compactMap { membership[$0] })
                let assigned = projects.indices.filter { reportedProjects.contains(projects[$0].id) }
                let matchingRoot = projects.indices.filter { projects[$0].roots.contains(root.path) }
                let assignedWithRoot = assigned.filter { matchingRoot.contains($0) }
                let projectIndex = (assigned.count == 1 ? assigned.first : nil)
                    ?? (assignedWithRoot.count == 1 ? assignedWithRoot.first : nil)
                    ?? (assigned.isEmpty && matchingRoot.count == 1 ? matchingRoot.first : nil)
                let project = projectIndex.map { projects[$0] }
                let name = project?.name ?? "未归入 Codex 项目 · \(root.lastPathComponent)"
                let id = "\(project?.id ?? "unassigned"):\(root.path)"
                groups[id, default: (projectIndex ?? projects.count, name, root, [])].worktrees.append(tree)
            }
            return groups.sorted { lhs, rhs in
                if lhs.value.position != rhs.value.position { return lhs.value.position < rhs.value.position }
                return lhs.key < rhs.key
            }.map { id, group in
                CodexWorktreeProject(id: id, name: group.name, root: group.root, worktrees: group.worktrees)
            }
        }
    }

    // Read the managed worktree's pointer without accessing the project repository.
    private static func linkedRepositoryRoot(of tree: CodexWorktree) -> URL? {
        let marker = tree.url.appendingPathComponent(".git")
        guard let info = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: marker) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), data.count < 4096,
              let line = String(data: data, encoding: .utf8), line.hasPrefix("gitdir: ") else { return nil }
        let target = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let gitDirectory = URL(fileURLWithPath: target, isDirectory: true, relativeTo: tree.url).standardizedFileURL
        let worktrees = gitDirectory.deletingLastPathComponent()
        let common = worktrees.deletingLastPathComponent()
        guard worktrees.lastPathComponent == "worktrees", common.lastPathComponent == ".git" else { return nil }
        return common.deletingLastPathComponent()
    }

    private static func managedWorktrees(in root: URL) throws -> [CodexWorktree] {
        let files = FileManager.default
        guard files.fileExists(atPath: root.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        func directories(in folder: URL) throws -> [URL] {
            try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
                .filter { child in
                    guard let info = try? child.resourceValues(forKeys: keys) else { return false }
                    return info.isDirectory == true && info.isSymbolicLink != true
                }
        }

        var candidates: [CodexWorktree] = []
        for folder in try directories(in: root) {
            let family = files.fileExists(atPath: folder.appendingPathComponent(".git").path)
                ? [folder] : (try? directories(in: folder)) ?? []
            for child in family where files.fileExists(atPath: child.appendingPathComponent(".git").path) {
                let url = directory(child.path)
                candidates.append(.init(url: url, name: url.lastPathComponent, branch: nil))
            }
        }
        return candidates.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func sessions(in worktree: URL) async throws -> [CodexSession] {
        let canonicalPath = Self.directory(worktree.path).path
        let paths = Self.appServerPaths(for: worktree)

        return try await withServer { server in
            let filters: [String: Any] = [
                "sortKey": "updated_at",
                "modelProviders": [],
                "sourceKinds": ["cli", "vscode", "appServer", "exec", "unknown"],
                "useStateDbOnly": true,
                "limit": 100,
            ]
            var pathFilters = filters
            pathFilters["cwd"] = paths
            let directRows = try server.pages("thread/list", params: pathFilters)
            var attachedIds = Set<String>()
            var attachmentLookupAvailable = true
            do {
                attachedIds = try Self.worktreeOwners(in: paths, using: server)
            } catch CodexServiceError.rpc(_, -32601) {
                // Earlier app-server builds support listing by cwd before attachments.
                attachmentLookupAvailable = false
            }

            var rows = directRows
            let knownIds = Set(directRows.compactMap { $0["id"] as? String })
            let missing = Array(attachedIds.subtracting(knownIds)).sorted()
            for start in stride(from: 0, to: missing.count, by: 100) {
                var attachmentFilters = filters
                attachmentFilters["includedThreadIds"] = Array(missing[start..<min(start + 100, missing.count)])
                rows += try server.pages("thread/list", params: attachmentFilters)
            }

            var matches: [String: CodexSession] = [:]
            for row in rows {
                guard let session = Self.session(from: row) else { continue }
                if !attachedIds.contains(session.id) {
                    guard session.cwd.path == canonicalPath else { continue }
                    if attachmentLookupAvailable {
                        do {
                            let attachments = try server.pages("thread/attachment/list", params: ["threadId": session.id, "limit": 100])
                            let worktrees = attachments.compactMap { row in
                                row["attachmentType"] as? String == "worktree" ? row["identityKey"] as? String : nil
                            }
                            if !worktrees.isEmpty, !worktrees.contains(where: paths.contains) { continue }
                        } catch CodexServiceError.rpc(_, -32601) {
                            attachmentLookupAvailable = false
                        }
                    }
                }
                matches[session.id] = session
            }
            return matches.values.sorted {
                let left = $0.updatedAt ?? .distantPast
                let right = $1.updatedAt ?? .distantPast
                return left == right ? $0.id < $1.id : left > right
            }
        }
    }

    private static func appServerPaths(for worktree: URL) -> [String] {
        let canonical = directory(worktree.path).path
        var paths = [canonical]
        if worktree.path != canonical { paths.append(worktree.path) }
        // Foundation omits macOS's /private prefix while Codex attachment keys can retain it.
        if let resolved = realpath(canonical, nil) {
            defer { free(resolved) }
            let physical = String(cString: resolved)
            if !paths.contains(physical) { paths.append(physical) }
        }
        return paths
    }

    private static func worktreeOwners(in paths: [String], using server: CodexRPC) throws -> Set<String> {
        var owners = Set<String>()
        for path in paths {
            let rows = try server.pages("thread/attachmentOwner/list", params: [
                "attachmentType": "worktree", "identityKey": path, "archived": false, "limit": 100,
            ])
            owners.formUnion(rows.compactMap { $0["threadId"] as? String })
        }
        return owners
    }

    func rename(_ session: CodexSession, to title: String) async throws {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { throw CodexServiceError.emptyTitle }

        try await withServer { server in
            _ = try server.request("thread/name/set", params: ["threadId": session.id, "name": newTitle])
            let result = try server.request("thread/read", params: ["threadId": session.id, "includeTurns": false])
            guard let thread = result["thread"] as? [String: Any], thread["id"] as? String == session.id,
                  thread["name"] as? String == newTitle else { throw CodexServiceError.titleNotConfirmed }
        }
    }

    func newChatURL(in worktree: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/new"
        components.queryItems = [URLQueryItem(name: "path", value: Self.directory(worktree.path).path)]
        return components.url
    }

    func chatURL(for session: CodexSession) -> URL? {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/\(session.id)"
        return components.url
    }

    private func withServer<Result: Sendable>(experimental: Bool = false,
                                              _ action: @Sendable @escaping (CodexRPC) throws -> Result) async throws -> Result {
        guard let executable else { throw CodexServiceError.notInstalled }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try action(CodexRPC(executable: executable, experimental: experimental))
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func findExecutable() -> URL? {
        if let url = CommandRunner.locate("codex") { return url }
        let homes = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        let bundledPaths = [
            "ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "Codex.app/Contents/Resources/codex",
        ]
        return homes.lazy.flatMap { home in bundledPaths.map { home.appendingPathComponent($0) } }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func directory(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func session(from row: [String: Any]) -> CodexSession? {
        guard row["ephemeral"] as? Bool != true,
              let id = row["id"] as? String, !id.isEmpty,
              let cwd = row["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preview = (row["preview"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let title = name.isEmpty ? (preview.isEmpty ? "未命名会话 · \(id.prefix(8))" : String(preview.prefix(120))) : name
        let created = row["createdAt"] as? Double
        let updated = row["updatedAt"] as? Double ?? created
        return CodexSession(id: id, title: title, cwd: directory(cwd),
                            updatedAt: updated.map(Date.init(timeIntervalSince1970:)),
                            createdAt: created.map(Date.init(timeIntervalSince1970:)))
    }
}

private enum CodexServiceError: LocalizedError {
    case notInstalled, gitWorktreesUnavailable, emptyTitle, titleNotConfirmed, connectionClosed, timedOut, invalidResponse
    case rpc(String, Int)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "找不到 Codex CLI。请先安装 ChatGPT 桌面应用或 Codex CLI。"
        case .gitWorktreesUnavailable: "无法读取 Git 工作树。请选择本地 Git 仓库。"
        case .emptyTitle: "会话标题不能为空。"
        case .titleNotConfirmed: "Codex 尚未确认新标题。请刷新会话列表。"
        case .connectionClosed: "Codex App Server 已关闭连接。"
        case .timedOut: "读取 Codex 会话服务超时。"
        case .invalidResponse: "Codex 会话服务返回了无法识别的结果。"
        case let .rpc(method, code): "Codex 会话服务操作失败（\(method)，\(code)）。"
        }
    }
}

private final class CodexRPC {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let deadline = ProcessInfo.processInfo.systemUptime + 25
    private var pending = Data()
    private var nextId = 0

    init(executable: URL, experimental: Bool) throws {
        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        for key in ["CODEX_THREAD_ID", "CODEX_TURN_ID", "CODEX_SESSION_ID"] {
            environment.removeValue(forKey: key)
        }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            _ = try request("initialize", params: [
                "clientInfo": ["name": "formsy_connector", "title": "FormSy Connector", "version": "0.1.0"],
                "capabilities": ["experimentalApi": experimental],
            ])
            try send(["method": "initialized"])
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func pages(_ method: String, params: [String: Any]) throws -> [[String: Any]] {
        var requestParams = params
        var rows: [[String: Any]] = []
        var seenCursors = Set<String>()
        while true {
            let result = try request(method, params: requestParams)
            guard let page = result["data"] as? [[String: Any]] else { throw CodexServiceError.invalidResponse }
            rows += page
            guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else { return rows }
            guard seenCursors.insert(cursor).inserted else { throw CodexServiceError.invalidResponse }
            requestParams["cursor"] = cursor
        }
    }

    func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
        nextId += 1
        let id = nextId
        try send(["id": id, "method": method, "params": params])
        while true {
            let line = try readLine()
            guard let frame = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], frame["id"] as? Int == id else { continue }
            if let error = frame["error"] as? [String: Any], let code = error["code"] as? Int {
                throw CodexServiceError.rpc(method, code)
            }
            guard let result = frame["result"] as? [String: Any] else { throw CodexServiceError.invalidResponse }
            return result
        }
    }

    private func send(_ message: [String: Any]) throws {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw CodexServiceError.timedOut }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func readLine() throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw CodexServiceError.timedOut }
            if let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                return line
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let availability = poll(&descriptor, 1, Int32(min(250, (remaining * 1000).rounded(.up))))
            if availability == 0 { continue }
            if availability < 0 && errno == EINTR { continue }
            guard availability > 0 else { throw CodexServiceError.connectionClosed }

            var bytes = [UInt8](repeating: 0, count: 16_384)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw CodexServiceError.connectionClosed }
            pending.append(contentsOf: bytes.prefix(count))
            guard pending.count <= 32 * 1024 * 1024 else { throw CodexServiceError.invalidResponse }
        }
    }

    private func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? output.fileHandleForReading.close()
    }
}
