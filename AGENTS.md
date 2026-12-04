# AGENTS.md — StageBar 开发与 AI 协作指南

> 本文档面向后续接手开发的代码 Agent（如 GLM、Claude Code、Codex 等）与人类贡献者。  
> 在修改任何代码前，请先阅读本文件与 [docs/ROADMAP.md](docs/ROADMAP.md)。

---

## 1. 项目概览

- **项目名称**：StageBar（`com.stagebar.app`）
- **仓库地址**：`https://github.com/randomGear/StageBar`（公开仓库，默认分支 `main`）
- **当前版本**：`v0.7.6`（Build `14`），已发布 GitHub Release
- **技术栈**：纯原生 Swift（`AppKit` + `SwiftUI` + `Carbon` + `ApplicationServices` + `Darwin/libproc`），**零第三方依赖**，最低支持 `macOS 14.0+`（Apple Silicon `arm64`）
- **产品定位**：轻量级 macOS **混合 AI 工作台 & 原生应用四向停靠切换栏**
  - **ACP AI 工作台**：自动扫描本机 ACP CLI（`claude-code-acp`、`opencode`、`gemini`、`codex-acp`、`goose`、`kimi`），发送真实 JSON-RPC 2.0 `initialize` 握手，在边缘栏折叠为单一 `⌥1` 入口（支持展开/收起子 Agent），点击后在剩余屏幕空间弹出内置原生多标签对话 / 工具调用 / 权限审批窗口。
  - **原生应用四向停靠栏**：超窄边缘停靠（左/右 `58px` 精简或 `232px` 展开；顶/底 `48px` 精简或 `58px` 展开；或菜单栏弹窗）+ 剩余工作区窗口贴合 + 跨桌面（Space）探测与礼貌重启收拢 + `libproc` 进程树级 RAM/CPU/今日活跃时长监控。
- **分发策略**：**先开源打磨口碑**（GitHub Releases + `install.sh` + 后续 Homebrew Tap），暂不投入 \$99/年 Developer ID 签名与商业化，**绝不尝试上架 Mac App Store**（详见 [docs/APPLE_PRODUCT_REVIEW.md](docs/APPLE_PRODUCT_REVIEW.md)）。

---

## 2. 编译、验证与发布命令

> **重要**：不要在沙盒或终端里盲目依赖 `swift build`，因为 SwiftPM 默认会写入 `/var/folders/.../C/clang/ModuleCache`，在受限环境下容易报 `Operation not permitted`。请始终以 `./build_app.sh` 作为唯一权威的构建入口（`Package.swift` 仅用于 IDE 索引）。

```bash
# 1. 编译 arm64 release、打包 .app、复制图标资源并执行 ad-hoc 签名（约 8~12 秒）
./build_app.sh

# 2. 严格校验应用签名完整性
codesign --verify --deep --strict dist/StageBar.app

# 3. 本地重启运行最新构建（注意：ad-hoc 签名变更后辅助功能权限需在系统设置里重勾）
pkill -x StageBar 2>/dev/null || true
open dist/StageBar.app

# 4. 打包发布产物（生成 dist/StageBar-vX.Y.Z-macos-arm64.{dmg,zip} 与 SHA256SUMS.txt）
./package_release.sh v0.8.0
```

**发版流程（当用户明确要求发新版时）**：
1. 更新 `build_app.sh` 中的 `CFBundleShortVersionString`（如 `0.8.0`）与递增 `CFBundleVersion`（如 `15`）。
2. 如新增了系统框架（例如 `ServiceManagement`），必须在 `build_app.sh` 的 `swiftc` 参数中显式加上 `-framework ServiceManagement`（并同步到 `Package.swift`）。
3. 运行 `./build_app.sh && codesign --verify --deep --strict dist/StageBar.app` 确保 **0 错误、0 警告**。
4. `git commit` → `git tag v0.8.0` → `git push origin main --tags`（推送 `v*` tag 会自动触发 `.github/workflows/release.yml` 在 `macos-15` 上构建并发布 GitHub Release）。

---

## 3. 代码结构与职责速查

