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
  - **ACP AI 工作台**：自动扫描本机 ACP CLI（`claude-code-acp`、`opencode`、`gemini`、`codex-acp`、`goose`、`kimi`），发送真实 JSON-RPC 2.0 `initialize` 握手，在边缘栏折叠为单一 `⌥1` 入口（支持展开/收起子 Agent），点击后在剩余屏幕空间弹出内置原生多标签对话 / 工具调用 / 权限审批窗口。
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
| `Sources/StageBar/StageStore.swift` | `@MainActor` 全局状态中心、分档定时采样（`MonitorCadence`：2 秒 / 10 秒 / 暂停）、今日时长累计、`knownOnCurrentSpaceBundleIDs`、`recentSpaceSwitchWarning`、全桌面运行中未接管应用的列表 / 采样 / Space 状态与接管、忽略、收拢、ACP 发现与多会话编排、折叠/展开状态与槽位 1~9 映射（徽标随快捷键方案变化） |
| `Sources/StageBar/Models.swift` | `ManagedApp`、`UnmanagedRunningApp`、`AppMetrics`、`AppSpaceStatus`、`DockPosition`、`HoverTooltipInfo`、`AppSortMode`、`AppAppearanceMode`、`MenuBarDisplayMode`、`HotKeyModifierScheme`、`DailyUsageRecord`、`LoginItemController`（`SMAppService.mainApp`）及 `AppStorage`（`UserDefaults` 读写） |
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
- **ACP 权限审批响应嵌套格式**：`session/request_permission` 回复的 JSON 必须是双层嵌套 `outcome: { outcome: "selected", optionId: "..." }`；按钮高亮判定必须要求 `isAllow && optionId.contains("once")`（避免 `"reject_once"` 误染蓝）。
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
