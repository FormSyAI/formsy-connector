# formsy-connector

FormSy Connector 是 macOS 原生应用。选择本地 Git 仓库后，应用按工作树列出 Codex 会话，并检查本地采集、项目绑定、上传授权、Git 回执、Server 入库和 Web 可见性。

## 构建和启动

需要 macOS 14 或更新版本。使用 Xcode 或 macOS 命令行工具构建。

```sh
./scripts/build-app.sh
open "$HOME/Applications/FormSy Connector.app"
```

在应用中选择 Git 仓库。Connector 会保存所选目录的只读访问书签。如果 linked worktree 的共享 `.git` 位于受 macOS 保护的目录，可先在选择器中选中原仓库，再从列表选择 linked worktree。右键工作树可移除并停止 Connector 追踪，Git 工作树和会话会留在本机。再次通过「打开 Git 仓库」选择该工作树即可恢复。点击会话旁的铅笔可修改 Codex 保存的标题。新建对话会在 Codex 打开所选工作树。发送消息后，应用会自动检查所选会话的采集和绑定状态。

发布时通过 `FORMSY_CONNECTOR_SIGNING_IDENTITY` 指定同一 Apple 签名身份，macOS 才能在更新后沿用系统文件访问授权。默认的本地临时签名随构建变化，macOS 可能重新要求确认。

「读取 Codex 工作树」按本机 Codex 项目列出已关联的工作树。勾选项目后追加到侧栏，保留原有项目与当前选择。点击工作树即可在下一层展开或收起会话。工作树标题旁的加号从当前工作树的 HEAD 创建新分支和工作树。工具栏的太阳或月亮按钮切换日间和夜间模式，并保存选择。

确认项目后，应用会关联已采集且归属当前工作树的会话，并依次检查已有授权、Git 回执、Server 入库和 Web 可见性。等待采集、Git 回执或入库时，应用在前台会自动重查。首次上传仍需确认活动范围。正式站的会话内容通过浏览器登录访问，应用会在需要时提供对应会话链接。

选中会话后可点「快速校验」。支持核验回执的 Server 会返回可读轮次、已关联代码提交和采集账号。应用只对照当前会话在本机确有记录的提交，同时标明缺少关联和缺少采集账号的提交。

切换会话时，会沿用当前工作树和会话上次核验的结果。本机监听、授权、工作树设置或 Git 回执变化后，应用更新受影响的状态。Connector 窗口打开期间会自动恢复中断的全局监听，采集暂停时等待用户重新开启。也可以点「重新连接」立即尝试恢复，应用会沿用相同工作树、会话和项目的 Git 与入库回执。需要从头核验时，可点「刷新」。

「Codex → 本机」显示「等候活动」时，从节点详情打开所选 Codex 对话并发送一条消息。收到活动后，后续检查会自动进行。当前工作树没有会话时，可以在节点详情中直接新建。

## 安装和更新

- 「组件状态」检测 Codex、FormSy CLI 和 SOP。可从 FormSyAI 的 CLI 和 SOP 上游构建并本地部署。上游仓库使用系统 Git 的现有授权，构建需要 Python 3.11 或更新版本。
- 左下角显示当前 FormSy Server 核验过的账号。检测到组件或 Connector 应用有新版本时，账号上方才出现相应的下载更新按钮。
- 「设置与每日更新」通过 macOS 后台项目注册每天 08:00 自动检查并更新本机 CLI 与 SOP。没有选中工作树时，也可开启每日更新。系统要求批准后台运行时，应用会显示对应状态。
- 全局采集设置适用于本机。代码和 Trace 分开存放时，在连接链路的项目节点核验并保存私有 Trace 连接 ID。该项目的工作树共享这条连接，每次上传都会核验当前会话、工作树和目标。上传默认包含当前会话的全部可传活动，也可改为手选。首次上传时，CLI 会要求确认该会话后续活动的授权范围。
- 已有上传授权的会话会自动同步增量到原私有 Trace。Connector 每分钟检查正在追踪的工作树，窗口打开时可以同步。批准 macOS 后台运行后，关闭应用也能继续同步。全局采集暂停时，自动同步也暂停。

应用更新读取本仓库的稳定 GitHub Release。发布包使用 `FormSy-Connector-macOS-arm64.zip`、`FormSy-Connector-macOS-x86_64.zip` 或 `FormSy-Connector-macOS-universal.zip`，归档顶层为 `FormSy Connector.app`。同时发布同名 `.zip.sha256` 可让 GitHub API 限流时仍能校验下载。应用在替换前检查归档摘要、包身份、版本和签名，启动失败时恢复之前的应用包。

## 本地联调

在「设置与每日更新」填入本机 FormSy Server 与 Web 的地址，例如 `http://127.0.0.1:18741` 和 `http://127.0.0.1:18742`。本地 CLI 授权和采集测试可以使用独立配置。

```sh
open -a "$HOME/Applications/FormSy Connector.app" \
  --env "FORMSY_CONFIG_DIR=$fixture/cli" \
  --env "FORMSY_CAPTURE_CONFIG=$fixture/capture/capture.json" \
  --env "CODEX_HOME=$fixture/codex" \
  --args --worktree "$fixture/test-worktree" \
  --server http://127.0.0.1:18741 --web http://127.0.0.1:18742
```

其中 `$fixture` 是本次测试环境的私有状态目录。原先的 `index.html` 保留为交互原型。
