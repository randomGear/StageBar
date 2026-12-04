# StageBar 技术架构文档

> 对应基线版本：`v0.7.6`（`arm64-apple-macosx14.0`，零第三方依赖）

---

## 1. 总体架构与运行形态

StageBar 是一个 `LSUIElement = true` 的 macOS 菜单栏常驻工具，不占 Dock 图标（但保留系统菜单栏入口与悬浮停靠条），采用 **AppKit 窗口底座 + SwiftUI 视图内容 + `@MainActor` 单一状态源** 的分层设计：

```text
StageBarApp.swift (AppDelegate / HUDPanel / FloatingTooltipController / ACP NSWindow)
        │
        ├──▶ StageStore (@MainActor ObservableObject，唯一状态中心)
        │       ├── WindowController      (LaunchServices 唤起 + AX 贴合 + CGWindow Space 探测)
        │       ├── ProcessMonitor        (libproc 进程树 RAM/CPU 聚合)
        │       ├── HotKeyManager         (Carbon RegisterEventHotKey)
        │       ├── ACPDiscovery          (PATH 扫描 + JSON-RPC initialize 实时握手)
        │       └── ACPSessionController  (ACPClient: stdio JSON-RPC 2.0 多会话管理)
        │
        └──▶ SwiftUI Views
                ├── SidebarView.swift      (四向停靠栏 + 弹出面板 + 悬浮气泡)
                ├── ACPWorkspaceView.swift (内置多标签 ACP 对话 / 工具 / 审批容器)
                └── AddAppSheet.swift      (应用选择弹窗)
```

---

## 2. 核心子系统详解

### 2.1 四向停靠布局与剩余工作区计算（`StageBarApp.swift`）

- **悬浮条容器**：`HUDPanel` 继承 `NSPanel`，样式含 `.nonactivatingPanel`（点击停靠栏不抢占前景应用的焦点与菜单栏），背景为 `NSVisualEffectView(material: .hudWindow)`，并设置 `.canJoinAllSpaces` 与 `.stationary` 使停靠栏在所有桌面固定可见。
- **五种形态尺寸**：
  - `DockPosition.left` / `.right`：精简 `58px` 宽 ↔ 展开 `232px` 宽（高度贴合 `screen.visibleFrame.height`）
  - `DockPosition.top` / `.bottom`：精简 `48px` 高 ↔ 展开 `58px` 高（宽度贴合 `screen.visibleFrame.width`）
  - `DockPosition.popover`：点击菜单栏图标在下方弹出的浮动监控面板
- **`remainingWorkspaceRect(on:)`**：基于当前屏幕 `visibleFrame` 减去 StageBar 停靠条占据的边缘与安全边距，产出外部 App 与内置 `acpWorkspaceWindow` 应该贴合的目标矩形（AppKit 左下角坐标系，传给 AX 时再转换为左上角主屏坐标系）。
- **零裁切悬浮气泡**：`FloatingTooltipController` 使用独立 `.popUpMenu` 层级、无边框、`ignoresMouseEvents = true` 的 `NSPanel`，按 `NSEvent.mouseLocation` 与屏幕边界自动夹紧定位，解决 `.nonactivatingPanel` 下 SwiftUI `.help()` 失效及窄栏内文字被裁切的问题。

### 2.2 应用切换、窗口贴合与 Space 探测（`WindowController.swift`）

- **可靠切换策略**：
  1. 在 `NSRunningApplication.runningApplications(withBundleIdentifier:)` 中优先选择 `activationPolicy == .regular` 的主进程（避免误激活 Helper 进程）。
  2. 无论应用是否已在运行，均通过 `NSWorkspace.shared.openApplication(at:configuration:)`（`activates = true`）唤起，兼容 macOS 14+ Cooperative Activation 并能自动重建被关闭主窗口的应用（微信、Finder、Chrome、备忘录等）。
  3. 同步通过 `AXUIElement` 取消最小化（`AXMinimized = false`）并 `AXRaise`。
- **同桌面窗口贴合（需辅助功能权限）**：
  - 若目标窗口处于原生全屏（`AXFullScreen == true`），先设 `AXFullScreen = false` 并稍作等待后再调整尺寸。
  - 严格按 **`AXSize → AXPosition → AXSize → AXPosition`** 顺序设置，防止 WindowServer 先夹紧满屏宽窗口的位置导致左侧被遮挡。
  - 在 `NSWorkspace.didActivateApplicationNotification` 及刚获得辅助功能权限时自动触发贴合。
- **跨桌面（Space）探测与收拢（仅公开 API）**：
  - 使用 `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)` 枚举当前 Space 可见窗口，**过滤 `kCGWindowLayer != 0`、`kCGWindowAlpha < 0.05` 及宽高 `< 200x160` 的隐形/辅助窗口**。
  - 结合 `NSWorkspace.activeSpaceDidChangeNotification` 与 `StageStore.knownOnCurrentSpaceBundleIDs` 区分 `onCurrentSpace`、`onOtherSpace`、`inNativeFullScreen`、`hiddenOrNoWindow`；若点击受管应用后 1.2 秒内检测到系统发生了 Space 切换，会在界面提示 `切屏!` 并引导一键收拢。
  - **一键收拢机制**：由于 SIP 阻止跨 Space 强移窗口，对落在其它桌面的 App 提供「礼貌退出 (`terminate()`) → 等待退出 → 在当前桌面重新启动」的收拢动作。

### 2.3 进程树级资源监控（`ProcessMonitor.swift`）

