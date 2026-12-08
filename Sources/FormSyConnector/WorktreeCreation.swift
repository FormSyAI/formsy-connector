import Darwin
import Foundation
import SwiftUI

struct WorktreeCreationResult: Sendable {
    let worktree: CodexWorktree
    let warning: String?
}

extension CodexService {
    func createWorktree(from source: CodexWorktree, branch name: String) async throws -> WorktreeCreationResult {
        let branch = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let validation = try await CommandRunner.run(git, ["check-ref-format", "--branch", branch], cwd: source.url)
        guard validation.status == 0, validation.text.trimmingCharacters(in: .newlines) == branch else {
            throw ConnectorError.message("请输入有效的新 Git 分支名称。")
        }

        let existing = try await CommandRunner.run(git, ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], cwd: source.url)
        if existing.status == 0 { throw ConnectorError.message("分支 \(branch) 已存在，请换一个名称。") }

        let manager = FileManager.default
        try manager.createDirectory(at: managedWorktreeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let parent = managedWorktreeDirectory.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try manager.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { _ = rmdir(parent.path) }

        let destination = parent.appendingPathComponent(source.url.lastPathComponent, isDirectory: true)
        let result = try await CommandRunner.run(git, ["worktree", "add", "-b", branch, "--", destination.path, "HEAD"],
                                                 cwd: source.url, timeout: 120)
        let detail = String(decoding: result.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
        let canonicalPath = destination.resolvingSymlinksInPath().standardizedFileURL.path
        if let created = try? await worktrees(in: source.url).first(where: { $0.id == canonicalPath && $0.branch == branch }) {
            let warning = result.status == 0 ? nil : (detail ?? "Git 返回退出码 \(result.status)。")
            return WorktreeCreationResult(worktree: created, warning: warning)
        }
        if result.status == 0 {
            throw ConnectorError.message("Git 已创建工作树，请刷新工作树列表确认。")
        }
        throw ConnectorError.message(detail ?? "Git 无法创建工作树。")
    }
}

@MainActor
struct NewWorktreeSheet: View {
    let worktree: CodexWorktree
    let create: @MainActor (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @ConnectorState private var branch = "worktree-\(UUID().uuidString.prefix(6).lowercased())"
    @ConnectorState private var creating = false
    @ConnectorState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建工作树").font(.title2.weight(.semibold))
            Text("从 \(worktree.name) · \(worktree.branch ?? "当前 HEAD") 创建新分支。")
                .font(.callout).foregroundStyle(.secondary)
            TextField("分支名称", text: $branch).textFieldStyle(.roundedBorder)
            if let issue { Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if creating { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("创建工作树") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 430)
        .disabled(creating)
        .interactiveDismissDisabled(creating)
    }

    private func submit() async {
        creating = true
        issue = nil
        defer { creating = false }
        do {
            try await create(branch)
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}
