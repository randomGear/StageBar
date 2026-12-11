# AGENTS.md — StageBar 开发与 AI 协作指南

> 本文档面向后续接手开发的代码 Agent（如 GLM、Claude Code、Codex 等）与人类贡献者。  
> 在修改任何代码前，请先阅读本文件与 [docs/ROADMAP.md](docs/ROADMAP.md)。

---

## 1. 项目概览

- **项目名称**：StageBar（`com.stagebar.app`）
- **仓库地址**：`https://github.com/randomGear/StageBar`（公开仓库，默认分支 `main`）
- **当前版本**：`v0.9.0`（Build `16`），由 `.github/workflows/release.yml` 自动发布 GitHub Release
- **技术栈**：纯原生 Swift（`AppKit` + `SwiftUI` + `Carbon` + `ApplicationServices` + `Darwin/libproc`），**零第三方依赖**，最低支持 `macOS 14.0+`（Apple Silicon `arm64`）
- **产品定位**：轻量级 macOS **混合 AI 工作台 & 原生应用四向停靠切换栏**
  - **ACP AI 工作台**：自动扫描本机 ACP CLI（`agy`、`claude-code-acp`、`opencode`、`gemini`、`codex-acp`、`goose`、`kimi`），发送真实 JSON-RPC 2.0 `initialize` 握手，在边缘栏折叠为单一 `⌥1` 入口（支持展开/收起子 Agent），点击后在剩余屏幕空间弹出内置原生多标签对话 / 工具调用 / 权限审批窗口。
  - **原生应用四向停靠栏**：超窄边缘停靠（左/右 `58px` 精简或 `232px` 展开；顶/底 `48px` 精简或 `58px` 展开；或菜单栏弹窗）+ 剩余工作区窗口贴合 + 跨桌面（Space）探测与礼貌重启收拢 + `libproc` 进程树级 RAM/CPU/今日活跃时长监控。
- **分发策略**：**先开源打磨口碑**（GitHub Releases + `install.sh` + 后续 Homebrew Tap），暂不投入 \$99/年 Developer ID 签名与商业化，**绝不尝试上架 Mac App Store**（详见 [docs/APPLE_PRODUCT_REVIEW.md](docs/APPLE_PRODUCT_REVIEW.md)）。

---

## 2. 编译、验证与发布命令

> **重要**：不要在沙盒或终端里盲目依赖 `swift build`，因为 SwiftPM 默认会写入 `/var/folders/.../C/clang/ModuleCache`，在受限环境下容易报 `Operation not permitted`。请始终以 `./build_app.sh` 作为唯一权威的构建入口（`Package.swift` 仅用于 IDE 索引）。

```bash
# 1. 编译 arm64 release、打包 .app、复制图标资源、签名并校验（约 8~12 秒）
#    签名身份优先级：$STAGEBAR_SIGN_IDENTITY > 钥匙串里可用的「StageBar Dev Signer」> ad-hoc（-）
./build_app.sh

# 2. 严格校验应用签名完整性（build_app.sh 末尾也会执行一次）
codesign --verify --deep --strict dist/StageBar.app

# 3. 本地重启运行最新构建（注意：ad-hoc 签名变更后辅助功能权限需在系统设置里重勾）
pkill -x StageBar 2>/dev/null || true
open dist/StageBar.app

# 4. 打包发布产物（生成 dist/StageBar-vX.Y.Z-macos-arm64.{dmg,zip} 与 SHA256SUMS.txt）
./package_release.sh v0.9.0

# 5.（可选，只做一次）配置固定自签名证书：之后重新编译 / 应用内更新都不再丢辅助功能与屏幕录制权限
scripts/setup_signing_cert.sh
```

**发版流程（当用户明确要求发新版时；`v0.8.0` 已按此流程实测走通）**：

*A. 一次性准备（已在本机与仓库完成，换机器 / 换证书时才需要重做）*

1. **本机证书**：`SIGN_P12_OUT=~/.stagebar-signing.p12 scripts/setup_signing_cert.sh` 生成 10 年期自签名证书「StageBar Dev Signer」并信任用于代码签名；`./build_app.sh` 之后会自动检测到它（输出 `identity: StageBar Dev Signer (from login keychain)`）。证书已存在时脚本不做任何改动，`--force` 才重新生成。
2. **`.p12` 的密码**：脚本把它写进 `~/.stagebar-signing.p12.password`，并在**输出的最末尾**单独打印。**务必保存**：`.p12` 生成后无法改密码，密码丢了只能 `--force` 重新生成证书，所有已安装用户都要重新授权一次。
3. **CI Secrets**（仓库 Settings → Secrets and variables → Actions，三个都要）：`SIGN_CERT_BASE64`（`base64 -i ~/.stagebar-signing.p12`）、`SIGN_CERT_PASSWORD`（即 `.password` 文件的内容）、`SIGN_IDENTITY`（`StageBar Dev Signer`）。用 `gh` 一次性配好，密码不需要经手：
   ```bash
   printf '%s' "$(base64 -i ~/.stagebar-signing.p12)" | gh secret set SIGN_CERT_BASE64 --repo randomGear/StageBar
   gh secret set SIGN_CERT_PASSWORD --repo randomGear/StageBar < ~/.stagebar-signing.p12.password
   gh secret set SIGN_IDENTITY --repo randomGear/StageBar --body "StageBar Dev Signer"
   ```
   **这三个 Secret 含私钥，上传前必须征得仓库所有者同意。** 未配置时 Release 工作流自动退回 ad-hoc 签名，不会失败。

*B. 每次发版*

1. **先改版本号**：`build_app.sh` 中的 `CFBundleShortVersionString` 与递增的 `CFBundleVersion`。**CI 不会从标签推版本号**——标签是 `v0.9.0` 而文件里还是 `0.8.0`，已安装 `0.8.0` 的用户不会被提示更新。
2. 如新增了系统框架，在 `build_app.sh` 的 `swiftc` 参数里显式加上 `-framework X`（并同步到 `Package.swift`）。
3. 本地验证：`./build_app.sh && codesign --verify --deep --strict dist/StageBar.app` 确保 **0 错误、0 警告**，且输出里的 `identity:` 是 `StageBar Dev Signer`（**不是** ad-hoc——这通常意味着本机证书或信任丢了）。
4. `git commit` → `git tag vX.Y.Z` → `git push origin main --tags`。推送 `v*` tag 会触发 `.github/workflows/release.yml` 在 `macos-15` 上构建并用 Secret 里的证书签名。
5. 盯 CI：`gh run watch --repo randomGear/StageBar`（约 1.5 分钟）。失败时看日志：`gh run view <run-id> --repo randomGear/StageBar --log-failed`。
6. 核对 Release：`gh release view vX.Y.Z --repo randomGear/StageBar` 应有三个产物——`StageBar-vX.Y.Z-macos-arm64.zip`、`.dmg`、`SHA256SUMS.txt`。应用内更新按 ZIP 的资产名取包并核对 `SHA256SUMS.txt`，**这三个文件名不可改**。

*C. 验证签名版确实发布成功*（CI 日志会把身份名显示成 `***`，所以要下载下来看）

```bash
D=$(mktemp -d) && gh release download vX.Y.Z --repo randomGear/StageBar --pattern '*.zip' --pattern SHA256SUMS.txt --dir "$D" \
  && (cd "$D" && grep 'macos-arm64.zip' SHA256SUMS.txt | shasum -a 256 -c -) \
  && ditto -x -k "$D"/StageBar-v*-macos-arm64.zip "$D/x" \
  && codesign --verify --deep --strict "$D/x/StageBar.app" \
  && codesign -dv --verbose=2 "$D/x/StageBar.app" 2>&1 | grep Authority=
```
最后一行应是 `Authority=StageBar Dev Signer`；没有 `Authority=` 行就是 ad-hoc。

*D. 排障（都是实际踩过的）*

| 现象 | 原因 | 处理 |
| :--- | :--- | :--- |
| CI 在「Prepare code-signing identity」失败，`SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)` | `SIGN_CERT_PASSWORD` 与 `.p12` 不匹配（不是文件损坏） | 用 `.password` 文件重设该 Secret，再 `gh run rerun <run-id> --repo randomGear/StageBar --failed`；标签和提交不用动 |
| CI 在同一处的 `no identity found` / 「不是有效的代码签名身份」 | Secret 里的 `.p12` 与 `SIGN_IDENTITY` 不匹配，或证书没有代码签名扩展用途 | 重新生成证书并重传三个 Secret |
| 本地 `./build_app.sh` 输出 `Ad-hoc signing` 与提示 | 钥匙串里没有受信任的 `StageBar Dev Signer` | `security find-identity -v -p codesigning` 查看；重跑 `scripts/setup_signing_cert.sh`。登录钥匙串文件丢失后需**注销重新登录**让系统重建它，不要 `security create-keychain` 手动建 |
| 应用内更新弹「签名身份有变化」 | Release 的签名身份与已安装版本不同（Secret 被删、或 `--force` 换过证书） | 这是预期的保护。继续更新后需重新授予辅助功能 / 屏幕录制 |
| `gh: command not found` / `brew: command not found`，但文件明明在 `/opt/homebrew/bin` | `~/.zprofile` 丢失，`PATH` 里没有 Homebrew | 新建 `~/.zprofile`，内容一行：`eval "$(/opt/homebrew/bin/brew shellenv)"`，然后**重开终端** |
| `git push` 报 `could not read Username` | git 没有凭据助手（`gh` 的凭据存放在钥匙串里） | `gh auth login`（如已掉登录）→ `gh auth setup-git` |

**E. 安全红线**：任何证书私钥（`.p12` / `.pem` / `.key` / `.password`）严禁提交进仓库（`.gitignore` 已忽略）；不要读取、打印或把私钥内容贴进对话 / 日志。**证书丢失 = 所有用户权限重置**，所以要同时保留钥匙串里的身份和导出的 `.p12`（含密码）两份。

---

## 3. 代码结构与职责速查

