import Foundation
import Darwin

struct CommandOutput {
    let stdout: Data
    let stderr: Data
    let status: Int

    var text: String { String(decoding: stdout, as: UTF8.self) }
}

enum ConnectorError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): message
        }
    }
}

enum CommandRunner {
    static func locate(_ name: String, extra: [URL] = []) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fallback = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = extra + (path + fallback)
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(name) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func run(
        _ executable: URL,
        _ arguments: [String],
        cwd: URL? = nil,
        environment: [String: String] = [:],
        timeout: TimeInterval = 25,
        terminationGrace: TimeInterval = 1
    ) async throws -> CommandOutput {
        let task = Task.detached(priority: .utility) {
            try execute(executable, arguments, cwd: cwd, environment: environment, timeout: timeout, terminationGrace: terminationGrace)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func execute(
        _ executable: URL, _ arguments: [String], cwd: URL?, environment: [String: String],
        timeout: TimeInterval, terminationGrace: TimeInterval
    ) throws -> CommandOutput {
        try Task.checkCancellation()
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("formsy-connector-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }

        let stdout = folder.appendingPathComponent("stdout")
        let stderr = folder.appendingPathComponent("stderr")
        for url in [stdout, stderr] {
            guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ConnectorError.message("无法为本地命令创建临时输出文件。")
            }
        }
        let output = try FileHandle(forWritingTo: stdout)
        defer { try? output.close() }
        let errors = try FileHandle(forWritingTo: stderr)
        defer { try? errors.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        var commandEnvironment = ProcessInfo.processInfo.environment
        for key in ["CODEX_THREAD_ID", "CODEX_TURN_ID", "CODEX_SESSION_ID"] {
            commandEnvironment.removeValue(forKey: key)
        }
        let tools = [manager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
                     "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        commandEnvironment["PATH"] = ([commandEnvironment["PATH"]].compactMap { $0 } + tools).joined(separator: ":")
        commandEnvironment["GIT_TERMINAL_PROMPT"] = "0"
        commandEnvironment.merge(environment) { _, value in value }
        process.environment = commandEnvironment
        try process.run()
        let pid = process.processIdentifier
        let group = getpgid(pid) == pid ? pid : nil
        func isRunning() -> Bool {
            process.isRunning || group.map { kill(-$0, 0) == 0 } == true
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning {
            if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + terminationGrace
                while isRunning() && ProcessInfo.processInfo.systemUptime < grace {
                    Thread.sleep(forTimeInterval: 0.04)
                }
                if isRunning() { kill(group.map { -$0 } ?? pid, SIGKILL) }
                process.waitUntilExit()
                try Task.checkCancellation()
                throw ConnectorError.message("\(executable.lastPathComponent) 执行超时，请稍后重试。")
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        process.waitUntilExit()
        return CommandOutput(stdout: try Data(contentsOf: stdout), stderr: try Data(contentsOf: stderr), status: Int(process.terminationStatus))
    }
}
