import CryptoKit
import Darwin
import Foundation

struct FormSyUpdateResult {
    let summary: String
    let cliCommit: String
    let sopCommit: String
    let changed: Bool
    var updateAvailable = false
}

private enum FormSyUpstream: String {
    case cli = "formsy-cli-new"
    case sop = "formsy-sop"

    var url: String { "https://github.com/FormSyAI/\(rawValue).git" }
}

extension FormSyService {
    func installOrUpdate(apply: Bool = true) async throws -> FormSyUpdateResult {
        guard let git = CommandRunner.locate("git") else {
            throw FormSyFailure.message("需要 Git。请先安装 macOS 命令行工具。")
        }
        async let cliRevision = Self.remoteHead(.cli, git: git)
        async let sopRevision = Self.remoteHead(.sop, git: git)
        let (cliCommit, sopCommit) = try await (cliRevision, sopRevision)
        let revisions = "CLI \(cliCommit.prefix(7)) · SOP \(sopCommit.prefix(7))"
        let installedVersion = try? Self.document((try await call(["version", "--json"])).stdout)
        let installedRuntime = try? Self.document((try await call(["sop", "runtime", "status"])).stdout)
        let kitStatus = try? Self.document((try await call(["doctor", "codex", "--codex-home", Self.codexHome.path, "--json"])).stdout)
        let differs = installedVersion?["commit"] as? String != cliCommit || installedRuntime?["source_commit"] as? String != sopCommit
        let needsSetup = installedRuntime?["installed"] as? Bool != true || kitStatus?["installed"] as? Bool != true
        guard differs || needsSetup else {
            return FormSyUpdateResult(summary: "已对齐上游 · \(revisions)", cliCommit: cliCommit, sopCommit: sopCommit, changed: false)
        }
        guard apply else {
            let available = differs && !needsSetup && installedVersion != nil
            return FormSyUpdateResult(summary: "\(available ? "有可用更新" : "需要安装组件") · \(revisions)",
                                      cliCommit: cliCommit, sopCommit: sopCommit, changed: true, updateAvailable: available)
        }

        let files = FileManager.default
        let support = Self.home.appendingPathComponent("Library/Application Support/FormSy Connector", isDirectory: true)
        try files.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = support.appendingPathComponent("updates.lock").path
        let lock = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw FormSyFailure.message("无法打开本机更新锁。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw FormSyFailure.message("已有 FormSy 更新正在运行。") }

        let python = try await Self.python()
        let installedCapture = try? Self.document((try await call(["capture", "status"])).stdout)
        let preserveDisabled = installedCapture?["enabled"] as? Bool == false && installedCapture?["reason"] as? String != "not_installed"
        if !differs, !preserveDisabled {
            try await setup(upgrade: true)
            return FormSyUpdateResult(summary: "已装配到 Codex · \(revisions)", cliCommit: cliCommit, sopCommit: sopCommit, changed: true)
        }

        let stage = try Self.canonicalUpdateDirectory(support).appendingPathComponent("stage-\(UUID().uuidString)")
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        let cliSource = stage.appendingPathComponent("cli")
        let sopSource = stage.appendingPathComponent("sop")
        async let cliCheckout: Void = Self.checkout(.cli, git: git, commit: cliCommit, at: cliSource)
        async let sopCheckout: Void = Self.checkout(.sop, git: git, commit: sopCommit, at: sopSource)
        _ = try await (cliCheckout, sopCheckout)

        let release = stage.appendingPathComponent("sop-release")
        let kit = stage.appendingPathComponent("development-kit")
        _ = try await Self.runChecked(python, [sopSource.appendingPathComponent("scripts/build_runtime_release.py").path,
            "--output", release.path, "--kit-output", kit.path], cwd: sopSource, timeout: 360)
        let manifest = try Self.document(Data(contentsOf: release.appendingPathComponent("manifest.json")))
        guard manifest["source_commit"] as? String == sopCommit,
              let checksum = manifest["archive_sha256"] as? String,
              checksum.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
            throw FormSyFailure.message("构建的 SOP 包与上游提交不匹配。")
        }
        _ = try await Self.runChecked(python, [cliSource.appendingPathComponent("scripts/import-formsy-sop-release.py").path,
            "--release", release.path, "--sha256", checksum], cwd: cliSource, timeout: 160)

        let module = cliSource.appendingPathComponent("cmd/formsy")
        let go = try await Self.goToolchain(module: module, stage: stage)
        let binary = stage.appendingPathComponent("formsy")
        let buildFlags = "-s -w -X github.com/FormSyAI/formsy-cli/internal/platformcli.Commit=\(cliCommit)"
        _ = try await Self.runChecked(go, ["build", "-trimpath", "-buildvcs=false", "-ldflags", buildFlags, "-o", binary.path, "."],
                                      cwd: module, environment: ["CGO_ENABLED": "0", "GOTOOLCHAIN": "local"], timeout: 900)
        let build = try Self.document((try await Self.runChecked(binary, ["version", "--json"])).stdout)
        let builtRuntime = try Self.document((try await Self.runChecked(binary, ["sop", "runtime", "status"], environment: Self.environment)).stdout)
        guard build["commit"] as? String == cliCommit, builtRuntime["source_commit"] as? String == sopCommit,
              builtRuntime["archive_sha256"] as? String == checksum else {
            throw FormSyFailure.message("CLI 候选版本未通过提交与 SOP 摘要校验。")
        }

        let destination = try Self.installerDestination()
        let script = cliSource.appendingPathComponent("scripts/install-formsy-unix.sh")
        let setupArgs = ["setup", "codex", "--codex-home", Self.codexHome.path, "--package", kit.path, "--upgrade", "--json"]
        try files.createDirectory(at: Self.codexHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.checkKitUpgrade(candidate: kit)

        // Verify runtime dependencies before switching an existing executable.
        if Self.cli != nil { try await Self.prepareQuietRuntime(binary: binary, python: python, stage: stage) }
        if preserveDisabled {
            _ = try await Self.runChecked(binary, setupArgs, environment: Self.environment, timeout: 80)
        }
        _ = try await Self.runChecked(URL(fileURLWithPath: "/bin/sh"), [script.path, binary.path, destination.path],
                                      cwd: stage, environment: Self.environment, timeout: 150)
        let actualCLI = try Self.document((try await call(["version", "--json"])).stdout)
        guard actualCLI["commit"] as? String == cliCommit else {
            throw FormSyFailure.message("安装回执已返回，当前 FormSy 入口仍未加载新版本。")
        }
        if !preserveDisabled {
            try await setup(upgrade: true)
        }
        let actualSOP = try Self.document((try await call(["sop", "runtime", "status"])).stdout)
        guard actualSOP["installed"] as? Bool == true, actualSOP["source_commit"] as? String == sopCommit else {
            throw FormSyFailure.message("CLI 已更新，SOP 部署尚未取得就绪回执。")
        }
        return FormSyUpdateResult(summary: "已部署到本机 · \(revisions)。Codex 可重新加载宿主集成。",
                                  cliCommit: cliCommit, sopCommit: sopCommit, changed: true)
    }

    private static func remoteHead(_ upstream: FormSyUpstream, git: URL) async throws -> String {
        do {
            let result = try await runChecked(git, ["ls-remote", "--exit-code", upstream.url, "refs/heads/main"], timeout: 35)
            guard let revision = result.text.split(whereSeparator: \.isWhitespace).first.map(String.init), gitObjectID(revision) else {
                throw FormSyFailure.message("\(upstream.rawValue) 未返回可识别的主分支版本。")
            }
            return revision
        } catch {
            let message = error.localizedDescription
            let lower = message.lowercased()
            if ["repository not found", "could not read username", "authentication failed", "permission denied"].contains(where: lower.contains) {
                throw FormSyFailure.message("需要具备 FormSyAI/\(upstream.rawValue) 读取权限的 GitHub 登录。请在系统 Git 中授权后重试。")
            }
            throw FormSyFailure.message("无法检查 \(upstream.rawValue)：\(message)")
        }
    }

    static func canonicalUpdateDirectory(_ directory: URL) throws -> URL {
        // The upstream importer rejects symlink parents, including macOS /tmp and /var aliases.
        guard let path = realpath(directory.path, nil) else {
            throw FormSyFailure.message("无法解析本机更新目录。")
        }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    private static func checkout(_ upstream: FormSyUpstream, git: URL, commit: String, at path: URL) async throws {
        _ = try await runChecked(git, ["-c", "core.hooksPath=/dev/null", "clone", "--depth", "1", "--no-tags", "--branch", "main",
                                      "--single-branch", upstream.url, path.path], timeout: 180)
        let actual = try await runChecked(git, ["rev-parse", "HEAD"], cwd: path)
        guard actual.text.trimmingCharacters(in: .whitespacesAndNewlines) == commit else {
            throw FormSyFailure.message("\(upstream.rawValue) 在下载期间更新，请重试。")
        }
    }

    private static func installerDestination() throws -> URL {
        let launcher = home.appendingPathComponent(".local/bin/formsy")
        let managed = home.appendingPathComponent(".local/share/formsy/bin/formsy")
        guard let existing = cli else { return launcher }
        if existing.path == managed.path { return managed }
        guard existing.path == launcher.path else {
            throw FormSyFailure.message("当前 CLI 受其他安装器管理，请使用其原有更新入口。")
        }
        if let handle = try? FileHandle(forReadingFrom: launcher) {
            defer { try? handle.close() }
            if let prefix = try? handle.read(upToCount: 1024), let text = String(data: prefix, encoding: .utf8), text.hasPrefix("#!") {
                guard text.contains("\"\(managed.path)\""), FileManager.default.isExecutableFile(atPath: managed.path) else {
                    throw FormSyFailure.message("当前 FormSy 启动脚本的安装位置无法核实。")
                }
                return managed
            }
        }
        return launcher.resolvingSymlinksInPath()
    }

    private static func checkKitUpgrade(candidate: URL) throws {
        let current = codexHome.appendingPathComponent("skills/formsy-development-kit/manifest.json")
        guard FileManager.default.fileExists(atPath: current.path) else { return }
        let actual = try Data(contentsOf: current)
        let proposed = try Data(contentsOf: candidate.appendingPathComponent("manifest.json"))
        let installed = try document(actual)
        let incoming = try document(proposed)
        if installed["package_version"] as? String == incoming["package_version"] as? String, actual != proposed {
            throw FormSyFailure.message("上游 Kit 的相同版本号对应不同文件。本机安装已保留，等待上游发布新的 Kit 版本号。")
        }
    }

    private static func prepareQuietRuntime(binary: URL, python: URL, stage: URL) async throws {
        let codex = stage.appendingPathComponent("codex-runtime-only")
        let config = stage.appendingPathComponent("private-capture")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var env = environment
        env["CODEX_HOME"] = codex.path
        env["FORMSY_CAPTURE_CONFIG"] = config.appendingPathComponent("capture.json").path
        do {
            _ = try await runChecked(binary, ["setup", "codex", "--codex-home", codex.path, "--python", python.path, "--json"],
                                     environment: env, timeout: 800)
        } catch {
            try? await stopQuietCapture(binary: binary, environment: env)
            throw error
        }
        try await stopQuietCapture(binary: binary, environment: env)
    }

    private static func stopQuietCapture(binary: URL, environment: [String: String]) async throws {
        _ = try await runChecked(binary, ["capture", "disable"], environment: environment, timeout: 8)
        let handoff = ["--upgrade-id", "connector-temporary-worker-\(UUID().uuidString)"]
        _ = try await runChecked(binary, ["capture", "upgrade-prepare"] + handoff, environment: environment, timeout: 24)
        _ = try await runChecked(binary, ["capture", "upgrade-finish"] + handoff, environment: environment, timeout: 24)
    }

    private static func goToolchain(module: URL, stage: URL) async throws -> URL {
        let source = try String(contentsOf: module.appendingPathComponent("go.mod"), encoding: .utf8)
        guard let requested = source.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("go ") })?.split(separator: " ").last,
              requested.range(of: #"^1\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
            throw FormSyFailure.message("CLI 仓库未指定有效的 Go 工具链版本。")
        }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        let exact = home.appendingPathComponent("go/pkg/mod/golang.org/toolchain@v0.0.1-go\(requested).darwin-\(arch)/bin/go")
        let usual = [exact, URL(fileURLWithPath: "/usr/local/go/bin/go")]
        if let go = CommandRunner.locate("go", extra: usual),
           let info = try? await runChecked(go, ["version"], environment: ["GOTOOLCHAIN": "local"]),
           let version = info.text.split(separator: " ").dropFirst(2).first,
           String(version).dropFirst(2).compare(String(requested), options: .numeric) != .orderedAscending {
            return go
        }

        struct Release: Decodable {
            struct File: Decodable {
                let filename: String
                let os: String
                let arch: String
                let kind: String
                let sha256: String
            }
            let version: String
            let files: [File]
        }
        let metadataURL = URL(string: "https://go.dev/dl/?mode=json&include=all")!
        let (metadata, response) = try await URLSession.shared.data(from: metadataURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw FormSyFailure.message("无法从 Go 官方站点读取所需工具链。")
        }
        let releases = try JSONDecoder().decode([Release].self, from: metadata)
        let expected = "go\(requested).darwin-\(arch).tar.gz"
        guard let asset = releases.first(where: { $0.version == "go\(requested)" })?.files.first(where: {
            $0.filename == expected && $0.os == "darwin" && $0.arch == arch && $0.kind == "archive"
        }), let origin = URL(string: "https://go.dev/dl/\(expected)") else {
            throw FormSyFailure.message("Go 官方站点未提供 go\(requested) 的 macOS 构建。")
        }
        let (download, downloadResponse) = try await URLSession.shared.download(from: origin)
        defer { try? FileManager.default.removeItem(at: download) }
        guard (downloadResponse as? HTTPURLResponse)?.statusCode == 200 else {
            throw FormSyFailure.message("下载 Go 工具链失败。")
        }
        let archive = try FileHandle(forReadingFrom: download)
        defer { try? archive.close() }
        var checksum = SHA256()
        while let bytes = try archive.read(upToCount: 1 << 20), !bytes.isEmpty { checksum.update(data: bytes) }
        let digest = checksum.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256 else { throw FormSyFailure.message("Go 工具链 SHA-256 与官方清单不匹配。") }
        _ = try await runChecked(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", download.path, "-C", stage.path], timeout: 90)
        return stage.appendingPathComponent("go/bin/go")
    }
}