- 通过 `Darwin` / `libproc` 实现与系统「活动监视器」对齐的资源统计：
  - `proc_listallpids` 获取系统全部 PID；
  - `proc_pidinfo(..., PROC_PIDTASKALLINFO, ...)` 读取父 PID（`ppid`）、总用户态/内核态 CPU Mach ticks；
  - `proc_pid_rusage(..., RUSAGE_INFO_V4, ...)` 读取 `ri_phys_footprint`（真实物理内存占用，比 RSS 更贴近活动监视器）；
  - `proc_pidpath` 读取可执行文件路径，按 `.app/` Bundle 前缀与进程父子树双向归并所有 Electron/WebView/Renderer Helper 子进程。
- **Apple Silicon CPU 换算**：使用 `mach_timebase_info` 将 Mach ticks 换算为纳秒，再与上次采样时间差相除得出百分比。
- **ACP 子进程监控**：`sampleSubprocessTrees(rootPIDs:)` 复用同一套扫描逻辑，实时汇总每个运行中 ACP CLI 及其衍生子进程（如 node、python、rg 等）的内存和 CPU。

### 2.4 原生 ACP v1 引擎与发现（`ACPDiscovery.swift` & `ACPClient.swift`）

- **环境 `PATH` 补齐**：GUI 启动的 macOS App 默认缺少用户 shell 的 PATH，因此 `ACPDiscovery` 主动拼接 `/opt/homebrew/bin`、`/usr/local/bin`、`~/.nvm/versions/node/*/bin`、`~/.bun/bin`、`~/.cargo/bin`、`~/.opencode/bin`、`~/.local/bin` 等路径。
- **内置探测表**：`claude-code-acp`、`opencode acp`、`gemini --acp`、`codex-acp`、`goose acp`、`kimi acp`。
- **真实握手验证**：对命中的可执行文件拉起短生命周期子进程发送标准 JSON-RPC 2.0 `initialize`，解析 `protocolVersion` 与 `agentInfo`，避免把同名非 ACP 命令误报为可用 Agent。
- **完整 ACP v1 协议闭环（stdio 按行 NDJSON）**：
  - 请求：`initialize` → `session/new`（带 `cwd`）→ `session/prompt` → `session/cancel`
  - 服务端通知：`session/update`（支持流式正文 `agent_message_chunk`、思考过程 `agent_thought_chunk`、工具调用 `tool_call` / `tool_call_update`）
  - 服务端反向请求：
    - `session/request_permission`：在 `ACPWorkspaceView` 弹出审批卡片，回包采用 ACP 规范的双层结构 `{"outcome": {"outcome": "selected", "optionId": "..."}}`（或取消时的 `"cancelled"`）。
    - `fs/read_text_file` / `fs/write_text_file`：本地文件读写回调。

### 2.5 状态持久化（`Models.swift` 中的 `AppStorage`）

所有本地配置均存储在 `UserDefaults.standard`（域 `com.stagebar.app`），当前使用的键名如下：

| Key | 类型 / 默认值 | 说明 |
| :--- | :--- | :--- |
| `StageBar.managedApps.v1` | JSON `[ManagedApp]` | 受管原生应用列表（首次为空时默认取最多 6 个当前运行中的 `.regular` 应用） |
| `StageBar.focusMode.v2` | `Bool`（默认 `false`） | 单页专注模式（切应用时自动隐藏其它受管应用） |
| `StageBar.sameSpaceMode.v1` | `Bool`（默认 `true`） | 自动避让贴合剩余工作区 & 退出原生全屏 |
| `StageBar.sortMode.v1` | `String`（默认 `默认`） | 排序方式：`默认` / `内存` / `CPU` / `时长` |
| `StageBar.showMenuBarStats.v1` | `Bool`（默认 `true`） | 顶部系统菜单栏是否展示 `RAM · CPU` 摘要文本 |
| `StageBar.dockPosition.v1` | `String`（默认 `左侧`） | 停靠形态：`左侧` / `右侧` / `顶部` / `底部` / `弹出` |
| `StageBar.compactEdge.v2` | `Bool`（默认 `true`） | 边缘停靠栏是否处于精简纯图标模式 |
| `StageBar.acpExpanded.v1` | `Bool`（默认 `false`） | 侧边栏 ACP Hub 是否展开子 Agent 列表 |
| `StageBar.dailyUsage.v1` | JSON `DailyUsageRecord` | 当日各 App 前台活跃秒数（按 `yyyy-MM-dd` 跨天自动清零） |

> v0.8.0 新增设置项（如外观模式、快捷键修饰键、菜单栏显示档位、自定义 ACP CLI 列表等）请延续 `StageBar.<feature>.v1` 命名规范并统一收口到 `AppStorage`。

---

## 3. 构建、打包与 CI/CD 流水线

- **`build_app.sh`**：直接使用 `swiftc -O -parse-as-library -target arm64-apple-macosx14.0` 编译（显式指定 `CLANG_MODULE_CACHE_PATH=/tmp/stagebar-module-cache` 绕开沙盒缓存问题），复制 `assets/AppIcon.icns` 和 `assets/MenuBarIcon.png`，生成 `Info.plist`，执行 `codesign --force --deep --sign -` 本地 ad-hoc 签名。
- **`package_release.sh`**：使用 `ditto` 生成 `.zip`、使用 `hdiutil create -format UDZO` 生成带 `/Applications` 快捷方式的 `.dmg`，并输出 `SHA256SUMS.txt`。
- **`install.sh`**：面向终端用户的一键安装脚本，拉取最新 GitHub Release、核验 SHA-256、复制到 `/Applications/StageBar.app`、清理 `com.apple.quarantine` 隔离属性并启动。
- **`.github/workflows/release.yml`**：推送 `v*` tag 或手动 `workflow_dispatch` 时在 `macos-15` Runner 上自动执行编译、签名校验、打包并发布到 GitHub Releases。
