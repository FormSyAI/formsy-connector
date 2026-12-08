import CryptoKit
import Darwin
import Foundation

enum FormSyReceiptStore {
    private struct Entry: Codable {
        let version: Int
        let scopeKey: String
        let receipt: FormSyGitReceipt
        let serverConfirmedAt: Date?
    }

    private static let lock = NSLock()

    private static var directory: URL {
        FormSyService.home.appendingPathComponent("Library/Application Support/FormSy Connector/receipts", isDirectory: true)
    }

    static func read(worktree: URL, source: String) -> FormSyGitReceipt? {
        scopeKey(worktree: worktree, source: source).flatMap { entry($0)?.receipt }
    }

    static func hasServerConfirmation(_ receipt: FormSyGitReceipt, worktree: URL, source: String) -> Bool {
        guard let key = scopeKey(worktree: worktree, source: source), let saved = entry(key) else { return false }
        return saved.receipt == receipt && saved.serverConfirmedAt != nil
    }

    // This acknowledges an exact prior Server response. The cache does not authorize a transfer.
    static func confirmServer(_ receipt: FormSyGitReceipt, worktree: URL, source: String) {
        guard let key = scopeKey(worktree: worktree, source: source) else { return }
        lock.withLock {
            guard let saved = entry(key), saved.receipt == receipt, saved.serverConfirmedAt == nil else { return }
            write(Entry(version: 1, scopeKey: key, receipt: receipt, serverConfirmedAt: Date()))
        }
    }

    static func clearServerConfirmation(_ receipt: FormSyGitReceipt, worktree: URL, source: String) {
        guard let key = scopeKey(worktree: worktree, source: source) else { return }
        lock.withLock {
            guard let saved = entry(key), saved.receipt == receipt, saved.serverConfirmedAt != nil else { return }
            write(Entry(version: 1, scopeKey: key, receipt: receipt, serverConfirmedAt: nil))
        }
    }

    static func write(_ receipt: FormSyGitReceipt, worktree: URL, source: String) {
        guard valid(receipt), let key = scopeKey(worktree: worktree, source: source) else { return }
        lock.withLock {
            if let saved = entry(key)?.receipt {
                guard saved != receipt, !sameStream(saved, receipt) || saved.sequence <= receipt.sequence else { return }
            }
            write(Entry(version: 1, scopeKey: key, receipt: receipt, serverConfirmedAt: nil))
        }
    }

    private static func sameStream(_ first: FormSyGitReceipt, _ second: FormSyGitReceipt) -> Bool {
        first.streamID == second.streamID && first.sessionID == second.sessionID && first.connectionID == second.connectionID
            && first.projectID == second.projectID && first.serverID == second.serverID && first.origin == second.origin
    }

    private static func entry(_ key: String) -> Entry? {
        guard attributes(directory, type: .typeDirectory) != nil else { return nil }
        let file = directory.appendingPathComponent(key + ".json")
        guard let info = attributes(file, type: .typeRegular), let size = info[.size] as? Int, (1...8192).contains(size),
              let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.version == 1, entry.scopeKey == key, valid(entry.receipt) else { return nil }
        return entry
    }

    private static func write(_ entry: Entry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let manager = FileManager.default
        let folder = directory
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard attributes(folder, type: .typeDirectory) != nil else { return }
        let staging = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: staging.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        defer { try? manager.removeItem(at: staging) }
        _ = rename(staging.path, folder.appendingPathComponent(entry.scopeKey + ".json").path)
    }

    private static func scopeKey(worktree: URL, source: String) -> String? {
        guard worktree.isFileURL, worktree.host()?.isEmpty != false, worktree.path.hasPrefix("/"),
              FormSyService.identifier(source) else { return nil }
        let path = worktree.resolvingSymlinksInPath().standardizedFileURL.path
        return SHA256.hash(data: Data("\(path)\u{0}\(source)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func valid(_ receipt: FormSyGitReceipt) -> Bool {
        ConnectorSettings.origin(receipt.origin) != nil && UUID(uuidString: receipt.serverID) != nil
            && [receipt.projectID, receipt.connectionID, receipt.sessionID, receipt.streamID].allSatisfy(FormSyService.identifier)
            && FormSyService.gitObjectID(receipt.oid) && receipt.sequence > 0
    }

    private static func attributes(_ url: URL, type: FileAttributeType) -> [FileAttributeKey: Any]? {
        guard let result = try? FileManager.default.attributesOfItem(atPath: url.path), result[.type] as? FileAttributeType == type,
              result[.ownerAccountID] as? UInt32 == geteuid(), let mode = result[.posixPermissions] as? Int, mode & 0o077 == 0
        else { return nil }
        return result
    }
}