| 文件 | 职责 |
| :--- | :--- |
| `Sources/StageBar/StageBarApp.swift` | 应用入口、`AppDelegate`、最小主菜单（`⌘,` / `⌘Q` / 编辑快捷键）、偏好设置窗口、`NSStatusItem` 菜单栏图标与摘要、`HUDPanel`（无焦点抢占停靠栏）、`RunningAppsDrawerPanel`（「全桌面运行中」抽屉：贴边定位、点击外部 / `Esc` 收起）、`FloatingTooltipController`（零裁切悬浮气泡）、`remainingWorkspaceRect()` 布局几何、`acpWorkspaceWindow`、`applyAppearance()` 外观模式应用 |
| `Sources/StageBar/StageStore.swift` | `@MainActor` 全局状态中心、分档定时采样（`MonitorCadence`：2 秒 / 10 秒 / 暂停）、今日时长累计、`knownOnCurrentSpaceBundleIDs`、`recentSpaceSwitchWarning`、全桌面运行中未接管应用的列表 / 采样 / Space 状态与接管、忽略、收拢、ACP 发现与多会话编排、折叠/展开状态与槽位 1~9 映射（徽标随快捷键方案变化）、Agent 邮局的桥接（快照刷新、`mailFocus(forUnreadMailOf:)`、按 `agent_name` 推断关联 App 的 `inferredBundleID` / `applyingInferredBindings`、可关联应用候选 `mailBindingCandidates`、中栏「单封 / 主题」的上次选择 `mailListViewMode`） |
| `Sources/StageBar/Models.swift` | `ManagedApp`、`UnmanagedRunningApp`、`AppMetrics`、`AppSpaceStatus`、`DockPosition`、`HoverTooltipInfo`、`AppSortMode`、`AppAppearanceMode`、`MenuBarDisplayMode`、`HotKeyModifierScheme`、`DailyUsageRecord`、`LoginItemController`（`SMAppService.mainApp`）及 `AppStorage`（`UserDefaults` 读写，含邮局中栏视图模式 `agentMailViewMode`） |
| `Sources/StageBar/WindowController.swift` | `NSWorkspace.shared.openApplication` 强力切应用、`.regular` 进程甄别、`AXUIElement` 窗口贴合与退出原生全屏、`CGWindowListCopyWindowInfo` 跨桌面探测与礼貌重启收拢 |
| `Sources/StageBar/ProcessMonitor.swift` | `libproc` 进程树 + `.app/` 路径前缀聚合（`ri_phys_footprint` 内存 + `mach_timebase_info` CPU）以及 `sampleSubprocessTrees(rootPIDs:)`（供 ACP 子进程监控） |
| `Sources/StageBar/HotKeyManager.swift` | Carbon `RegisterEventHotKey` 全局快捷键；修饰键方案可配置（`option` / `control` / `commandShift` / `disabled`），`apply(scheme:toggleEnabled:)` 注销后按新方案重注册 |
| `Sources/StageBar/UpdateChecker.swift` | GitHub Releases `releases/latest` 版本检查（`URLSession`、semver 比较、每 1 小时静默定时 + 唤醒补查）+ 应用内更新状态机 `UpdateCheckState`（下载 / 校验 / 安装阶段，`onStateChanged` 只在阶段变化时回调）与菜单栏更新条目 `updateMenuItems` |
| `Sources/StageBar/AppUpdater.swift` | 应用内自动更新：安装位置预检、`URLSessionDownloadDelegate` 断点下载（进度节流、可取消）、SHA-256 / Bundle ID / `codesign --verify` 三道校验、签名身份比对与变化确认、脱离式 `/bin/sh` 替换脚本（等待旧进程、备份回滚、清隔离标记、拉起新版）；纯函数与外部命令封装在 `UpdaterSupport` |
| `Sources/StageBar/TransitionOverlayController.swift` | 应用切换过场动画：免权限零延迟「窗口聚焦微光（`focusGlow`）」+ ScreenCaptureKit 四向「小人拖入（`mascotPull`，6 帧小短腿狂蹬 + 抛物线蓝汗珠 + 速度倍率 + 落位擦汗退场）」、看门狗超时兜底、权限与「工作区被自身窗口遮挡」时自动降级（离线测试注入口 `systemEnvironment` / `captureOverride`） |
| `scripts/setup_signing_cert.sh` | 生成 10 年期自签名代码签名证书「StageBar Dev Signer」并导入钥匙串、信任用于代码签名；可导出 `.p12` 供 GitHub Actions 使用 |
| `Sources/StageBar/ACPDiscovery.swift` | 增强 `PATH`（Homebrew/nvm/bun/cargo/opencode/local）扫描 ACP CLI、真实 JSON-RPC `initialize` 握手、常见原生 AI/ACP App 标签分类 |
| `Sources/StageBar/ACPClient.swift` | 原生 Swift ACP v1 JSON-RPC 2.0 客户端（stdio 管道、流式 `session/update`、权限审批、`fs/read_text_file` / `fs/write_text_file` 回调、`session/cancel`） |
| `Sources/StageBar/Views/SidebarView.swift` | 四向停靠条（紧凑/展开）、菜单栏弹出面板、弹簧高亮滑块 + 按压反馈、单图标 `DockPositionMenuButton`、折叠式 ACP Hub（可隐藏）、`StageBarBrandMark`、同屏/异屏/切屏/分屏指示器、设置齿轮按钮 |
| `Sources/StageBar/Views/ACPWorkspaceView.swift` | 原生多标签 ACP 对话容器、折叠思考过程、工具调用卡片、权限审批卡片、工作目录选择器、子进程 RAM/CPU 胶囊 |
| `Sources/StageBar/Views/SettingsView.swift` | `⌘,` 偏好设置窗口：通用 / 快捷键 / 工作区（含分屏比例、多舞台管理、高内存小人提醒与预览、过场速度滑块） / ACP 代理（含入口显示开关）4 个 Tab；「版本」区块按更新状态分发到 `UpdateControls.swift` |
| `Sources/StageBar/Views/UpdateControls.swift` | 应用内更新控件：主按钮「立即更新到 vX」、下载进度条（确定 / 不确定）+「取消」、校验 / 安装转圈、失败原因 +「重试」「前往下载」、Markdown 更新说明（三行折叠可展开） |
| `Sources/StageBar/Views/AppReorderSupport.swift` | 受管应用拖拽排序：`AppReorderLink` 接线、仅本进程可见的拖拽载荷、`AppReorderDropDelegate` 实时让位、`AppDragSessionWatcher` 监测松手 |
| `Sources/StageBar/Views/Theme.swift` | 浅色 / 深色 / 强调色自适应语义色（`accentFill`、`onAccent`、`status*`、`contrastInk`、`shadowInk`） |
| `Sources/StageBar/Views/AddAppSheet.swift` | 运行中应用 / 已安装应用 / Finder `.app` 选择器 |
| `Sources/StageBar/Views/RunningDrawerView.swift` | 「全桌面运行中」横向抽屉（双列卡片、筛选、底栏一键收拢异屏）、三种停靠布局各 1 格的折叠入口、`RunningDrawerMetrics` 贴边定位（纯函数，与 `StageBarApp.swift` 共用同一组常量） |
| `Sources/StageBar/Views/StagePresetViews.swift` | 多舞台场景分组：`StagePresetCompactMenu`（精简边栏/横条紧凑切换菜单）、`StagePresetRibbonView`（展开边栏/弹窗水平胶囊栏）、`StagePresetsSettingsSection`（设置页完整管理） |
| `Sources/StageBar/Views/MemoryAlertView.swift` | 高内存小人提醒：`MemoryAlertCardView`（双帧扛 RAM 砖块小人 + 一键礼貌重启 / 30 分钟后再说）与 `MemoryAlertMetrics`（四向贴边定位纯函数） |
| `Sources/StageBar/AgentMailModels.swift` | Agent 邮局数据模型：`MailProject` / `MailSession` / `MailThread` / `MailMessage`（含摘要算法 `preview(of:limit:)`）与状态枚举、概览 / 查询结果类型、字段长度上限 `AgentMailLimits`、`AgentMailNormalizer`（项目 ID 与角色名规范化）、`AgentMailError`、`AgentMCPServerStatus`、客户端配置预设 `AgentMCPClientPreset`；协作台中栏双视图与角色筛选的类型：`MailListViewMode`（界面「动态 / 协作单」，`title` 是展示文案，`rawValue`「单封 / 主题」是 UserDefaults 里的旧值、不能跟着文案改）、`MailRoleFilterDirection`（界面「交给 X / X 发起 / 全部协作」）、`MailMessageListItem`（单封列表的轻量投影，只带摘要与「第几封 / 共几封」）、`MailRoleBindingSource`（手动 / 会话上报 / 自动推断 / 无）、`MailBindingCandidate` |
| `Sources/StageBar/AgentMailStore.swift` | Agent 邮局 SQLite 存储层（系统 `libsqlite3`，串行队列 + WAL + `BEGIN IMMEDIATE`，文本按字节长度绑定 / 读取以保留 U+0000）：项目 / 会话 / 话题 / 消息四张表，发信、收件箱与话题读取（取最新 N 封并带 `total_count` / `truncated`）、仅收件角色可办的 `ackMail`、概览快照、未读摘要、会话按续期折算状态与过期清理、旧库整表迁移 `migrateSchemaLocked()`；角色与 App 的手动绑定表 `role_bindings` 与 `setRoleBinding`（手动 > 会话上报；空串 = 明确不要关联；nil = 删掉手动决定）、「指定匹配窗口」的关键字列 `window_title_hint`（`PRAGMA table_info` 增量迁移；`setRoleWindowHint`：没有手动行时拿会话上报的 App 钉成手动绑定；换绑到别的 App 时清空，同一个 App 保留）、单封列表 `fetchProjectMessages`（按角色 / 方向 / 仅未读，新的在前）、按角色筛选主题的 `fetchFilteredThreads`（`EXISTS` 看主题里的每一封，不看最后一封的收件人）、单条主题概要 `fetchThreadSummary`；角色列表合并会话 / 手动绑定 / 收发过邮件的角色（只收发过邮件的角色清空未读后也不会消失），未读按「最终生效的绑定」汇总到 App；Phase 1 协作框架在这份文件里只有接线：`createSchemaLocked()` 末尾调 `migrateCollaborationSchemaLocked()`、`setRoleBinding` / `setRoleWindowHint` 的事务里调 `syncProjectRoleFromBindingLocked`、`buildProjectSummaryLocked` 可选地带上三个协作计数（实现都在 `AgentCollaborationStore.swift`） |
| `Sources/StageBar/AgentMCPServer.swift` | 本地 MCP Server（`Network.NWListener`，仅绑定 `127.0.0.1`）：HTTP/1.1 解析与分块解码（请求头 / 块长度行 / trailer / 请求体各有字节上限）、请求筛查 `rejection(for:)`（带 `Origin`、非回环 `Host`、非 JSON 的写请求一律拒绝）、JSON-RPC 2.0 分发（`register_session` / `send_mail` / `check_inbox` / `read_thread` / `ack_mail` / `list_project_status`，这 6 个的定义在 `mailToolDefinitions`；协作框架的 4 个工具转发给 `AgentMCPServer+Collaboration.swift`）、`GET /health`，以及 Stdio → Streamable HTTP 的 bash 桥接脚本、ACP `session/new` 协议级 MCP 配置与客户端配置片段。连接处理支持**异步请求**（`DeferredHTTPWork`，目前只有 `/desktop-mcp` 用）：在途期间这条连接既不消费后面的请求也不再读数据，回调带编号、迟到或对不上就丢，另有连接层兜底超时；`/mcp` 仍走原来的同步快速路径 |
| `Sources/StageBar/AgentCollaborationModels.swift` | 多 Agent 协作框架（Phase 1）的类型和纯规则，不碰数据库：通道 / 并发方式 / 池状态 / 权限 / 动作 / 阶段（`TaskStage`，熔断只认终态 `done` / `cancelled` / `needs_human`）、四张表的记录类型（`AgentRecord` / `ProjectRoleRecord` / `TaskRecord` / `TaskEventRecord`，`jsonObject` 只放非可选值）、`AgentID`（`acp:` / `gui:` / `manual:` 前缀与规范化）、上限 `AgentCollaborationLimits`、结构化错误 `AgentCollaborationError`（`code` 原样进工具结果）、任务流转的纯规则 `TaskFlow`（推进 / 打回 / 改派 / 测试上报 / 结单各自的约束、计数、乐观锁版本、熔断判定）、`ProjectRolePolicy`（`write_exclusive` 最多一个；互斥双向生效：同一个 Agent 禁止，`model_id` 都非空且相同也禁止）、任务联动邮件正文 `TaskMailComposer` |
| `Sources/StageBar/AgentCollaborationStore.swift` | 协作框架的存储层（`extension AgentMailStore`）：`PRAGMA user_version` 0 → 1 的事务迁移（四张表 `agents` / `project_roles` / `tasks` / `task_events`，长文本列在最后；回填 `role_bindings`）、升级前快照（`VACUUM INTO`，文件名由纯函数 `backupURL` 挑空名、不覆盖已有的）、和 `role_bindings` 的双向同步、物理 Agent 池 `syncDiscoveredAgents`（合并纪律：只换运行态和占位显示名）与 `upsertAgent`、纯映射 `AgentPoolMapping`、`configureProject`（整事务，校验应用完之后的项目）、`createTask` / `transitionTask`（护栏 → 乐观锁 → 已结单 → 纯规则 → 互斥 → 熔断；物理快照；同事务的联动邮件）、`queryTasks`、`collaborationCountsLocked` |
| `Sources/StageBar/AgentMCPServer+Collaboration.swift` | 协作框架的 4 个增量 MCP 工具 `list_agents` / `configure_project` / `update_task` / `query_tasks`：工具定义 `collaborationToolDefinitions`（对外的 `toolDefinitions` = 原 6 个 + 这 4 个）、入参解析（`agent_id` 的 null / 空串 = 解除绑定；空串的 `model_id` = 清掉）、出参拼装、业务错误转成 `isError: true` + `{"error": {"code", "message", …}}` |
| `Sources/StageBar/AgentMCPConfigInstaller.swift` | 外部桌面 AI 工具的本地邮局 MCP 安全合并写入器（与 `AgentHookInstaller` 共用 `.stagebar.bak` 备份 / 原子写 / 无痕卸载红线）：支持已实测核对的 ZCode（`~/.zcode/cli/config.json` `mcp.servers`）、MiniMax Code（`~/.minimax/mcp.json` `mcpServers`，`0o600` 权限）与 Gemini / Antigravity（`~/.gemini/config/mcp_config.json` `mcpServers`，兼容 0 字节空文件），改端口自动同步 |
| `Sources/StageBar/AgentSignalModels.swift` | Agent 工作状态信号的数据类型：`AgentWorkState`（`idle` / `working` / `waiting` / `justFinished`）、`AgentSignalSnapshot`（状态 + 细节 + 来源 `AgentSignalSource`：Hook / AX / 测试）、`AgentSignalRecord`、`SupportedAgentKind`（ZCode / MiniMax Code / Gemini 等支持的 Agent 与各自的能力）、`AgentHookSetupState` |
| `Sources/StageBar/AgentSignalMonitor.swift` | 信号中心：目录事件源零轮询监听各 Agent Hook 写入 `~/.stagebar/signals/`、Gemini 只读窗口探测兜底、同一应用多会话按 `waiting > working > justFinished > idle` 聚合；回到空闲后亮 20 秒「刚刚完成」（`justFinishedDuration`，用户切到该应用时由 `clearJustFinished(bundleID:)` 提前收掉）、失联降级、看门狗清理、设置页「测试状态灯」序列 |
| `Sources/StageBar/AgentAppAdapters.swift` | 「去处理」的客户端适配层：`AgentAppProfile` / `AgentAppAdapter` / `AgentAppAdapterRegistry`（按 `bundle_id` 分发；IDE 多窗口、单窗口 IDE（ZCode）、单窗口多对话（Gemini.app 实为 Antigravity / Claude / ChatGPT）、终端、通用兜底；`verifiedLocally` 的才允许只凭位置认输入框）；纯函数 `AgentWindowMatcher`（指定的关键字 > 文档路径在项目根目录下 > 标题整词命中；三档：唯一 / 多个 / 没有；不退回「包含」匹配）、`AgentProjectContextResolver`（顶栏「项目 · 分支」或面包屑对不对得上目标项目）、`AgentInputClassifier`（聊天输入框打分、代码编辑器与 IDE 内嵌终端一律不贴、`acceptsFocus(_:category:)`）；`AgentAXReader`（唯一的 AX 入口：后台串行队列、每次调用设超时、`AXManualAccessibility`、窗口快照 / 拉起 / 遍历 / 焦点读取 / 聚焦、只读诊断报告 `diagnostics(bundleID:)`；桌面感知用的 `interactiveElements`：按矩形 / 标题把 AX 窗口和窗口列表对上，再交给 `DesktopAXSummaryWalk` 遍历） |
| `Sources/StageBar/AgentMailDispatchService.swift` | 「去处理」的派发管线：指令模板（单行）、三种动作（填入并发送 / 仅填入 / 仅复制）、降级原因与提示文案（纯函数 `MailDispatchMessages`，每种降级都保证指令已在剪贴板里）、`MailDispatchEnvironment`（辅助功能 / 激活 / AX / 菜单 / 剪贴板 / 按键 / 时钟全部可注入，离线验证整套换成假的）、`SystemMailDispatchClipboard`（快照 → 写指令 → 发送后没被别人改过才还原）、`MailDispatchKeySender`（⌘V / 回车）、`MailDispatchActivation`、`MailDispatchMenuPrompt`（选窗口 / 选 App 的菜单）；管线：防连点 2 秒 → 权限 → 没关联就选 App → 按项目挑窗口（拉起后按标题 + 文档 + 位置把窗口认回来 `relocate`）→ 切前台 → 确认当前项目 → 定位聊天输入框并聚焦 → 焦点 / 非空检查 → ⌘V → 回车前复核（前台没变、焦点还在、指令确实贴进去了）→ 回车 → 还原剪贴板。任何一步拿不准都停下来，绝不代签；`raiseProjectWindow`（点角色行「切过去」的前半步：和派发共用 `pickProjectWindow`，按项目挑窗口并拉到最前，不贴字、不切 App——切 App 交给调用方走自己的切换链路，用户在选择菜单里取消时返回 `.cancelled`） |
| `Sources/StageBar/Views/MailDispatchViews.swift` | `MailDispatchButton`（左键 = 填入并发送，右键 = 仅填入 / 仅复制）、`MailDispatchMenuItems`、`MailDispatchToastView` + `MailDispatchToastController`（屏幕顶部居中、不抢焦点不接鼠标的提示条；目标 App 会被切到前台，窗口里自己的提示条这时看不到）、`MailDispatchSettingsSection`（设置页「一键处理」） |
| `Sources/StageBar/DesktopSurfaceBackend.swift` | 桌面感知的抽象层（`/desktop-mcp` 的工具与以后的云端定位只面向它编程，不写 `if kind == .macOSWindow`）：`SurfaceKind` / `SurfaceCapabilities` / `DesktopSurfaceInfo` / `CapturedFrame` / `DesktopAction` 与协议 `DesktopSurfaceBackend`；错误 `DesktopSurfaceError`（`code` 原样进工具结果）；纯函数 `SurfaceGeometry`（`mapNormalizedPoint`：0 ~ 1000 → Quartz 顶左逻辑坐标，不做 `max(0, x)` 截断、越界报错；`capturePixelSize`：长边 ≤ 1280）、`SurfacePrivacy`（隐私黑名单：Bundle ID 精确匹配 + 应用名兜底，没有绕过开关）、`SurfaceFilter`（幽灵窗口阈值与 `WindowController` 一致）、`DesktopAXSummaryWalk` + `DesktopAXAccess<Node>`（无障碍摘要的遍历与筛选规则，和 AX 调用解耦：密码框只读角色、文本输入框不带值、广度优先、节点数 / 深度 / 时限 / 数量上限） |
| `Sources/StageBar/MacOSDesktopSurface.swift` | 本机窗口后端（**P0-A 只读**）：`listSurfaces`（`CGWindowListCopyWindowInfo`，另取一次在屏集合标注是否在当前桌面）、`capture`（`SCContentFilter(desktopIndependentWindow:)` + `ignoreShadowsSingleWindow`，`SCScreenshotManager` 截屏后用 ImageIO 编 JPEG 0.8；复用的 `SCShareableContent` 过期就刷新重试一次）、`semanticSummary`（复用 `AgentAXReader`）、`mapNormalizedPoint`；读取 / 截屏前都重取窗口列表并过黑名单；全部外部能力收在 `MacOSDesktopSurfaceEnvironment` 里可注入（离线测试不需要任何权限）；`ShareableContentCache`（5 秒时效、显示器变化即作废；规则对齐 `TransitionOverlayController`，但独立一份）；`trySemanticAction` / `perform` 一律回 `read_only` |
| `Sources/StageBar/DesktopMCPService.swift` | `/desktop-mcp` 端点：`DesktopMCPTokenStore`（32 字节随机数的十六进制令牌，`~/.stagebar/desktop-mcp.token`；`O_CREAT | O_EXCL | O_NOFOLLOW` + 0600 直接建，权限被放宽就收紧，坏了只报错不覆盖，常量时间比较）、`DesktopSerialQueue`（异步串行执行器：同一时刻只有一个桌面动作在途，不占着线程等）、`DesktopMCPService`（鉴权不排队、超时从请求到达算起、JSON-RPC、`desktop_list_surfaces` / `desktop_observe` 两个只读工具，工具错误是 `{"error":{"code","message"}}`）、`AgentMCPServer.deferredWork(for:)`（这条路径的入口：开关关 → 403，没带 / 带错令牌 → 401）；总开关 `StageBar.desktopMCPEnabled.v1` 默认关、没有设置页，设计见 [docs/AGENT_DESKTOP_MCP.md](docs/AGENT_DESKTOP_MCP.md) |
| `Sources/StageBar/Views/AgentMailWindowView.swift` | 协作台窗口（界面文案是「协作台」，代码里的标识符、表名、MCP 工具名仍是 mail）：**默认第一屏是任务看板**（`MailWindowMode.board`，看板本体在 `Views/TaskBoard*.swift`），顶栏的 `Raw Logs` / `任务看板` 来回切；收件箱 / 发信的定位请求落到 Raw Logs，`MailFocusRequest.Intent.board` 落到看板；`openRawLogs(threadID:)` 是从看板的日志栏 / `Intervene` 跳过来的入口（选中那个协作单）。Raw Logs 是原来的信箱：顶栏、项目 / 角色侧栏（「全部角色」一行 + 角色行：上面两行点一下 = 按这个角色筛选中栏、再点一次取消；第三行是关联 App 的入口；右键有筛选 / 发起协作 / 交给它的 / 切 App / `去处理 N 条待处理动态 ▸` / `关联到 App ▸` / 指定匹配窗口 / 探测关联 App 的窗口元素 / 复制提示词）、右栏（协作单头：标题 + 操作按钮一行、`完整上下文 (N 条) | 仅看这条` 一行；消息卡片上发给非 owner 角色的带「去处理」；点开过单封时那一封加强调色描边并滚到视野中段；时序流消息卡片 `MailBodyText` 行内 Markdown，只放行 http(s) 链接）、写信面板、新建项目弹窗；`MailFocusRequest` 的「收件箱」= 按该角色筛选 + 选中它最新的一封未读（`showInbox` → `finishPendingInbox`，等中栏按新筛选读完再选）；中栏的列表与筛选在 `Views/AgentMailListViews.swift`；停靠栏上的入口按钮在 `Views/SidebarView.swift` |
| `Sources/StageBar/Views/AgentMailListViews.swift` | 协作台中栏与角色筛选的小组件：`AgentMailMiddleColumn`（`动态 | 协作单` + 发起协作；`全部 | 待处理` 或 `全部 | 进行中 | 已完成` + 角色筛选胶囊；按视图放动态列表或协作单列表）、`AgentMailMessageListColumn` / `AgentMailMessageRow`（一条一行：路由 / 时间 / 标题 / 摘要 / 状态 / 第几条；右键有 `去处理 ▸`）、`MailRoleFilterChip`（`交给 X ▾ ×`）、`MailAllRolesRow`、`MailRoleBindingMenuItems` / `MailRoleBindingControl`（角色与 App 的关联入口：行内菜单与右键子菜单共用同一份菜单内容）、`MailAppIcon`（含给 `Text` 行内图片用的 `inlineIcon`）；`AgentMailThreadListColumn`（主题列表）在 `Views/AgentMailWindowView.swift` |
| `Sources/StageBar/Views/StageAppIconBadge.swift` | 应用图标三角布局的共用组件：`StageAppIconBadgeView`（右上未读邮件红角标 + 右下 Agent 状态徽章 / 运行圆点，三种行视图共用；`unreadBadgeProtrusion` 决定角标探出图标外框多少）、`UnreadMailBadge`（1 ~ 99+）、`StageSlotNumberLabel` 与 `.stageSlotNumber(_:)`（左下角透明槽位序号，仅全局快捷键开启且槽位为 1 ~ 9 时显示） |
| `Sources/StageBar/Views/AgentSignalViews.swift` | Agent 工作状态的视觉语法与侧栏读取信号的 `AgentSignalContext` 环境值。三种状态全应用一致：工作中 = 低噪（图标角上不画点，小尺寸处是三点「输入中」）；刚刚完成 = 绿色圆徽章 + 白色 ✓；等待确认 = 略大的橙色圆徽章 + 白色 !（`AgentSymbolBadge` / `AgentStateBadge` / `AgentWorkStateMark` / `AgentStatePill` / `AppStatusDot`）；系统「减弱动态效果」下全部静止（`agentMotionIsReduced`，离线自测注入口 `agentMotionOverrideIsReduced`） |
| `Sources/StageBar/Views/AgentWorkStateDecoration.swift` | Agent 工作状态的容器级装饰，画在三种行视图的底色层（内容之下，压不到图标、未读角标与槽位序号）：工作中 = 底边内侧 2pt 灰色流光跑马灯（`AgentMarqueeBar`）；刚刚完成 = 翠绿薄底 + 底边常亮绿线，不在前台时加一圈绿描边；等待确认 = 暖橙薄底 + 呼吸竖条（`WaitingPulseBar`），不在前台时加橙描边。前台时行的强调色占了哪条边，装饰就让到另一条 / 另一侧；精简形态的竖条贴图标顶端对齐并封顶，够不到左下角的序号 |
| `Sources/StageBar/Views/AgentCollaborationOverviewView.swift` | 停靠栏协作按钮左键弹出的「AI 协作」速览浮层内容（项目切换、本地 MCP 状态、角色行：关联 App 图标 / `角色 · Agent` / 活跃与心跳 / 待处理数 / 有待处理时多一个「去处理」纸飞机 / `发起` 与 `交给它的`；点已关联 App 的角色行 = 切到它在关联 App 里的项目窗口（`StageStore.switchToMailRole`：先按项目把窗口拉到最前，再走和点击图标一样的切换链路）；面板宽 352pt，角色名和第二行都按档降级（`ViewThatFits`：先丢「· Agent」，第二行再去掉时间、再只留关联的 App），主信息不截断）；项目切换器的胶囊底色挂在 `Menu` 外面（整行做成一个 `Text`，原因同 `MailRoleFilterChip`）；第二行带关联状态（`已关联 X` / `自动关联 X` / `未绑定应用`，没注册过会话的角色写短一点给它留位置），右键有 `关联到 App ▸`；顶栏下面有一行任务概况（`N 个进行中`，熔断过的加红色提示；点一下打开这个项目的任务看板），所以面板高度是 顶栏 + `AgentOverviewMetrics.taskRowHeight` + 角色列表，没有项目时这一行留白占位；`MailFocusRequest`（打开协作台窗口时定位到项目与角色，或看板）与 `AgentOverviewMetrics` 贴边定位纯函数（面板本体在 `StageBarApp.swift`） |
| `Sources/StageBar/Views/AICollaborationSettingsView.swift` | 偏好设置的统一「AI 协作」Tab（将原 ACP 代理 / Agent 信号 / Agent 邮局三合一，偏好设置压回 4 个 Tab）：顶栏协作台总控、桌面端与 ACP 直连工具对等列表（一键接入 / 能力胶囊 / 无痕移除）、`MailDispatchSettingsSection`（在 `Views/MailDispatchViews.swift`：自动回车、单窗口直接填入、按 App 改提交键）、默认折叠的高级设置与手动配置区 |
| `Sources/StageBar/TaskExecutionGraph.swift` | 执行驱动的任务看板的纯规则（不碰数据库、不碰 SwiftUI，MCP 的 `query_tasks(include_graph)` 和界面共用）：`TaskIndex`（父子 / 依赖关系、`relationCounts`）、`TaskExecutionGraph`（有子任务画任务图、没有的画阶段图；节点状态 running / completed / waiting / needs_human / cancelled；线 `spawn` / `depends_on` / `transition`，打回是 `returned` + 节点上的 `retry_count`；最多 200 个节点）、`TaskGraphLayout`（自左向右分层：先定回线、列号取最长路径、列内重心排序、竖向居中；同样的输入算出来永远一样）、`TaskGraphMetrics`（`.standard` / `.board`）与 `TaskGraphViewport`（缩小到 0.7 为止、再靠滚动）、`TaskTreeRules.boardRows`（中栏的行：筛选、搜索、折叠）、`TaskBoardDetail`（右栏的数据 + 活动流按节点过滤）、`TaskIntervention`（人工恢复的选项：调高上限 / 不限次数 / 能回到的阶段）、`TaskBoardText`（节点角标、活动流摘要、提示文案、活动流开窗 `activityRows`——一次最多铺开最新的 300 条，事件和「每条之前的负责人」捆在一起） |
| `Sources/StageBar/Views/TaskBoardView.swift` | 任务看板的容器（协作台的第一屏）：`MailWindowMode`（`board` / `rawLogs`）、`TaskBoardView`（读邮局里的任务 / Agent 池 / 右栏详情，`Intervene` 走 `StageStore.resumeTaskFromBoard`，日志栏里的「去处理」；选中的任务和筛选放在 `AgentMailWindowView`，切去 Raw Logs 再回来还在原处）；邮局每写一次 `StageStore.agentCollaborationTick` 就加一，看板靠它重读 |
| `Sources/StageBar/Views/TaskBoardColumns.swift` | 看板左栏与中栏：`TaskBoardSidebarColumn`（`PROJECTS`：名字 + 进行中的任务数、熔断过的带红三角；`AGENT POOL`：状态灯 + 通道 + idle / busy / online / offline）、`TaskBoardTaskListColumn`（`All / Running / Blocked / Done` 筛选胶囊）、`TaskBoardTreeRow`（顶层任务卡片：标题、`Running · 3 parallel · Waiting 1/3` / `Needs Human` / `Done`、负责人、阶段；子任务是缩进的一行；行尾的折叠箭头只管展开 / 收起，不会顺带选中）、`TaskBoardListEmptyState` |
| `Sources/StageBar/Views/TaskBoardDetail.swift` | 看板右栏：`TaskBoardDetailHeader`（标题、`Driven by leader MCP`、交给人的任务才有 `Intervene` 菜单，其余只有一个去协作单的入口）、`TaskBoardGraphCard`（`Live Execution Graph (Runtime)`）、活动流（时间、`from → to`、阶段变更 / 打回 / 测试结果、偏差说明、`Returned` / `Circuit Break` 标签；点节点只看它的，`全部` 恢复）、`TaskBoardLogBar`（底部收成一行的 `Communication & MCP Log (N)`，展开看这个任务协作单里的邮件，`MailDispatchButton` 原样保留） |
| `Sources/StageBar/Views/TaskExecutionGraphView.swift` | 执行图画布：暗色点阵 + 贝塞尔连线 + 箭头 + 琥珀色 `retry #N` 回环（`TaskGraphPainter`，全用 `Canvas` 画），节点是原生卡片（`TaskGraphNodeCard`：能点、有无障碍标签；`TaskGraphStatusIcon`：在等上游的画成一个走了一部分的环）；位置全由 `TaskGraphLayout.compute` 定，这里只管画 |
| `assets/AppIcon.icns` & `assets/icon.png` | 最终定稿的「蓝底白人用力把星标 App 拖入容器」双色萌系 Apple HIG squircle 图标（**勿随意替换**） |
| `assets/MenuBarIcon.png` | 72×72 矢量轮廓模板图（`isTemplate = true` 自动适配深浅菜单栏，**勿随意替换**） |
| `assets/Mascot*.png` | 星标蓝帽糯米小人精灵图：`MascotPeek`、`MascotRun0~5`、`MascotWipe1~2`（四向拖入过场）与 `MascotHeavy1~2`（高内存扛 RAM 砖块提醒） |

