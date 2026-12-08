import CryptoKit
import Foundation
import ServiceManagement

struct FormSyProjectScope: Equatable {
    let serverID: String
    let projectID: String

    var tracePreferenceKey: String { "\(serverID):\(projectID)" }
}

struct ConnectorSettings: Equatable {
    static let defaults = UserDefaults(suiteName: preferencesDomain(isolatedHome: FormSyService.isolatedHome)) ?? .standard

    static func preferencesDomain(isolatedHome: URL?) -> String {
        let bundleDomain = "com.formsy.connector"
        guard let isolatedHome else { return bundleDomain }
        let path = isolatedHome.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(bundleDomain).isolated.\(digest)"
    }

    var repositoryPath = ""
    var worktreePath = ""
    var server = ""
    var web = ""
    var traceConnections: [String: String] = [:]
    var legacyTraceConnectionID = ""

    init() {
        let defaults = Self.defaults
        repositoryPath = defaults.string(forKey: "repositoryPath") ?? ""
        worktreePath = defaults.string(forKey: "worktreePath") ?? ""
        server = defaults.string(forKey: "server") ?? ""
        web = defaults.string(forKey: "web") ?? ""
        traceConnections = defaults.dictionary(forKey: "projectTraceConnectionIDs") as? [String: String] ?? [:]
        legacyTraceConnectionID = defaults.string(forKey: "traceConnectionID") ?? ""
    }

    var allowLoopbackHTTP: Bool { Self.origin(server)?.scheme == "http" }

    var service: FormSyService { FormSyService(server: server, allowLoopbackHTTP: allowLoopbackHTTP) }

    func save() {
        let defaults = Self.defaults
        defaults.set(repositoryPath, forKey: "repositoryPath")
        defaults.set(worktreePath, forKey: "worktreePath")
        defaults.set(server, forKey: "server")
        defaults.set(web, forKey: "web")
        defaults.set(traceConnections, forKey: "projectTraceConnectionIDs")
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
        if let connection = value("--trace-connection"), FormSyService.identifier(connection) { legacyTraceConnectionID = connection }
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

    static func run(apply: Bool) async throws -> FormSyUpdateResult {
        try await FormSyService().installOrUpdate(apply: apply)
    }

    static func scheduled() async {
        guard ConnectorSettings.defaults.bool(forKey: "autoUpdatesRequested") else { return }
        let result: String
        do {
            result = try await run(apply: true).summary
        } catch {
            result = error.localizedDescription
        }
        ConnectorSettings.defaults.set(Date(), forKey: "lastDailyUpdate")
        ConnectorSettings.defaults.set(result, forKey: "lastDailyResult")
    }
}
