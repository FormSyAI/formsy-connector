import CryptoKit
import Darwin
import Foundation
import Security

struct AppUpdate: Sendable {
    let version: String
    let releaseURL: URL
    fileprivate let archiveURL: URL
    fileprivate let bytes: Int
    fileprivate let sha256: String
}

struct AppUpdateInstallation {
    let applicationURL: URL
    fileprivate let previousApplication: URL
    fileprivate let installedIdentity: AppDirectoryIdentity
    fileprivate let previousIdentity: AppDirectoryIdentity

    func finish() throws {
        guard try AppDirectoryIdentity(applicationURL) == installedIdentity,
              try AppDirectoryIdentity(previousApplication) == previousIdentity else {
            throw ConnectorError.message("应用安装目录已变化。请检查保留的更新备份。")
        }
        try FileManager.default.removeItem(at: previousApplication.deletingLastPathComponent())
    }

    func rollback() throws {
        guard try AppDirectoryIdentity(applicationURL) == installedIdentity,
              try AppDirectoryIdentity(previousApplication) == previousIdentity else {
            throw ConnectorError.message("应用安装目录已变化。请检查保留的更新备份。")
        }
        try AppDirectoryIdentity.swap(applicationURL, previousApplication)
        try FileManager.default.removeItem(at: previousApplication.deletingLastPathComponent())
    }
}

struct AppUpdateService {
    private static let releaseEndpoint = URL(string: "https://api.github.com/repos/FormSyAI/formsy-connector/releases/latest")!
    private static let releasePage = URL(string: "https://github.com/FormSyAI/formsy-connector/releases")!
    private static let bundleID = "com.formsy.connector"
    private static let appArchiveItem = "FormSy Connector.app"
    private static let maxArchiveSize = 256 * 1024 * 1024
    private static let downloadHosts: Set<String> = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
    #if arch(arm64)
    static let architecture = "arm64"
    private static let cpuType = Int(CPU_TYPE_ARM64)
    #else
    static let architecture = "x86_64"
    private static let cpuType = Int(CPU_TYPE_X86_64)
    #endif

    func availableUpdate() async throws -> AppUpdate? {
        guard Bundle.main.bundleIdentifier == Self.bundleID,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        var request = URLRequest(url: Self.releaseEndpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FormSy-Connector/\(version)", forHTTPHeaderField: "User-Agent")
        let session = Self.session(hosts: ["api.github.com"])
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == Self.releaseEndpoint else {
            throw ConnectorError.message("应用更新服务地址无法验证。")
        }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 429 || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            return try await Self.updateDuringRateLimit(installedVersion: version)
        }
        guard http.statusCode == 200, data.count <= 2 * 1024 * 1024 else {
            throw ConnectorError.message("未能检查应用更新，请稍后重试。")
        }
        return try Self.releaseOffer(data: data, installedVersion: version, architecture: Self.architecture)
    }