---

## 4. 硬性工程规范与 macOS 避坑指南（必读）

### 必须遵守的约束
1. **保持零第三方依赖**：只使用苹果系统框架（`AppKit`、`SwiftUI`、`Foundation`、`CryptoKit`、`Carbon`、`ApplicationServices`、`Combine`、`ServiceManagement`、`ScreenCaptureKit`、`UserNotifications` 等）。
2. **只用公开系统 API**：严禁引入私有 SkyLight/CGS 框架（如 `SLSMoveWindowsToManagedSpace`）或要求用户关闭 SIP。macOS 15/26 在 SIP 下已封锁跨 Space 强移窗口，统一使用公开 API（`CGWindowListCopyWindowInfo`、`NSWorkspace.activeSpaceDidChangeNotification`、`AXUIElement`、礼貌重启收拢）。
3. **新增 `.swift` 文件注意 `build_app.sh` 通配符**：`build_app.sh` 只编译 `Sources/StageBar/*.swift` 和 `Sources/StageBar/Views/*.swift` 两层目录；若新建子目录必须同步更新 `build_app.sh`。
4. **避免 SwiftUI 编译器类型推断超时**：`SidebarView.swift` 已较大（约 90 KB），新增视图请拆分为独立小 struct 或拆分到新文件（如 `Views/SettingsView.swift`），不要把大段表达式堆进单个 `body`。
5. **并发安全与零警告**：本机为 Swift 6 工具链，注意 `@MainActor` 隔离（如 `ACPSessionController.id` 需为 `nonisolated let`，`ProcessMonitor` 为 `@unchecked Sendable`，异步闭包中捕获 `Sendable` 的 `NSRect` 而不要捕获 `NSScreen`）。