| 文件 | 职责 |
| :--- | :--- |
| `Sources/StageBar/StageBarApp.swift` | 应用入口、`AppDelegate`、`NSStatusItem` 菜单栏图标与摘要、`HUDPanel`（无焦点抢占停靠栏）、`FloatingTooltipController`（零裁切悬浮气泡）、`remainingWorkspaceRect()` 布局几何、`acpWorkspaceWindow` |
| `Sources/StageBar/StageStore.swift` | `@MainActor` 全局状态中心、2 秒定时采样、今日时长累计、`knownOnCurrentSpaceBundleIDs`、`recentSpaceSwitchWarning`、ACP 发现与多会话编排、折叠/展开状态与 `⌥1`~`⌥9` 槽位映射 |
| `Sources/StageBar/Models.swift` | `ManagedApp`、`AppMetrics`、`AppSpaceStatus`、`DockPosition`、`HoverTooltipInfo`、`AppSortMode`、`DailyUsageRecord` 及 `AppStorage`（`UserDefaults` 读写） |
| `Sources/StageBar/WindowController.swift` | `NSWorkspace.shared.openApplication` 强力切应用、`.regular` 进程甄别、`AXUIElement` 窗口贴合与退出原生全屏、`CGWindowListCopyWindowInfo` 跨桌面探测与礼貌重启收拢 |
| `Sources/StageBar/ProcessMonitor.swift` | `libproc` 进程树 + `.app/` 路径前缀聚合（`ri_phys_footprint` 内存 + `mach_timebase_info` CPU）以及 `sampleSubprocessTrees(rootPIDs:)`（供 ACP 子进程监控） |
| `Sources/StageBar/HotKeyManager.swift` | Carbon `RegisterEventHotKey` 全局快捷键（当前固定为 `⌥1`~`⌥9` 和 `⌥\``，v0.8.0 需支持可配置） |
| `Sources/StageBar/ACPDiscovery.swift` | 增强 `PATH`（Homebrew/nvm/bun/cargo/opencode/local）扫描 ACP CLI、真实 JSON-RPC `initialize` 握手、常见原生 AI/ACP App 标签分类 |
| `Sources/StageBar/ACPClient.swift` | 原生 Swift ACP v1 JSON-RPC 2.0 客户端（stdio 管道、流式 `session/update`、权限审批、`fs/read_text_file` / `fs/write_text_file` 回调、`session/cancel`） |
| `Sources/StageBar/Views/SidebarView.swift` | 四向停靠条（紧凑/展开）、菜单栏弹出面板、单图标 `DockPositionMenuButton`、折叠式 ACP Hub、`StageBarBrandMark`、同屏/异屏/切屏指示器 |
| `Sources/StageBar/Views/ACPWorkspaceView.swift` | 原生多标签 ACP 对话容器、折叠思考过程、工具调用卡片、权限审批卡片、工作目录选择器、子进程 RAM/CPU 胶囊 |
| `Sources/StageBar/Views/AddAppSheet.swift` | 运行中应用 / 已安装应用 / Finder `.app` 选择器 |
| `assets/AppIcon.icns` & `assets/icon.png` | 最终定稿的「蓝底白人用力把星标 App 拖入容器」双色萌系 Apple HIG squircle 图标（**勿随意替换**） |
| `assets/MenuBarIcon.png` | 72×72 矢量轮廓模板图（`isTemplate = true` 自动适配深浅菜单栏，**勿随意替换**） |

---

## 4. 硬性工程规范与 macOS 避坑指南（必读）

### 必须遵守的约束
1. **保持零第三方依赖**：只使用苹果系统框架（`AppKit`、`SwiftUI`、`Foundation`、`Carbon`、`ApplicationServices`、`Combine`、`ServiceManagement`、`UserNotifications` 等）。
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

### 已明确否决的设计方向（不要走回头路）
- ❌ **假大框容器套壳原生 App（v0.2 已废弃）**：macOS WindowServer 不允许跨进程 window reparenting，假大框包住外部窗口会造成双红绿灯和菜单栏跳变，割裂感极强。
- ❌ **工具栏平铺 5 个停靠方向图标**：认知负担重，必须保留现有的单一动态 `DockPositionMenuButton` 下拉菜单。
- ❌ **侧边栏默认展开所有 ACP 子 Agent 行**：用户明确偏好默认折叠成单一 `ACP 工作台 (⌥1)` 入口，原生应用从 `⌥2` 开始，按需点小箭头展开。
- ❌ **更换回机械方框/科技感图标**：用户明确偏好类似 Grok / MiniMax 的清爽双色萌系小人风格，现有 `AppIcon.icns` 与 `MenuBarIcon.png` 已定稿。

---

## 5. 当前最高优先级任务（给 GLM 的起点）

当前项目正从 `v0.7.6` 迈向 **`v0.8.0`（开源公测就绪版）**。请直接查看 [docs/ROADMAP.md](docs/ROADMAP.md) 中的 **P0 任务清单**，按顺序逐项完成：
1. **P0-1**：全量适配浅色/深色模式与系统强调色（消除 `SidebarView.swift` 与 `ACPWorkspaceView.swift` 中 58 处硬编码白/黑颜色，增加外观模式选择）。
2. **P0-2**：新增标准 `⌘,` 偏好设置窗口（`SettingsView.swift`）+ `SMAppService.mainApp` 开机自启 + 全局快捷键自定义 + 菜单栏刘海屏精简模式。
3. **P0-3**：锁屏/熄屏与隐藏状态下的后台轮询节能降频（`Timer.tolerance` + `screensDidSleepNotification`）+ 轻量 GitHub Releases 版本更新检查。
