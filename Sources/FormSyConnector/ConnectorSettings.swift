import Foundation
import ServiceManagement

struct ConnectorSettings: Equatable {
    static let defaults = UserDefaults(suiteName: "com.formsy.connector") ?? .standard

    var repositoryPath = ""
    var worktreePath = ""
    var server = ""
    var web = ""
    var traceConnectionID = ""

    init() {
        let defaults = Self.defaults
        repositoryPath = defaults.string(forKey: "repositoryPath") ?? ""
        worktreePath = defaults.string(forKey: "worktreePath") ?? ""
        server = defaults.string(forKey: "server") ?? ""
        web = defaults.string(forKey: "web") ?? ""
        traceConnectionID = defaults.string(forKey: "traceConnectionID") ?? ""
    }

    var allowLoopbackHTTP: Bool { Self.origin(server)?.scheme == "http" }

    var service: FormSyService { FormSyService(server: server, allowLoopbackHTTP: allowLoopbackHTTP) }

    func save() {
        let defaults = Self.defaults
        defaults.set(repositoryPath, forKey: "repositoryPath")
        defaults.set(worktreePath, forKey: "worktreePath")
        defaults.set(server, forKey: "server")
        defaults.set(web, forKey: "web")
        defaults.set(traceConnectionID, forKey: "traceConnectionID")
    }

    static func origin(_ string: String) -> URL? {
        guard let url = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path) else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url.url
        case "http" where ["127.0.0.1", "::1", "[::1]"].contains(host): return url.url
        default: return nil
        }
    }

    mutating func applyArguments(_ arguments: [String]) {
        func value(_ option: String) -> String? {
            guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        if let path = value("--worktree"), path.hasPrefix("/") {
            if path != worktreePath || repositoryPath.isEmpty { repositoryPath = path }
            worktreePath = path
        }
        if let url = value("--server").flatMap(Self.origin) { server = url.absoluteString }
        if let url = value("--web").flatMap(Self.origin) { web = url.absoluteString }
        if let connection = value("--trace-connection"), FormSyService.identifier(connection) { traceConnectionID = connection }
    }
}

enum DailyUpdates {
    static let label = "com.formsy.connector.updates"
    static var agent: SMAppService { .agent(plistName: "\(label).plist") }

    static var status: String {
        switch agent.status {
        case .enabled: "每天 08:00 · 已启用"
        case .requiresApproval: "等待 macOS 批准后台运行"
        case .notRegistered: "未启用"
        case .notFound: "当前应用包没有更新服务"
        @unknown default: "系统状态未知"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        let service = agent
        if enabled {
            if service.status == .notRegistered || service.status == .notFound { try service.register() }
        } else if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
        ConnectorSettings.defaults.set(enabled, forKey: "autoUpdatesRequested")
    }

    static func run(settings: ConnectorSettings, apply: Bool) async throws -> FormSyUpdateResult {
        let worktree = settings.worktreePath.isEmpty ? nil : URL(fileURLWithPath: settings.worktreePath, isDirectory: true)
        return try await settings.service.installOrUpdate(worktree: worktree, apply: apply)
    }

    static func scheduled() async {
        guard ConnectorSettings.defaults.bool(forKey: "autoUpdatesRequested") else { return }
        let result: String
        do {
            result = try await run(settings: ConnectorSettings(), apply: true).summary
        } catch {
            result = error.localizedDescription
        }
        ConnectorSettings.defaults.set(Date(), forKey: "lastDailyUpdate")
        ConnectorSettings.defaults.set(result, forKey: "lastDailyResult")
    }
}