### 踩过的坑（严禁退化）
- **AX 窗口贴合顺序**：`WindowController.setWindowFrame` 必须保持 `Size → Position → Size → Position`。若先设 Position，WindowServer 会先把满屏宽窗口夹回 `x=0` 导致盖住左侧 StageBar。
- **切应用不可只调 `activate()`**：macOS 14+ Cooperative Activation 下 `.accessory` 应用调 `NSRunningApplication.activate()` 常被忽略且不会重建被关闭的主窗口。必须优先挑 `.regular` 进程并调用 `NSWorkspace.shared.openApplication(at:configuration:)`（`activates = true`）。
- **Space 探测过滤幽灵窗口**：`CGWindowListCopyWindowInfo` 必须继续过滤 `alpha < 0.05` 且尺寸 `< 200x160` 的隐形窗口，否则 Chrome/Electron 的隐藏窗口会误判为「在当前桌面」。
- **ACP 权限审批响应嵌套格式**：`session/request_permission` 回复的 JSON 必须是双层嵌套 `outcome: { outcome: "selected", optionId: "..." }`；按钮高亮判定为 `kind == "allow_once" || (isAllow && optionId.contains("once"))`（避免 `"reject_once"` 误染蓝）。
- **非激活面板中的 Tooltip**：SwiftUI 原生 `.help()` 在 `.nonactivatingPanel` 中不触发，必须继续通过 `FloatingTooltipController`（`.popUpMenu` 无边框面板、`ignoresMouseEvents = true`）显示。
- **菜单栏图标深浅适配**：`MenuBarIcon.png` 加载后必须设置 `image.isTemplate = true` 且 `image.size = NSSize(width: 18, height: 18)`。
- **颜色一律走 `Views/Theme.swift`**：严禁再写 `Color.white` / `Color.black` / `Color.blue`（验收：`grep -n "Color\.white\|Color\.black" Sources/StageBar/Views/*.swift` 只允许命中 `Theme.swift`）。卡片填充用 `Color.primary.opacity(...)`，纯色强调填充用 `Color.accentFill(...)` 且其上文字用 `Color.onAccent`。系统色 `systemGreen / Orange / Red` 的浅色变体在浅灰表面上几乎不可读（实测对比度约 1.2:1），状态色必须用 `Color.status*`。
- **停靠栏材质在浅色外观下不是深色**：`.hudWindow` 的浅色变体是中灰色，必须保持 `VisualEffectBackground(material: .hudWindow, lightMaterial: .menu)`，否则浅色模式下白字对比度失效。
- **中英混排里的波浪号会被渲染成长横线**：不要在修饰键符号后写「数字 + 波浪号 + 数字」（如 `⌃1~9`、`⌘⇧1~9`），改用 `⌃1 ~ ⌃9`、短横线 `–` 或纯文字 `Control+1~9`。
- **全局快捷键撞车无法检测**：Carbon 只拒绝同一进程内的重复注册（`eventHotKeyExistsErr`）；不同进程可以同时注册相同的全局快捷键且不报错，所以不要承诺「冲突检测」，只如实提示用户。
- **`LSUIElement` 应用没有默认主菜单**：`AppDelegate.setupMainMenu()` 不能删，否则 `⌘,`、`⌘Q` 与文本框的 ⌘C / ⌘V / 撤销重做全部失效；`undo:` / `redo:` 由响应链上的 UndoManager 响应、没有可直接引用的 Swift 方法，必须写成 `Selector(("undo:"))`——写成 `Selector("undo:")` 会触发 `no method declared with Objective-C selector` 警告。
- **本机 SDK 的几个命名差异**：`DistributedNotificationCenter`（不是 `NSDistributedNotificationCenter`）、`Task.sleep(for: .seconds(x))`；`@MainActor` 类型的默认参数若调用自身静态方法，该方法必须标记 `nonisolated`。
- **`ProcessMonitor.sample()` 每个节拍只能调用一次**：它以上一次调用作为 CPU 基线并全量重扫进程，同一节拍里为不同列表分别调用会让两次结果互相污染。受管应用与「全桌面运行中」的未接管应用必须合并成一次调用再按 bundleID 拆分（见 `StageStore.triggerImmediateSample()`）。
- **未接管应用不在主线程做 AX 探测**：AX 调用会被卡死的应用拖到超时。抽屉列表的 Space 状态只看窗口列表（`detectSpaceStatuses(…, axDetail: false)`），需要辅助功能的细节（原生全屏 / 全部最小化）只在抽屉展开期间由 `WindowController.axSpaceDetails` 在后台队列探测并设置消息超时。
- **`ZStack(alignment: .topTrailing)` 里的角标不要用 `layoutPriority`**：会让 `ZStack` 报告的理想高度坍缩（实测 53 → 36pt），相邻的说明文字压到图标上；溢出到图标外的角标用 `offset` + `fixedSize()`。
- **指定了签名身份就不能悄悄退回 ad-hoc**：`build_app.sh` 在 `STAGEBAR_SIGN_IDENTITY` 不可用时必须直接失败。静默回退会让 Release 的签名身份悄悄变化，用户应用内更新后辅助功能 / 屏幕录制权限全部丢失。自动探测只能用 `security find-identity -v -p codesigning`（`-v` = 已信任且可用于代码签名）。
- **自签名证书的三个实测事实**：① 未信任的自签名证书在 `find-identity -v` 里不可见，`codesign` 报 `no identity found`——所以 `setup_signing_cert.sh` 的「信任用于代码签名」不能省；② `security import` 只认传统算法的 `.p12`（`-keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1`），OpenSSL 3 的默认参数与 AES 变体都报 `MAC verification failed`；③ 证书必须带 `extendedKeyUsage = codeSigning`，否则 `find-identity -p codesigning` 不列出它。
- **macOS 自带 bash 3.2 会吞掉紧跟变量名的多字节字符**：`"$VAR」`、`"$VAR（"` 会报 `unbound variable`。脚本里变量后面紧跟中文 / 全角标点时一律写 `${VAR}`。
- **`onStateChanged` 只能在阶段变化时回调**：下载进度每 100ms 一变，若每次都回调，菜单栏右键菜单（`NSMenu`）会被高频重建。用 `UpdateCheckPhase` 归并，进度走 `@Published state` 驱动设置页即可。
- **`Text(AttributedString(markdown:))` 不会按块断行**：Foundation 的 Markdown 解析器只在属性里标记块边界、不含换行，而 SwiftUI `Text` 只渲染内联样式（加粗、链接），标题 / 列表项 / 段落会连成一段（实测）。`AutoUpdateOfferView.renderedNotes` 按 `presentationIntent.components` 的最内层块自己补 `"\n"` 与「• 」。
- **分组 `Form` 里 `ScrollViewReader.scrollTo` 的目标 `.id` 必须挂在 `Section` 上**：挂在会展开成多行的容器上不生效（实测滚动偏移始终为 0）。视图刚出现时同步 / 延后一拍 `scrollTo` 都不可靠（布局未稳定，实测只滚到一半），「打开时就在底部」改用 `.defaultScrollAnchor(.bottom)`。
- **`URLSessionDownloadTask` 的进度回调不是来一个字节报一次**：系统先缓冲再落盘，细流式的小块数据不会触发 `didWriteData`；总大小未知（`totalBytesExpectedToWrite <= 0`）时不报进度，界面必须有不确定进度条的分支。
- **`didFinishDownloadingTo` 返回后临时文件即被删除**：必须在该回调里同步挪进工作目录（目的地挂在 `task.taskDescription` 上），不能等 `didCompleteWithError` 再搬。
- **应用内更新只有「同一张证书」可以静默替换**：Ad-hoc → Ad-hoc 也必须弹确认框。Ad-hoc 的指定要求是 `designated => cdhash H"…"`，每次编译都不同，macOS 视为另一个客户端，辅助功能 / 屏幕录制权限照样失效。判断统一走 `UpdaterSupport.needsSignatureChangeConfirmation`，不要退回成只比较 `kind` 是否相等。
- **`URLSession` delegate 回调进主线程必须校验会话身份**：取消后立刻重新开始时，旧会话的完成回调（`URLError.cancelled`）会迟到；若不校验，它会以新任务的 `currentInfo` / `workDirectory` 走进 `fail()`，中止新下载并删掉新的工作目录。`downloadDidComplete(session:…)` 与 `reportProgress(_:from:)` 入口都是 `guard session === self.session`。delegate 队列与主线程之间传值用加锁存储（`UpdaterSupport.LockedStorage`）随同一个回调带走，不要靠两个无序 `Task { @MainActor }` 的先后顺序。
- **layer-backed `NSView` 的 layer 没有隐式动画**：AppKit 把 layer 的委托设为视图本身，`actionForLayer:forKey:` 对 `opacity` / `transform` / `position` 一律返回 `NSNull`。直接改 `layer.opacity` / `layer.transform` **不会产生任何动画**，包在 `CATransaction.setAnimationDuration` 或 `NSAnimationContext.runAnimationGroup` 里也一样（实测 `animationKeys()` 为空、`CATransaction` 的完成回调立刻触发、画面直接跳到终值）；对照组里不属于 `NSView` 的普通 `CALayer` 用同样的写法是会动画的。要动画就显式构造 `CABasicAnimation` 并 `add`（`TransitionOverlayController.animateLayer`），或者走 `animator()` 代理 / 窗口 `alphaValue`。
- **模型值 ≠ 屏幕上的值，验证动画必须确认动画对象真的挂上了**：上一轮探针只读 `layer.opacity` 这类模型值，隐式动画被屏蔽的 bug 照样「17 项全过」并装进了真机——模型值会立刻变成终值。离线验证 layer 动画要看 `animationKeys()`、`CABasicAnimation` 的 `toValue` / `duration` 与各段动画的启动时刻；离屏窗口没有 render tree，`layer.presentation()` 返回 nil，读不到中间插值。另外窗口 `alphaValue` 的 `animator()` 动画在离屏窗口里、系统高负载时可能整段不推进（定时器照常触发）：这类用例要按「环境停滞」跳过并说明，不能当作产品失败，也不能靠放宽断言蒙混。
- **过场动画：先盖上再切换，退场不早于淡入完成**：真机反馈原实现「完全没看到，只闪了一下 / 原 App 抖了一下」，原因有三——遮罩还没站住就发了切换（硬切之后才补一层雾）；退场早于淡入完成，雾面升到一半就开始散；截图与眼前画面一模一样，只做淡出几乎察觉不到。现在切换固定在遮罩就位后才发出（毛玻璃等淡入完成，截屏晚一帧），毛玻璃有最短停留，截屏退场带缩放 / 雾面 / 目标图标。不要为了「零延迟」把切换提前回去：要零延迟的用户选「关闭」。
- **被打断的 layer 动画必须 `removeAllAnimations()`**：只复位模型值的话，上一次退场做到一半的动画会继续驱动画面的表现值（新一张旧画面接着往下淡、动画结束又跳回不透明）。`resetLayer(of:alpha:)` 在撤遮罩与每次入场前都会做这件事。
- **本地 HTTP 端点必须校验 `Origin` / `Host`（写请求还要校验 `Content-Type`）**：只绑定 `127.0.0.1` 挡不住网页——浏览器对 `text/plain` 的跨域 POST 不发预检，任意网页都能往 `http://127.0.0.1:<端口>/mcp` 盲写（修复前实测可以借此调用 `send_mail`），改写 `Host`（DNS 重绑定）还能读走响应；MCP 规范也要求服务端校验 `Origin`。`AgentMCPServer.rejection(for:)` 是所有请求的第一道关：带 `Origin` → 403，`Host` 不是 `127.0.0.1` / `localhost`（至多跟一个 `:端口`，端口必须是 1 ~ 5 位数字）→ 403，`POST /mcp` 的 `Content-Type` 不是 `application/json` → 415。端口要整段校验：按「最后一个冒号」切会放行 `127.0.0.1:18421, evil.example`（回归用例抓到的）。不要为了「兼容网页版客户端」放开——本服务没有鉴权、不发 CORS 响应头，网页本来就读不到响应，放开只会多出跨站写入这条路；Node / Python / curl 写的客户端不带 `Origin`（实测），不受影响。
- **SQLite 表里的大字段必须排在最后一列**：`messages.body` 放在中间时，排在它后面的小字段（`status`、`created_at`、摘要）会跟着进溢出链，读一个几百字的摘要也要把整条正文走过的页挨个翻一遍。实测 200 封 × 300 KB 的库：原始实现一次概览 670 ms；改成在查询里 `substr(body, 1, 400)`、或把摘要列加在 `body` 后面，仍有 40 ~ 50 ms；`body` 放最后一列并预存 `body_preview` 之后 4 ~ 9 ms。`migrateSchemaLocked()` 负责把旧布局整表重建。改这一段前先用 200 封 × 300 KB 的数据量一遍概览耗时，并拿一个没有 `body_preview` 列的旧库验证迁移。
- **Agent 写的正文不能原样交给 Markdown 解析器**：`AttributedString(markdown:options: .inlineOnlyPreservingWhitespace)` 会悄悄改写代码味的文本（实测）：`__init__.py` 显示成 `init.py`（双下划线当成加粗）、`C:\Users\test\.ssh` 丢掉 `\.`、`2*3*4` 显示成 `234`、`Array<T>` 被套上代码样式。`MailMarkdown.neutralized(_:)` 在解析前先处理一遍：行内代码与带协议头的 URL 原样跳过；其余部分转义反斜杠、尖括号、ASCII 字母数字之间的单个星号、紧贴斜杠的星号、`__标识符__`、`&…;` 实体；三个及以上的反引号（围栏代码块）整块按普通文本显示——行内解析不认「块」，交给它会把语言标签和第一行代码粘成一段、换行压成空格。「字母数字之间」只算 ASCII，把中文也算进去会误伤「，*强调*」这种常见写法（截图里发现的）。不放行的链接要手动去掉链接样式（`MailMarkdown.rendered(_:)` 末尾），否则 `file://` 看起来能点、点了没反应。改这一段前准备一批代码味的样本，逐条对照渲染前后的文字。
- **在队列上执行的回调里析构，不能再对同一个队列 `sync`**：`AgentMCPServer` 的回调都在 `serverQueue` 上跑，`guard let self` 会在执行期间持有强引用；最后一个外部引用若恰好在这段时间被放掉，`deinit` 就发生在 `serverQueue` 上并调用 `stop()`——对当前队列 `dispatch_sync` 会被 libdispatch 判定为 bug 直接 abort（不是静默等待）。`stop()` 先用 `DispatchSpecificKey`（`init` 里 `setSpecific`，`DispatchQueue.getSpecific(key:)` 判断）确认不在 `serverQueue` 上才 `sync`。凡是「`deinit` 里对串行队列 `sync`」的类都有这个问题。
- **同一个 `VStack` 里放两个 `ScrollView` 会把高度对半分，与内容多少无关**：邮局左栏原先项目列表只有 1 条却占 291pt，下面的「协作角色」被压到 203pt、最后一行被切。要「内容多高就多高、超过上限才滚动」的列表，得把内容高度量出来再 `.frame(height:)`（`.background { GeometryReader { Color.clear.preference(key:…) } }` + `onPreferenceChange`）。
- **`LazyVStack` 量出来的高度不可靠**：没实例化的行按估计算，同一份数据一次量出 233pt、一次 223pt，列表底部的行被裁掉一条。要按内容定高的容器用 `VStack`（角色 / 项目这种几十条的列表不需要惰性）。
- **`overlay(alignment:)` 里直接写在 `if` 中的视图，对齐参考线不生效**：`.alignmentGuide` 挂在条件里的视图上会被外层的条件包装吞掉，视图按默认参考线贴边摆放（实测：未读角标的右缘与图标框右缘重合，注释里写的「中心落在图标右上角」并没有发生，离线检查当时只比对角标外框、没比对它和图标框的相对位置）。参考线要挂在包住条件的 `Group` 上；同样写法放进 `ZStack` 的 `if` 里则是生效的。
- **「减弱动态效果」下，循环动画的终态不能指望动画自己走过去**：呼吸竖条原先靠 `repeatForever` 从「55% 透明、缩到 62%」呼吸到满，关掉动画后状态变量永远停在起始值，竖条成了一根半透明短条（离屏截图抓到的）。减弱动态效果时必须把静态形态显式画出来（不挂缩放与透明度），跑马灯与三点同理。
- **离线探针里的「在前台」要设 `store.frontmostBundleID`**：行视图拿到的是 `store.metrics(for:)`，它的 `isFrontmost` 每次按 `frontmostBundleID` 现算，只改 `metricsByBundleID` 里的值不生效——探针会一直渲染成「不在前台」却看不出报错。
- **图标上的角标与容器级装饰要按形态避让**：未读角标探出图标外缘的量由行视图按形态给（精简形态横向 50%，展开形态图标右边紧跟着标题，只给 15%）；等待确认的呼吸竖条在精简形态居中的话下端会撞上左下角的槽位序号，改为贴图标顶端对齐并封顶（芯片 6pt 起 18pt 长；精简格子 7pt 起，前台让到右侧那一角时上下都有角标，14pt 起 14pt 长）。这类碰撞离线检查一开始没抓到（只查「徽章在不在」），是放大截图看出来的：状态类改动的检查要量装饰与序号 / 角标的相对位置，并逐张看放大图。
- **`Menu` 的无边框按钮样式会把 label 里的「Image + Text」拍平成原生按钮的「图片 + 标题」**：图片按原始尺寸、标题按系统 13pt 画，挂在 `Text` 或外层 `HStack` 上的字号和颜色全都不管用；`Image(nsImage:)` 上的 `.resizable()` / `.frame()` 也管不住（实测 11pt 的图标画成 26pt、角色行被撑高 15pt；用小探针把 11 种写法逐个渲染过）。可靠写法：整行做成一个 `Text`，图标当行内图片——SF 符号直接写进字符串，`NSImage` 先用 `NSImage(size:flipped:drawingHandler:)` 包成目标尺寸（`MailAppIcon.inlineIcon`）——字号和颜色直接挂在 `Text` 上；胶囊底色这类背景挂在 `Menu` 外面的容器上（label 里的 `padding` / `background` 在离屏截图里不出现，速览浮层的项目切换器就是这样）。`Canvas` / `ImagePaint` 在离屏截图里画不出来，不要用它们画图标。
- **`ViewThatFits` 只占所选那一项的宽度**：选中的那一项不会自己撑满，整条会飘在父视图正中（中栏筛选条的离屏截图）。要靠左就再包一层 `.frame(maxWidth: .infinity, alignment: .leading)`。
- **「刚打开的窗口带着定位请求」会被「选出项目」的收尾清掉**：`onChange(of: selectedProjectID)` 在窗口第一次选出项目时也会触发（旧值是 nil），它清角色筛选的动作把 `onAppear` 里紧接着处理的定位请求刚设好的筛选清掉了，结果「查看收件箱」落到全项目最新的一封、而不是发给那个角色的。按旧值区分：旧值是 nil 就没有上一个项目留下的状态要清。定位类改动的离线检查要覆盖「带着定位请求新开一个窗口」这条路，不能只在已经打开的窗口里发请求（第一轮就是这样漏掉的）。
- **右栏主题头里不要和标题抢同一行**：把 `完整上下文 | 仅看本封` 放在标题那一行时，窗口 1060 宽标题就被截成几个字、「创建者 · N 封邮件 · ID」折成竖排，880 宽时更糟。现在固定两行：标题 + 操作按钮，主题信息 + 切换（放不下时切换单独一行）。标题旁边只能放宽度固定的东西。
- **枚举的 `none` 遇上 `Optional` 比的是 nil**：`role?.bindingSource == .none` 不是在和枚举的 `.none` 比（Swift 只给一句「assuming you mean Optional<…>.none」的警告），回归用例会因此假通过。可选值要和枚举的 `.none` 比较时写 `.some(枚举名.none)`，或者先解包。
- **一行放不下时，先被压缩的是 `Text` 标签**：写信框那一行（`发件` + 输入框 + 箭头 + `收件` + 输入框 + 菜单 + 铅笔）在最小窗口宽度 880 下差 8pt 左右，两个输入框是 `frame(width:)` 定死的，`HStack` 就把「收件」压成竖排两行（「发件」刚好挤过去），不报错、数字检查也全过，只在 880 宽的截图里才看得出来。定宽的输入框写成 `.frame(minWidth:idealWidth:maxWidth:)`，放不下时让它先收窄，标签保持单行。窄宽度下的检查要逐张看截图。
- **模拟输入之前，先把「该往哪儿贴」确认到位（「去处理」的六条实测结论）**：① 后台 App 的 `kAXWindowsAttribute` 可能是空数组，`AXMainWindow` / `AXFocusedWindow` 却读得到那扇窗口（macOS 26 上的 Antigravity）——窗口列表为空时要退回这两个；② 把项目窗口拉到最前之后 `AXWindows` 的顺序会变，旧下标可能已经是别的项目的窗口——重新读之后要按标题 + 文档 + 位置把刚才那一个认回来，认不回来就降级，不要退回主窗口；③ 系统级的 `kAXFocusedUIElementAttribute` 对 Electron 和原生应用都可能读不到，焦点要按应用（`AXUIElementCreateApplication(pid)`）读；④ Electron 的无障碍树是异步长出来的，要先设 `AXManualAccessibility`，被隐藏的 App 可能只有十来个节点，一个输入框都没读到就等一等再读，读不到窗口就先切到前台再读；⑤ ZCode 输入框的占位文字随状态变（实测两种），不要写死——没在本机探测过的 IDE 才要求聊天关键词，探测过的按位置和结构认；⑥ 终端的 `AXValue` 是整屏文字、永远非空，终端的文本区自己就带 `terminal / xterm` 字样，终端类 App 不做非空检查、也不把它当代码编辑器。
- **标题匹配只认整词，不退回「包含」**：项目 `Stage` 会「包含」在 `StageBar — Cursor` 里，那是像但不是的窗口。判断词边界时汉字不算词字符（汉字之间没有词界，「邮局」要能对上「邮局重构」）。
- **界面文案和落库 / 落 UserDefaults 的值分开**：协作台统一文案时只改 `label` / `title`，`MailListViewMode` 的 `rawValue`（「单封 / 主题」）是已经存进用户 defaults 的值，改了会让用户记住的视图失效；状态枚举的 `rawValue` 是数据库和 MCP 共用的值，也不能动。MCP 工具描述与给 Agent 的接入提示词是对 Agent 说的，保留「邮件 / 未读 / 已读」的说法，和工具语义一一对应。
- **`URL(fileURLWithPath: "")` 指向的是进程的当前目录**：拿「App 的安装路径」转 URL 取名字时，路径为空（没装）会得到当前目录的名字，在 App 里是 `/`。先判空。
- **假环境测试要做变异验证**：派发管线第一次全绿之后，逐个把守卫拆掉再跑（在 /tmp 的副本里改），第一轮 18 个变异只杀死 13 个——其中「拉到最前之后还用旧下标」能活下来，是因为假 AX 从第一次读窗口起就给出了切换后的顺序，那条用例根本没测到重排。先确认每个变异确实被某条用例抓住，再相信全绿。另：被假剪贴板替掉的真实实现（`SystemMailDispatchClipboard`）要单独测，给它一个可注入的 `NSPasteboard`，用一块独立命名的粘贴板，不碰用户的剪贴板。
- **编译失败之后不要再跑旧二进制**：harness 的 `build.sh` 失败后紧接着的 `run.sh` 会拿上一次的二进制跑出一份全绿。跑之前比对二进制和源码的新旧，不如就直接拒绝运行。
- **速览浮层角色行：主信息必须完整，放不下时按档降级**：行尾有「去处理」「发起」「交给它的」之后，带角标的行里文字格只有 117pt 上下（面板 352pt；336 的时候只有 101pt）。角色名用 `ViewThatFits`（放得下就带「· Agent」，放不下只留角色名）；第二行也分三档：完整 → 去掉时间（「活跃 · 自动关联 Gemini」）→ 只留关联的 App。不要用「给次要文字让位、让它被截断」的写法：最次要的那段会被挤成一个孤零零的「…」。往这一行再加东西之前先量文字格（`NSHostingView` + `GeometryReader` + `cacheDisplay`，不用开窗口），并逐张看放大图——这一回数字检查全绿，问题只在截图里。
- **SwiftUI 的无障碍树在离屏 harness 里读不到**：harness 进程是 `.prohibited`、窗口在屏幕外，三种办法都试过——按类型转换拿子节点（SwiftUI 的无障碍节点不遵守协议、子节点返回 nil）、`perform` 调 `accessibilityAttributeValue:`（开了 `AXEnhancedUserInterface` 也是 nil）、用无障碍客户端接口查自己的窗口（没有 `AXWindows`）。要点的图标按钮按像素或定死的几何找（角色行的位置由 `AgentOverviewMetrics` 定死，横向的位置跟着 `AgentOverviewMetrics.width` 算），文字的位置用识别出来的文字框。
- **离屏读字的三个坑**：① `Stage.lines` 是出图那一刻识别的，点完要重新出图再断言；② Vision 把正文字号的「条」读成「封」、「交给」时而不稳、小写 l 读成大写 I——按位置认（角色筛选胶囊在「动态」视图里是筛选条第二行、分段控件右边；在「协作单」视图里被挤到第三行且靠左），比角色名时抹平 l / I / 1；③ 种子数据里不要出现检查里要数出现的词。
- **假环境要照着真实行为建模，时间用假时钟**：① 聊天 App 发送之后输入框会清空，假环境不清空的话下一次「去处理」会撞上「输入框里已经有内容」的保护，后面的用例连锁失败；② 防连点看的是时钟：机器忙的时候 `spin(1.2)` 实际能跑出两秒多，防抖就过期了——把 `now` 注入成假时钟，用例里拨快它；③ 「别的项目的窗口」连文档路径也得是别的项目，否则按文档路径就对上了。
- **探针里要拦下会真的切 App 的调用**：角色行点击的最后一步是 `activateApp(forMailRole:)`（`openApplication` / `selectApp`），harness 用的假 bundle_id 又是本机真装着的 Cursor——不拦下来就会把用户正在用的 App 切到前台。`sync.sh` 的补丁 (d) 在 /tmp 副本里把它换成记一笔。新加任何会「切 App / 发按键 / 写剪贴板」的路径，先想清楚 harness 里走到它时会发生什么。
- **测试里的钩子用完要摘**：在「弹选择窗口菜单」上挂钩子、想在「去处理」进行到一半时插进一次别的调用——钩子留着不摘，下一条用例再弹菜单又会进钩子，异步递归转不出去，整个测试进程挂死（杀掉才退出）。只该触发一次的钩子，用完立刻置 nil。
- **`JSONSerialization` 遇到 `CGRect` / `CGSize` / 可选值时抛的是 Objective-C 异常**：不是 Swift 错误，`try?` 拦不住，进程当场退（探针里把 `CGRect` 直接放进字典，`dataWithJSONObject:` 抛 `NSInvalidArgumentException`）。进 JSON 的矩形和尺寸用 `jsonObject` 写成显式字典，可选值先解包再放。
- **连接上的异步请求「在途」期间要同时停两件事**：不再消费后面的请求（HTTP/1.1 的响应必须按请求顺序发），也**不再从连接读数据**——缓冲区的字节上限要到解析下一条请求时才检查，这几秒里继续收就等于没有上限，停下来让 TCP 对发送端形成背压。另外客户端半关闭（发完就关发送方向）时要把在途请求算作「还有待发送的」，否则响应还没回来连接就被关了。回调要带编号：超时处理过的请求，迟到的响应直接丢。回调也不管它从哪个线程来，一律绕回连接所在的队列、**推到下一拍**再处理——在回调里同步接着消费连接，会和多条路径同时动同一段状态。
- **异步请求的编号要一次一个、不复用**：发号器只增不减，「在途的那一个」另存一个字段、完成时清零。每条请求都从 1 重新发的话，上一条遗留的兜底计时器到点时会认下一条正在途的请求（它拿到的也是 1），把它错杀成 504 并断链——同一条 Keep-Alive 连接上，前一条到达后 10 ~ 30 秒之间再来的、到 30 秒还没回完的请求都会中招。测试要覆盖「旧计时器在后续请求在途时触发」这个时序；只测「回完之后没有多余的 504」抓不到。
- **排队的请求也得有人计时**：桌面请求的超时从**请求到达那一刻**算起（排在别的动作后面的时间算在内）。计时如果等轮到自己才开始，排在卡死动作后面的请求没人计时，只能等连接层兜底。已经回过 504 的请求之后排到自己时**不再执行**（客户端已经按失败处理了，不能再有桌面动作悄悄发生）。鉴权不进串行队列——它不是桌面动作，卡住的动作不该拖慢 401。
- **单窗口截屏忽略阴影的属性是 `SCStreamConfiguration.ignoreShadowsSingleWindow`**（macOS 14 起）：设计单写的 `SCStreamConfiguration.ignoresShadows` 在本机 SDK 上不存在，`SCContentFilter` 上也没有。照 SDK 头文件写，别照文档抄。
- **本机工具链（Swift 6.3，Swift 5 语言模式）的几个编译坑**：`async` 函数里直接调 `NSLock.lock()` 是警告（Swift 6 模式下是错误）——锁的用法收进同步的小方法；`Result` 的失败类型必须是 `Error`；默认参数里不能写 `Self.`；`Task.value(timeout:)` 不存在，要超时就自己拿「先到先得」的出口做。
- **令牌文件直接以 0600 建**（`open(O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)`）：先写再 `chmod` 会有一小段所有用户可读的窗口。路径上是符号链接时读不出、也不跟着写；权限被手工放宽了就在读的时候收紧；**内容不对时不要覆盖**（令牌一换，所有客户端都要重新配置），报错让人看一眼。
- **遍历无障碍树的规则要和 AX 调用解耦**：「密码框除了角色什么都不读」是隐私保证，得能一行一行地测。规则放进纯函数（`DesktopAXSummaryWalk`，节点属性由 `DesktopAXAccess<Node>` 提供），正式环境包 `AXUIElement`，测试喂假树并记录每个节点上读过哪些属性。`truncated` 要多收一个控件才判断得准（只看「数量撞到上限」会把正好等于上限的也标成截断）；时限 / 节点数到了上限而没走完也算清单不完整。**解耦之后，包着真实系统调用的那一层（`AgentAXReader.desktopAXAccess`）假树一行都测不到，要另外在真实接口上验**：起一个自己的、不透明、放在所有屏幕之外的窗口当靶子，让产品的真实代码去读它。2026-12-10 就是在这一层漏了「动作列表按属性读」的错误——离线几百项全过、变异全抓住，真机上却永远拿不到动作名。
- **无障碍的「动作列表」不是属性**：本机 SDK 的 `AXAttributeConstants.h` 里没有 `AXActionNames` 这个属性常量，按属性读在真机上只得到 `attributeUnsupported`（-25205）、永远是空数组；要用 `AXUIElementCopyActionNames`。Swift 里找不到 `kAXActionNamesAttribute` 不是「没导出」，是这个属性本身已经不在头文件里了。
- **批量改脚本时 perl 替换串里的 `$W` 会被当成 Perl 变量**（变成空串，把 freshness 检查脚本改坏）：转义成 `\$W`，改完 `bash -n` 并读回来核对。
- **测试脚本里不要有任何删除**：变异脚本的输出目录已存在就报错、换新目录（2026-12-05 之后不对变量路径做递归删除）。测试里的 `try!` 会把测试进程带走并在系统诊断报告里留文件——用 `try?` 配一条会失败的用例。
- **SQLite 的版本化迁移**：`PRAGMA user_version` 的读写都在连接上做，写在事务里（SQLite 的 DDL 也回滚）；协作框架的升级放在 `createSchemaLocked()` 最后、原有的 `messages` 整表重建之后，版本不够才跑、升过直接返回。`inTransactionLocked` **不能嵌套**——新逻辑一律「对外的函数自己开事务，带 `Locked` 后缀的函数只在已有事务里被调用」，`AgentMailStore.swift` 里已有的函数要给新文件用就放开 `private`，别在扩展里再抄一份。回填只认非空的 `bundle_id`：空串那一行是「用户明确取消关联」，角色要建出来但不绑 Agent。
- **`VACUUM INTO` 做升级前快照的三个事实**：不能在事务里跑；目标文件已经存在时直接失败、不会覆盖；失败分支删掉的必须只能是这一次自己写的半成品——所以「写快照」和「收紧权限」要分成两步，权限那一步失败不能把已经写好的快照一起删掉。文件名只到秒的话，同一秒里的第二次尝试（升级前一步就崩了又立刻重启）会失败，再把上一份**好的**快照删掉——2026-12-10「去掉版本判断」这个变异在 293 项里存活，追下去才发现。所以先用 `AgentMailStore.backupURL(…exists:)` 挑一个空名（同名往后加 `-2`、`-3`），这个函数直接测；`exists` 收到的是完整路径（只传文件名的话永远查不到）。
- **自动发现往池子里并数据，要有「没有变化就什么都不做」的纪律**：`syncDiscoveredAgents` 只换运行态和还是占位符的显示名（占位符 = 等于 Bundle ID / 命令路径 / ID），行没变就不写、不调 `notifyChange()`——它会触发界面概览重算。测试靠数 `onChange` 的次数和比对 `updated_at` 来盯；要让名单里缺的那一行**已经是下线**之后再同步一次同样的名单（只盯「刚下线那一次」抓不到「没变化也重写」的变异——那一次本来就该写）。
- **状态映射的每一个输入都要有触发点**：`currentAgentPoolUpdates()` 读 8 样状态，第一版只接了其中 5 样的变化——developer 复审抓到「桌面 Agent App 启动 / 退出、辅助功能权限翻转」之后没触发同步（2026-12-10），我顺着查又补了「真实握手把 ACP Agent 升级成 verified」。写这类「把 A 映射成 B 写进库」的胶水时，把读到的每个输入列出来，逐个问「它变了谁来叫我」，特别是**不在定时扫描里、由用户动作或别的组件改掉**的那些。离线环境里没法真的启动 / 退出一个 App，接线只能用读源码的结构检查盯着（`wiring.py`）；这类检查要先在真实源码上全绿，再做「故意改坏」的自测——检查本身就红的时候，自测里的「抓到了」是假阳性（W11 那条我先写错了模式，自测照样全绿）。
- **`Character` 没有 `isControlCharacter`**（那是 `Unicode.Scalar` 的属性）：判断控制字符用 `string.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }`。
- **字符串插值里不能嵌字符串字面量**：`"\(names.joined(separator: ", "))"`、`"\(x ?? "")"` 在本机工具链上直接报 `unterminated string literal`——先算成局部变量再插值。另外遇到过一行「五个插值 + 较长中文」的字面量（`ProjectRolePolicy` 里同模型互斥的报错）只在特定上下文里报同样的错，删掉任意一个 ASCII 字符或拆成两行用 `+` 拼就过，根因没有定位：遇到就先拆行，别去猜。
- **`@MainActor` 类型上的 `static let` 日志器不能在 `Sendable` 闭包里用**（后台队列里要打日志就把它放到文件作用域）。
- **断言的期望值要自己先算一遍**：协作框架的套件第一遍 293 项里 8 项没过，7 项是期望写错（`rowsKey` 按列名排序、正文入库时去掉末尾空格、忘了自己前面结过单……），1 项才是真问题（`configure_project` 显式传的 `root_path` 不生效）。测试没过先分清是哪一种，别急着改产品。
- **变异测试里存活的，先分三类再动手**（2026-12-10 协作框架第一轮 89 个变异：11 个存活 + 1 个编译不过）：① 断言没戳中那个分支——`contains("失败")` 被摘要里碰巧出现的同一个词满足、数快照只数 `pre-v0-`（重跑迁移留的是 `pre-v1-`）、「应该报错」的调用换成另一个原因也被同一个错误码满足、`cli` 通道的用例给了一个前缀就不对的 ID；② 等价变异——被改的那行本来就没有可观察的作用（`NSNumber as? Bool` 本身就认 0 / 1；多余的 `touched` 参数），删掉多余的代码或如实说明；③ 真的缺用例（「结单不受熔断影响」「结单不能流向 needs_human」）。写「应该报错」的用例时其余字段要给全，让它在有缺陷的版本下真的能成功；写「某个字段 = X」时认整行 / 整个字段，别用子串；一个变异只改一个条件，替换串要先保证能编译。
 - **`GraphicsContext` 里路径不能用 `draw(_:at:)`**：它只收 `Text` 和 `ResolvedSymbol`；路径要 `fill` / `stroke`，填充色靠 `with:` 传（`context.fill` 是方法，不是能赋值的属性）。执行图的点阵画成一条路径、一次 `fill`。
 - **树的搜索要往下走**（Phase 1.5 看板中栏）：遇到「自己没命中」的父任务不能跳过整棵子树，否则两层以下命中的子任务永远看不见——只跳过整棵子树都没有命中的，搜索时也不看折叠状态。是新写的用例抓到的真缺陷。
 - **「换没换负责人」不能拿操作人和负责人比**：`task_events.from_role` 是操作人（planner 推进 developer 负责的任务时两者天天不同），要比这件事前后任务的负责人。
 - **不带 `to_stage` 的 `reject` 停在原阶段**（只加打回计数）；要让任务回到上一个阶段，`reject` 必须带 `to_stage`。
 - **布局的平局规则用的是图里的节点顺序，不是创建先后**：任务图的节点按「一层一层往外」排，三层树这样排天然不交叉——测重心排序要造真正会交叉的夹具（两个汇合任务建的先后，和它们各自等的分支上下相反）。
 - **执行图的画布大约 560pt 宽**：节点 126pt、列间距 32pt 时五列（design → implement → review → test → done）缩到 0.7 正好放下；节点加宽到 136 就放不下，最右的节点被裁掉。改 `TaskGraphMetrics.board` 前先算这一笔。
 - **离屏测试读小字**：胶囊里的数字会被识别成带圈数字（`7` → `⑦`），筛选胶囊 `All` 时而读成 `AII` / `AIL`；缩到 0.7 之后的节点文字识别不出来——这类断言换成像素判断。
 - **滚动列表「打开就在底部」的三个实测结论**（Phase 1.5 看板活动流）：① `LazyVStack` + `.defaultScrollAnchor(.bottom)` 会留出整条空白的行（懒加载的行按估出来的高度决定铺不铺）；② 不懒加载的 `VStack` + `.defaultScrollAnchor(.bottom)` 压根不贴底——离屏实测这个锚点只在内容尺寸变化时生效，`VStack` 第一遍布局尺寸就定了，锚点一次都没用上（设置页那条在分组 `Form` 里是实测可用的，但别外推到这里）；③ 可靠的做法是信箱主题视图那一套：滚动视图先铺出来、数据晚一拍（`onAppear` / `onChange`）再放进去，`ScrollViewReader.scrollTo(_:anchor: .bottom)` 带动画滚一次，0.18 秒后不带动画校正一次。条目少时直接设 `.bottom` 还会整块贴底、上面留一大片空白，所以别用锚点，用 `scrollTo`（放得下时滚到底就是顶）。
 - **视图里「晚一拍才铺出来的数据」不能和当前这一拍算出来的下标混用**：活动流把事件延后放进滚动视图，而「每条之前负责人」的下标是当场按新数据算的，点节点的那一拍旧条数配新数组 → 数组越界崩溃。算好的东西捆成一份（`TaskBoardText.ActivityRows`）整体换，或者取下标前判长度。
 - **`NSMenu` 的弹出窗口离屏拦不住**：从屏幕外的窗口里驱动 `Menu`，菜单窗口会被系统拉回主屏左下角（真屏幕上看得见），而且往队列里塞的拖动 / 松开事件并不选中菜单项。离屏 harness 不要去点 `Menu` / 下拉菜单，这一步只能真机验。
 - **连线端点的箭头朝向由「线从哪个方向进节点」决定，而且要按形状验**（执行图，`TaskGraphPainter.arrowhead(tip:direction:)` 三种：`.right` / `.up` / `.down`）：第一版只会画竖着的三角，前进的线的箭头也朝下。当时的离屏检查只量了「有没有这种颜色的像素、有几块」，全绿，是 planner 复审看出来的。现在按三角形的形状量——底边在尖的哪一侧（朝右的在左边且上下对称、朝上的在下方、朝下的在上方），尖的位置用和视图同一套纯函数算（布局 → 放不下就缩小 → 居中），不靠像素去找。**凡是「方向 / 形状」类的属性，只量颜色和数量等于没量。**
 - **按像素找节点卡片要腐蚀，别信 `minX` / `maxX`**：连线和箭头抗锯齿的边缘只有 1px 宽，颜色正好落进「节点底色」的容差，色块会顺着线往两头长几十像素（朝右的箭头探出节点左边 5.5pt，卡片左右两头都会被拉长，还会随这条线有没有被高亮而变）。只认「自己和上下左右 3px 处都是节点底色」的像素，色块才是卡片本身；画布上的点阵中心也落在节点底色的容差里，腐蚀顺带把它滤掉。
 - **协作台的第一屏是任务看板**：旧的信箱检查（离屏 harness 里那 10 处）要从 `AgentMailWindowView(store:initialMode: .rawLogs)` 进；速览浮层的角色行几何是 `74 + 任务行 30 + 58i ~ 128 + 任务行 30 + 58i`。
 - **变异测试的补充**：把 `if let x = …` 改成 `if false` 的变异编译不过（后面还在用 `x`），要写成在条件里加 `, false`；四类判定之外还有「等价变异」（2026-12-10 Phase 1.5 的 120 个里 2 个：0 → 1 那一步写不写中间版本号、存储层多读一次事件），逐个核对后单列，既不算杀死也不算漏测。
 - **协作台窗口的根上不要观察 `StageStore`**（2026-12-11 卡顿排查）：它每 2 秒跳一次（受管应用的内存 / CPU、窗口所在桌面、Agent 信号），窗口根视图一写 `@ObservedObject var store`，每次心跳整扇窗口都重算。离屏实测一次心跳：Raw Logs 约 42 ms（重算 26–28 ms + 重画 16 ms，每 2 秒卡一下）、看板约 4.6 ms（重算一遍，但画出来一样、不重画）；窗口改成只观察 `AgentMailFeed` 之后是约 1.4 ms / 0.25 ms。**窗口关着的时候也在算**：真实的 App 里协作台窗口关掉之后不销毁（`openAgentMailWindow` 下次接着用），视图树还在——离屏实测开过一次之后哪怕一直关着，每一拍也是 57 ms（改成 1.3 ms）。`AgentMailFeed`（`Views/AgentMailWindowState.swift`）订阅 `StageStore` 上协作用得着的那几个属性的发布器，比过值、变了才转发，采样心跳传不进视图树。**别退回「订阅 `objectWillChange`、异步再去比值」**：没有前台窗口的进程往主队列丢的块会被系统合并定时器，晚几百毫秒才执行（离屏实测），而 `$属性` 在赋值那一刻同步发出。
 - **窗口级的 `@State` 里不要放输入框的字**（结构上该这么放，但它不是卡顿的主因）：写信的几个输入和看板搜索词原来是窗口的 `@State`，每敲一个字整扇窗口都重算。现在草稿（`MailComposerDraft`）、正文（`MailComposerBody`）、搜索词（`TaskBoardSearchModel`）、提示条（`CollabToast`）各是一个 `ObservableObject`，窗口用 `@State` 只存引用，谁显示谁观察；正文要和草稿的头一行分开（放一起的话每敲一个字，头一行那几个输入框都跟着重排）。离屏实测这一条本身只省 1–2 ms（写信框每敲一次 19.2–19.4 → 17.7–18.7 ms，搜索框 10.2–11.1 → 8.2–8.5 ms）——贵的是 `body` 之后那次整窗重排，不是 `body`。
 - **界面里不许在主线程上同步读库**（同样不是卡顿的主因，图的是界面不等锁）：离屏实测同步读本身很便宜——任务列表 0.08 ms、右栏 0.23 ms、24 封邮件 0.13 ms，4 个后台线程不停地读库时最慢 2.1 ms。`StageStore.fetchTaskBoard*` / `fetchMailMessages` 只留给离线测试；界面一律走 `loadTaskBoard` / `loadMailMessages` / `loadMailThreadSummaries`——在 `mailRefreshQueue` 上读完回主线程，调用方带世代号，读回来时已经又读了一次（或切了项目 / 协作单）就丢弃；读回来的结果和现在一样就不动界面。探针 `db*` 的主线程样本必须是 0（性能 harness 带断言）。
 - **`Equatable` 的壳只省 `body`，省不了布局**：给各块视图写 `==` 时比数据、不比回调（闭包不参与比较；`@State` / `@ObservedObject` / `@Binding` 仍由那份状态自己驱动），父视图重算时数据没变的子视图确实跳过（微基准验过）。但布局是另一回事：视图图里任何一处一变，布局失效一路传到根，整棵树重排一遍——离屏实测一次更新里 `body` 重算只占 0.3%，布局占 85% 以上，Raw Logs 的写信框每敲一次字约 18 ms、看板搜索框约 8 ms，拿掉哪一块面板都差不多。所以**一屏里的事要并成尽量少的几次事务**（同一拍里改的状态只触发一次重排；读回来的结果攒齐了再一起应用），单块面板多重不是主要矛盾。
 - **嵌套 `NSHostingView` 和定宽定高都拦不住这次重排**（都离屏实测过）：把正文输入框单独放进一个嵌套的宿主视图，每敲一次字反而从 19 ms 变成 31 ms；给它 `.frame(width: 440, height: 68)` 是 18.66 → 18.66。真要拦，得把整块面板做成岛、让外层的视图图只剩几个节点，不是给一个输入框套壳。
 - **时序流一律 `LazyVStack`**：30 封以内原来用普通的 `VStack`（位置确定、`scrollTo` 一次落准），但它是整体重排的——每来一封新邮件所有卡片跟着重量。离屏实测（同一个二进制上开关对照，4 批）24 封的协作单每来一封：不懒加载是主线程 CPU 108–133 ms（头一批刚编完，偏高）、最长一次被占住 61–161 ms；换成懒加载是 84 ms、43 ms，和「把整个时序流拿掉」一样好（83 ms、48 ms）。卡片上的文本选择（`textSelection(.enabled)`，每张卡片一个 `NSTextField`）不是主因（去掉它 108 ms，和不去掉一样），不用为了性能去掉它。**懒加载的列表上，整条内容换了的时候别带动画滚到最下面**：动画滚过去会把路上经过的卡片一张张实例化、排版（每张长卡片几十毫秒）。离屏对照（同一个二进制、只差这一处，慢的时段，交替各两轮）：切项目 222–233 → 124–126 ms、切协作单 147 → 89 ms；只是来了新邮件（在末尾追加一张）照旧带动画，不贵。现在时序流监听的是头一封和最后一封的编号：头一封变了（换了主题 / 项目）就直接落过去，没变才带动画。
 - **把同步读改成异步读，要把每个靠 `onChange` 触发的动作用新的到达顺序过一遍**（2026-12-11 踩过，一共三处）：时序流「滚到选中的那一封」靠的是 `.onChange(of: scrollTargetMessageID)`。同步读的时候右栏先画出来（目标还没有）、选中的那一封后到，所以它会响；读库挪到后台之后，带着定位请求新开窗口时（真实的 App 里 `openAgentMailWindow(focus:)` 就是先建窗口、紧接着发定位请求）右栏头一回画出来就已经同时有了邮件和目标，`onChange` 不会为初值响，右栏一直停在最上面——离屏功能完整版的 D10 抓到（370 / 2），快速版那 78 条不覆盖这条路，所以做完五个小时之后才发现。现在时序流的 `onAppear` 里补一次（只管这个窗口里头一回出现：`revealsOnAppear`；以后从看板切回来重建时不滚，和原来一样停在顶上）。另外两处功能完整版 372 条也没查到，是专门的「停在哪」探针（`section-landing.swift`，十几条路 × 改动前后各读一遍右栏的第一张 / 最后一张卡片在不在）抓到的：① **等读库的这几毫秒里，别让正在显示的视图被拆掉再重建**——Raw Logs 切项目时上一个主题不在新项目的已加载列表里，`displayedThread` 成了 nil，右栏先空一拍、读完再重建，重建时内容已经到齐，落点从「最新一封」变成了「最上面」（改动前跟到最下面）。现在右栏留一份正在显示的概要（`shownThreadSummary`），读回来之前不拆，标题和邮件一拍换完。② 视图头一回出现就带着内容时，照 `onChange` 的规矩在 `onAppear` 里补落位。**查法**：按「这个视图在等读库的那几毫秒里还在不在」把每个 `onChange` 再过一遍；落点、跟到最下面这类事功能回归不查，要专门写探针、改动前后对着读。**改了协作台就把离屏功能完整版跑一遍，别只跑快速版。**
 - **`.textSelection(.enabled)` 的参数是泛型**（开了、关了各是一个类型）：`flag ? .disabled : .enabled` 编不过；要按条件开关就包一层 `ViewModifier`，在里面写 `if` / `else`。
 - **量协作台性能的口径**（`CollabPerf` 探针 + `/tmp` 里的离屏 harness，`-O` 编译、窗口在所有屏幕之外）：看三个数——主线程 CPU（减掉同一轮里什么都不做也要用的）、从动作到主线程最后一次干活、主线程最长一次被占住（后台队列每 2 ms 往主队列丢一个探针包，晚回来的时间就是被占住的时长；空闲对照 0.09 ms）。「到界面安静」没有参考价值，里面含测量窗口固定等的那一段。**同一批里头一个跑的偏高**（刚编完头一次跑，写信框打字约 23 ms，之后约 18 ms），前后对比要交替着跑；对照实验的开关必须自己往日志里报「我生效了」——试过两批因为名字写错，整批跑的其实都是「什么都不改」。**基线必须用同一份 harness 编「改动之前」的源码**：这次第一版基线是在舞台上多留了一扇窗口的情况下量的（定位请求是广播的，两扇窗口都在干活），心跳和打字的数字被放大了好几倍（写信框「63 ms」其实是 19 ms、看板心跳「96 ms」其实是 4.6 ms），进度信里按放大后的数字写了结论，定稿时才更正。拿新 harness 量出来的「改动后」去比旧 harness 量出来的「改动前」，等于没比。**绝对值随时段变**：同一台机器上 05:40 之后整体慢了一截（同一个二进制空闲空转 0.4 秒用的主线程 CPU 从 3.7 涨到 10.7 ms，看板切任务 63 → 97 ms），探针计数完全一样；所以前后只在同一时段内交替着比，别拿不同时段的轮次互相对。

