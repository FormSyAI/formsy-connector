import Foundation

final class RepositoryAccess {
    private let defaults: UserDefaults
    private let key = "repositoryAccessBookmarks"
    private var active: [String: URL] = [:]

    init(defaults: UserDefaults = ConnectorSettings.defaults) {
        self.defaults = defaults
    }

    deinit {
        for folder in active.values { folder.stopAccessingSecurityScopedResource() }
    }

    func remember(_ folder: URL) {
        let path = canonicalPath(folder)
        guard let data = try? folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]) else { return }
        var bookmarks = defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
        bookmarks[path] = data
        defaults.set(bookmarks, forKey: key)
        restore(folder)
    }

    @discardableResult
    func restore(_ folder: URL) -> Bool {
        let path = canonicalPath(folder)
        if active[path] != nil { return true }
        guard let data = defaults.dictionary(forKey: key)?[path] as? Data else { return false }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
              canonicalPath(resolved) == path, resolved.startAccessingSecurityScopedResource() else { return false }
        active[path] = resolved
        if stale { remember(resolved) }
        return true
    }

    private func canonicalPath(_ folder: URL) -> String {
        folder.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
