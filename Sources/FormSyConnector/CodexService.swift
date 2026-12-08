import Darwin
import Foundation

struct CodexWorktree: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let branch: String?
}

struct CodexSession: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let cwd: URL
    let updatedAt: Date?
}

struct CodexService {
    private let executable: URL?

    init(executable: URL? = nil) {
        self.executable = executable ?? Self.findExecutable()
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

    func codexWorktrees() async throws -> [CodexWorktree] {
        let candidates = try Self.managedWorktrees(in: FormSyService.codexHome.appendingPathComponent("worktrees", isDirectory: true))
        guard !candidates.isEmpty, executable != nil else { return candidates }
        do {
            return try await withServer { server in
                try candidates.filter { tree in
                    let result = try server.request("thread/attachmentOwner/list", params: [
                        "attachmentType": "worktree", "identityKey": tree.id, "archived": false, "limit": 1,
                    ])
                    guard let owners = result["data"] as? [[String: Any]] else {
                        throw CodexServiceError.invalidResponse
                    }
                    return !owners.isEmpty
                }
            }
        } catch CodexServiceError.rpc(_, -32601) {
            // Earlier Codex builds can still discover Git folders in their managed worktree directory.
            return candidates
        }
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
        let originalPath = worktree.standardizedFileURL.path
        let canonicalPath = Self.directory(originalPath).path
        let paths = canonicalPath == originalPath ? [canonicalPath] : [canonicalPath, originalPath]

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
            do {
                for path in paths {
                    let rows = try server.pages("thread/attachmentOwner/list", params: [
                        "attachmentType": "worktree", "identityKey": path, "archived": false, "limit": 100,
                    ])
                    attachedIds.formUnion(rows.compactMap { $0["threadId"] as? String })
                }
            } catch CodexServiceError.rpc(_, -32601) {
                // Earlier app-server builds support listing by cwd before attachments.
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
                guard let session = Self.session(from: row),
                      session.cwd.path == canonicalPath || attachedIds.contains(session.id) else { continue }
                matches[session.id] = session
            }
            return matches.values.sorted {
                let left = $0.updatedAt ?? .distantPast
                let right = $1.updatedAt ?? .distantPast
                return left == right ? $0.id < $1.id : left > right
            }
        }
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

    private func withServer<Result: Sendable>(_ action: @Sendable @escaping (CodexRPC) throws -> Result) async throws -> Result {
        guard let executable else { throw CodexServiceError.notInstalled }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try action(CodexRPC(executable: executable))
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
        let seconds = row["updatedAt"] as? Double ?? row["createdAt"] as? Double
        return CodexSession(id: id, title: title, cwd: directory(cwd), updatedAt: seconds.map(Date.init(timeIntervalSince1970:)))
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

    init(executable: URL) throws {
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