### 已明确否决的设计方向（不要走回头路）
- ❌ **假大框容器套壳原生 App（v0.2 已废弃）**：macOS WindowServer 不允许跨进程 window reparenting，假大框包住外部窗口会造成双红绿灯和菜单栏跳变，割裂感极强。
- ❌ **工具栏平铺 5 个停靠方向图标**：认知负担重，必须保留现有的单一动态 `DockPositionMenuButton` 下拉菜单。
- ❌ **侧边栏默认展开所有 ACP 子 Agent 行**：用户明确偏好默认折叠成单一 `ACP 工作台 (⌥1)` 入口，原生应用从 `⌥2` 开始，按需点小箭头展开。
- ❌ **更换回机械方框/科技感图标**：用户明确偏好类似 Grok / MiniMax 的清爽双色萌系小人风格，现有 `AppIcon.icns` 与 `MenuBarIcon.png` 已定稿。

---

## 5. 当前进度与下一步（给 GLM 的起点）

`v0.8.0`（Build 15）已于 2026-12-05 打包发布，包含 **P0-1 / P0-2 / P0-3**（状态注记见 [docs/ROADMAP.md](docs/ROADMAP.md)，实现说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) §2.3–2.9）、原属 `v0.9.0` 但提前实现的 **P1-0（全桌面运行中抽屉）**（ROADMAP 的 P1-0 状态注记、ARCHITECTURE §2.11），以及路线图之外新增的 **受管应用拖拽排序**（ARCHITECTURE §2.13）、**应用切换过场动画**（§2.12）、**固定自签名证书 + 应用内自动更新**（§2.14 与第 3 节）。接手时**不要重做这些**，按以下顺序推进：