    static func releaseOffer(data: Data, installedVersion: String, architecture: String) throws -> AppUpdate? {
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let state: String
                let size: Int
                let digest: String?
                let browser_download_url: URL
            }
            let tag_name: String
            let draft: Bool
            let prerelease: Bool
            let assets: [Asset]
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease,
              let current = versionParts(installedVersion), let candidate = versionParts(release.tag_name),
              current.lexicographicallyPrecedes(candidate) else { return nil }
        let version = candidate.map(String.init).joined(separator: ".")
        let downloadFolder = releasePage.appendingPathComponent("download").appendingPathComponent(release.tag_name)
        for name in archiveNames(architecture) {
            let expectedURL = downloadFolder.appendingPathComponent(name)
            guard let asset = release.assets.first(where: { $0.name == name }), asset.state == "uploaded",
                  (1...maxArchiveSize).contains(asset.size), asset.browser_download_url == expectedURL,
                  let digest = asset.digest, digest.hasPrefix("sha256:"), validDigest(digest.dropFirst(7)) else { continue }
            return AppUpdate(version: version, releaseURL: releasePage.appendingPathComponent("tag").appendingPathComponent(release.tag_name),
                             archiveURL: expectedURL, bytes: asset.size, sha256: String(digest.dropFirst(7)))
        }
        return nil
    }

    private static func updateDuringRateLimit(installedVersion: String) async throws -> AppUpdate? {
        let session = session(hosts: downloadHosts)
        defer { session.finishTasksAndInvalidate() }
        var latest = URLRequest(url: releasePage.appendingPathComponent("latest"))
        latest.httpMethod = "HEAD"
        let (_, reply) = try await session.data(for: latest)
        guard let http = reply as? HTTPURLResponse, http.statusCode == 200,
              let page = http.url, trustedURL(page, hosts: ["github.com"]) else {
            throw ConnectorError.message("GitHub 限制了应用更新查询，请稍后重试。")
        }
        if page == releasePage { return nil }
        let tag = page.lastPathComponent
        guard page == releasePage.appendingPathComponent("tag").appendingPathComponent(tag),
              let current = versionParts(installedVersion), let candidate = versionParts(tag),
              current.lexicographicallyPrecedes(candidate) else { return nil }
        let folder = releasePage.appendingPathComponent("download").appendingPathComponent(tag)
        for name in archiveNames(architecture) {
            let archive = folder.appendingPathComponent(name)
            let (checksum, response) = try await session.data(from: folder.appendingPathComponent("\(name).sha256"))
            guard let digestPage = response as? HTTPURLResponse, digestPage.statusCode == 200,
                  let digestURL = digestPage.url, trustedURL(digestURL, hosts: downloadHosts), checksum.count <= 320,
                  let hash = String(data: checksum, encoding: .utf8)?.split(whereSeparator: \.isWhitespace).first,
                  validDigest(hash) else { continue }
            var head = URLRequest(url: archive)
            head.httpMethod = "HEAD"
            let (_, metadata) = try await session.data(for: head)
            guard let asset = metadata as? HTTPURLResponse, asset.statusCode == 200,
                  let assetURL = asset.url, trustedURL(assetURL, hosts: downloadHosts),
                  (1...Int64(maxArchiveSize)).contains(asset.expectedContentLength) else { continue }
            return AppUpdate(version: candidate.map(String.init).joined(separator: "."), releaseURL: page,
                             archiveURL: archive, bytes: Int(asset.expectedContentLength), sha256: String(hash))
        }
        throw ConnectorError.message("GitHub 限制了应用更新查询，当前版本没有可校验的备用 SHA-256 文件。")
    }

    private static func archiveNames(_ architecture: String) -> [String] {
        ["FormSy-Connector-macOS-\(architecture).zip", "FormSy-Connector-macOS-universal.zip"]
    }

    private static func validDigest(_ value: Substring) -> Bool {
        value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    func install(_ update: AppUpdate) async throws -> AppUpdateInstallation {
        let application = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let installedIdentity = try AppDirectoryIdentity(application)
        guard application.pathExtension == "app", Bundle.main.bundleIdentifier == Self.bundleID,
              let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let installedVersion = Self.versionParts(value), let nextVersion = Self.versionParts(update.version),
              installedVersion.lexicographicallyPrecedes(nextVersion) else {
            throw ConnectorError.message("当前应用版本已变化，请重新检查更新。")
        }
        let oldCode = try Self.validCode(at: application)
        let staging = application.deletingLastPathComponent().appendingPathComponent(".formsy-update-\(UUID().uuidString)", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var installed = false
        defer { if !installed { try? files.removeItem(at: staging) } }

        let session = Self.session(hosts: Self.downloadHosts)
        defer { session.finishTasksAndInvalidate() }
        let (download, response) = try await session.download(from: update.archiveURL)
        defer { try? files.removeItem(at: download) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url, Self.trustedURL(url, hosts: Self.downloadHosts),
              let size = try download.resourceValues(forKeys: [.fileSizeKey]).fileSize, size == update.bytes,
              try Self.hash(download) == update.sha256 else {
            throw ConnectorError.message("更新包的来源、大小或 SHA-256 校验失败。")
        }

        // bsdtar rejects symlink traversal and escaping paths by default. The SHA check precedes extraction.
        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        let contents = try await CommandRunner.run(tar, ["-tf", download.path], timeout: 30)
        let paths = contents.text.split(whereSeparator: \.isNewline)
        guard contents.status == 0, !paths.isEmpty, paths.allSatisfy(Self.allowedArchivePath) else {
            throw ConnectorError.message("更新包目录与 FormSy Connector 应用结构不符。")
        }
        let extracted = try await CommandRunner.run(tar, ["-xf", download.path, "--no-same-owner", "-C", staging.path], timeout: 45)
        guard extracted.status == 0 else { throw ConnectorError.message("无法解压更新包。") }
        let replacement = staging.appendingPathComponent(Self.appArchiveItem, isDirectory: true)
        let replacementIdentity = try AppDirectoryIdentity(replacement)
        guard let bundle = Bundle(url: replacement), bundle.bundleIdentifier == Self.bundleID,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == update.version,
              bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "FormSyConnector",
              bundle.executableArchitectures?.contains(NSNumber(value: Self.cpuType)) == true else {
            throw ConnectorError.message("更新包的应用身份、版本或架构校验失败。")
        }
        let newCode = try Self.validCode(at: replacement)
        let candidateTeam = try Self.teamIdentifier(newCode)
        if let team = try Self.teamIdentifier(oldCode) {
            var requirement: SecRequirement?
            guard candidateTeam == team,
                  SecCodeCopyDesignatedRequirement(oldCode, [], &requirement) == errSecSuccess,
                  let requirement, SecStaticCodeCheckValidity(newCode, Self.signatureFlags, requirement) == errSecSuccess else {
                throw ConnectorError.message("更新包签名与已安装应用的签名身份不一致。")
            }
        }
        try Task.checkCancellation()
        guard try AppDirectoryIdentity(application) == installedIdentity else {
            throw ConnectorError.message("应用在更新时已被替换，请重新检查更新。")
        }
        try AppDirectoryIdentity.swap(application, replacement)
        installed = true
        return AppUpdateInstallation(applicationURL: application, previousApplication: replacement,
                                     installedIdentity: replacementIdentity, previousIdentity: installedIdentity)
    }

    private static func versionParts(_ value: String) -> [Int]? {
        let tag = value.hasPrefix("v") ? value.dropFirst() : value[...]
        let parts = tag.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            !part.isEmpty && (part.count == 1 || part.first != "0") && part.allSatisfy { "0123456789".contains($0) }
        }) else { return nil }
        let integers = parts.compactMap { Int($0) }
        return integers.count == 3 ? integers : nil
    }

    static func allowedArchivePath(_ value: Substring) -> Bool {
        let path = value.hasPrefix("./") ? value.dropFirst(2) : value
        let parts = path.split(separator: "/")
        guard !path.hasPrefix("/"), !path.contains("\\"), !parts.contains(".."), let first = parts.first else { return false }
        if first == appArchiveItem { return true }
        guard first == "__MACOSX" else { return false }
        guard let item = parts.dropFirst().first else { return true }
        return item == appArchiveItem || item == "._\(appArchiveItem)"
    }

    private static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var sha = SHA256()
        while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty { sha.update(data: chunk) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static let signatureFlags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode))

    private static func validCode(at url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, signatureFlags, nil) == errSecSuccess else {
            throw ConnectorError.message("无法核验 FormSy Connector 应用签名。")
        }
        return code
    }

    private static func teamIdentifier(_ code: SecStaticCode) throws -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &information) == errSecSuccess,
              let info = information as? [String: Any], info[kSecCodeInfoIdentifier as String] as? String == bundleID else {
            throw ConnectorError.message("无法读取 FormSy Connector 应用签名身份。")
        }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    fileprivate static func trustedURL(_ url: URL, hosts: Set<String>) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil
            && url.host.map { hosts.contains($0.lowercased()) } == true
    }

    private static func session(hosts: Set<String>) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 240
        return URLSession(configuration: config, delegate: AppUpdateRedirectPolicy(hosts: hosts), delegateQueue: nil)
    }
}

private final class AppUpdateRedirectPolicy: NSObject, URLSessionTaskDelegate {
    let hosts: Set<String>

    init(hosts: Set<String>) { self.hosts = hosts }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map { AppUpdateService.trustedURL($0, hosts: hosts) } == true ? request : nil)
    }
}

fileprivate struct AppDirectoryIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw ConnectorError.message("FormSy Connector 应用包目录无效。")
        }
        device = info.st_dev
        inode = info.st_ino
    }

    static func swap(_ left: URL, _ right: URL) throws {
        guard renameatx_np(AT_FDCWD, left.path, AT_FDCWD, right.path, UInt32(RENAME_SWAP)) == 0 else {
            throw ConnectorError.message("不能替换应用包，请确认安装位置支持写入和原子替换。")
        }
    }
}