1. **真机验收（最高优先级）**：以下项目只能通过安装到 `/Applications` 后人工操作确认——浅色 / 深色 / 各强调色下的实际观感与半透明效果；`⌘,` 偏好设置窗口、`⌘W`、⌘C / ⌘V；「开机自动启动」在 Release 构建上的登记结果；真实熄屏 / 锁屏后轮询是否暂停；切换修饰键方案后的实际按键行为；「全桌面运行中」抽屉的滑出动画、点击外部与 `Esc` 收起、接管 / 收拢 / 忽略的实际效果；真实拖拽排序手势与过场动画观感。
   **已在真机验证（2026-12-05，`v0.8.0` 发布时）**：`scripts/setup_signing_cert.sh` 在登录钥匙串上的实际效果（会弹系统授权窗口）；CI 签名版发布全流程；**应用内更新主链路**——`/Applications` 里装 0.7.6（证书签名）→「立即更新到 v0.8.0」→ 从 GitHub Release 下载 → 校验 → 替换 → 自动重启，装上的二进制与 Release 的 CDHash 一致，同一张证书时不弹确认框。
   **仍未在真机验证**：签名身份变化时的 `NSAlert` 确认框（ad-hoc → 证书、或用户点「取消」的分支，只在离线 harness 里用注入的闭包测过）；在挂载的 DMG / App Translocation 里运行时的拦截提示；更新后辅助功能 / 屏幕录制开关是否确实保持开启（TCC 数据库受保护，无法用脚本读取，需要人工看一眼系统设置）。离线 harness 覆盖不了这些：它没有 Screen Recording 权限、不能改系统信任设置、也不会真的替换 `/Applications` 里的应用。
   **过场动画重做（2026-12-06，`v0.8.0` 之后的未提交改动）的实际观感同样待真机确认**：离线探针只能证明时序与动画对象（`animationKeys()`、时长、各段接力的时刻），证明不了观感——需要人工看毛玻璃 / 截屏两种效果各自的强度与时长是否合适、目标图标是否多余、浅色 / 深色下的可读性、截屏模式里雾面的渐变是否真的可见（`NSVisualEffectView` 的 layer 透明度是否作用于窗口后方的模糊，离线测不了），以及快速连按两次切换时被打断的表现。
2. **发版**：仅当用户明确要求发新版时，按第 2 节「发版流程」走（已随 `v0.8.0` 实测）：先递增 `build_app.sh` 的版本号与 Build（下一版为 `0.9.0` / Build `16`），再提交、打标签、推送，然后核对 Release 产物的签名。
3. **之后进入 [docs/ROADMAP.md](docs/ROADMAP.md) 的 Milestone 2（P1）**，从 P1-1 首次启动引导开始。
