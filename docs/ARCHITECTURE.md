# StageBar 技术架构文档

> 对应基线版本：`v0.10.0`（Build `18`，`arm64-apple-macosx14.0`，零第三方依赖）

---

## 1. 总体架构与运行形态

StageBar 是一个 `LSUIElement = true` 的 macOS 菜单栏常驻工具，不占 Dock 图标（但保留系统菜单栏入口与悬浮停靠条），采用 **AppKit 窗口底座 + SwiftUI 视图内容 + `@MainActor` 单一状态源** 的分层设计：

```text
StageBarApp.swift (AppDelegate / HUDPanel / FloatingTooltipController / TransitionOverlayController / ACP NSWindow / Settings NSWindow / 主菜单)
        │
        ├──▶ StageStore (@MainActor ObservableObject，唯一状态中心)
        │       ├── WindowController      (LaunchServices 唤起 + AX 贴合 + CGWindow Space 探测)
        │       ├── ProcessMonitor        (libproc 进程树 RAM/CPU 聚合)
        │       ├── HotKeyManager         (Carbon RegisterEventHotKey，修饰键方案可配置)
        │       ├── ACPDiscovery          (PATH 扫描 + JSON-RPC initialize 实时握手)
        │       └── ACPSessionController  (ACPClient: stdio JSON-RPC 2.0 多会话管理)
        │
        ├──▶ UpdateChecker (GitHub Releases releases/latest 版本检查，24h 节流 + 应用内更新状态编排)
        │       └── AppUpdater          (下载 → SHA-256 / Bundle ID / 签名校验 → 脱离式替换并重启)

        └──▶ SwiftUI Views
                ├── SidebarView.swift      (四向停靠栏 + 弹出面板 + 悬浮气泡)
                ├── AppReorderSupport.swift (受管应用拖拽排序：载荷 / 落点代理 / 会话结束监测)
                ├── ACPWorkspaceView.swift (内置多标签 ACP 对话 / 工具 / 审批容器)
                ├── SettingsView.swift     (⌘, 偏好设置：通用 / 快捷键 / 工作区 / ACP 代理)
                ├── Theme.swift            (自适应调色板：状态语义色 / 强调填充 / 反向墨色)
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
- **`remainingWorkspaceRect()`**：基于当前屏幕 `visibleFrame` 减去 StageBar 停靠条占据的边缘与安全边距，产出外部 App 与本应用自身三合一协作台窗口（`agentMailWindow`）应该贴合的目标矩形，并用于对偏好设置（`settingsWindow`）及添加应用窗口（`addAppWindow`）做居中与防自遮挡边界夹紧（`clampWindowInsideWorkspace`）。切换精简 / 展开模式或切换停靠边时，通过非阻塞 `NSAnimationContext.runAnimationGroup` 并发驱动 `hudPanel` 与 `agentMailWindow` 缩放，避免阻塞主 RunLoop。
- **零裁切悬浮气泡**：`FloatingTooltipController` 使用独立 `.popUpMenu` 层级、无边框、`ignoresMouseEvents = true` 的 `NSPanel`，按 `NSEvent.mouseLocation` 与屏幕边界自动夹紧定位，解决 `.nonactivatingPanel` 下 SwiftUI `.help()` 失效及窄栏内文字被裁切的问题。
- **「全桌面运行中」抽屉**：独立的 `RunningAppsDrawerPanel`（见 §2.11），按停靠方向贴着停靠栏展开并夹紧在 `visibleFrame` 内。

### 2.2 应用切换、窗口贴合与 Space 探测（`WindowController.swift`）

- **可靠切换策略**：
  1. 在 `NSRunningApplication.runningApplications(withBundleIdentifier:)` 中优先选择 `activationPolicy == .regular` 的主进程（避免误激活 Helper 进程）。
  2. 无论应用是否已在运行，均通过 `NSWorkspace.shared.openApplication(at:configuration:)`（`activates = true`）唤起，兼容 macOS 14+ Cooperative Activation 并能自动重建被关闭主窗口的应用（微信、Finder、Chrome、备忘录等）。
  3. 同步通过 `AXUIElement` 取消最小化（`AXMinimized = false`）并 `AXRaise`。
  4. 可选回调 `onActivated: (() -> Void)?`：目标应用激活后**至多调用一次**，供切换过场遮罩退场（§2.12）。开启「自动避让」且已授权辅助功能时排在首次窗口贴合之后，否则在 `openApplication` 回调里立即调用；原有的调用点不传该参数，行为不变。
- **同桌面窗口贴合与方向感知双向伸缩（需辅助功能权限）**：
  - 若目标窗口处于原生全屏（`AXFullScreen == true`），先设 `AXFullScreen = false` 并稍作等待后再调整尺寸。
  - **方向感知的 AX 写入顺序**：`WindowController.setWindowFrame` 先读取窗口当前 `kAXPositionAttribute`——当窗口向右或向下收缩（如左侧栏 `58px → 232px`）时走 **`AXSize → AXPosition → AXSize → AXPosition`**，防止带着满屏旧宽度右移被 WindowServer 夹回左侧；当窗口向左或向上扩展（如左侧栏 `232px → 58px`）时走 **`AXPosition → AXSize → AXPosition → AXSize`**，防止在旧右侧坐标原地放大超出屏幕右缘而被 Electron / Chromium 异步窗口桥夹紧在旧宽度。
  - 停靠栏切换精简/列表模式或切换停靠边时，`StageStore.scheduleDockResizeRefit` 执行 `0.02s + 0.22s` 双拍校准（优先处理当前前台窗口），右键「切换到前台并铺满剩余区域」（`selectAppAndFillWorkspace`）显式开启铺满模式并追踪已贴合窗口。
  - 在 `NSWorkspace.didActivateApplicationNotification` 及刚获得辅助功能权限时自动触发贴合。
- **跨桌面（Space）探测与收拢（仅公开 API）**：
  - 使用 `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)` 枚举当前 Space 可见窗口，**过滤 `kCGWindowLayer != 0`、`kCGWindowAlpha < 0.05` 及宽高 `< 200x160` 的隐形/辅助窗口**。
  - 结合 `NSWorkspace.activeSpaceDidChangeNotification` 与 `StageStore.knownOnCurrentSpaceBundleIDs` 区分 `onCurrentSpace`、`onOtherSpace`、`inNativeFullScreen`、`hiddenOrNoWindow`；若点击受管应用后 1.2 秒内检测到系统发生了 Space 切换，会在界面提示 `切屏!` 并引导一键收拢。
  - **一键收拢机制**：由于 SIP 阻止跨 Space 强移窗口，对落在其它桌面的 App 提供「礼貌退出 (`terminate()`) → 等待退出 → 在当前桌面重新启动」的收拢动作。
- **未接管应用的轻量探测**：`detectSpaceStatuses(for:knownOnCurrentSpace:axDetail:)` 的 `axDetail` 参数默认 `true`，受管应用的行为不变；「全桌面运行中」抽屉的列表传 `false`，只依据窗口列表分类（不发 AX 调用，不会被卡死的应用拖住主线程）。需要 AX 的细节（原生全屏、标准窗口是否全部最小化）由 `axSpaceDetails(for:)` 在抽屉展开期间于后台队列补充，并给每个 `AXUIElement` 设置 1 秒消息超时。`gatherToCurrentSpace` / `gatherAllToCurrentSpace` 新增 `fitsToWorkspace`，未接管应用只在开启「自动避让」时才顺带贴合窗口。

### 2.3 外观模式与自适应调色板（`Models.swift` 的 `AppAppearanceMode` + `Views/Theme.swift`）

- **外观模式**：`AppAppearanceMode`（`system` / `light` / `dark`）持久化于 `StageBar.appearanceMode.v1`，默认 `.system`。`AppDelegate.applyAppearance()` 把它换算成 `NSAppearance`（`.system` → `nil`），同时设置：
  - `NSApp.appearance`：让右键菜单、`NSOpenPanel` 等系统面板以及之后新建的窗口统一跟随；
  - 各常驻窗口的 `appearance`：`HUDPanel`、全桌面运行中抽屉、切换过场遮罩、ACP 工作台、添加应用窗口、偏好设置窗口、悬浮气泡面板。
- **语义色规则**（严禁再写死 `Color.white` / `Color.black` / `Color.blue`）：
  - 卡片填充与分割线：`Color.primary.opacity(...)`（深色外观下等价于原先的 `Color.white.opacity(...)`）；
  - 选中 / 主交互高亮：`Color.accentColor`；其中的**纯色填充**（主操作按钮、`⌥N` 徽标、选中的排序分段）统一用 `Color.accentFill(_:)`，其上文字用 `Color.onAccent`；
  - 状态语义色：`Color.statusGreen / statusOrange / statusRed`；
  - 反向墨色与投影：`Color.contrastInk(_:)`、`Color.shadowInk(_:)`。
- **`Theme.swift` 中派生色的实现要点**：全部通过 `NSColor(name:dynamicProvider:)` 按所在视图的 `effectiveAppearance` 解析，SwiftUI 的 `.opacity()` 与 `Color(nsColor:)` 包装都不会破坏这一机制。
  - 系统色 `systemGreen / Orange / Red` 的**浅色变体明度与浅灰表面几乎相同**（实测对比度仅 ~1.2:1），因此浅色外观下换成同色相的更深色阶，深色外观沿用系统色（与原观感逐像素一致）。
  - `onAccent` 按强调色的相对亮度决定黑 / 白：偏亮的强调色（黄 / 橙 / 绿）下自动换成近黑色。它本身也是 `NSColor(name:dynamicProvider:)`：在 `appearance.performAsCurrentDrawingAppearance` 内解析 `controlAccentColor` 的 sRGB 相对亮度，因此切换外观或系统强调色时即时跟随，无需重建视图（实测蓝 / 石墨 / 红 / 粉 / 紫为白字，橙 / 黄 / 绿为深色字，浅色与深色外观一致）。
  - `accentFill` 在深色外观下保留原有的半透明叠色，在浅色外观下完全不透明（否则白字对比度会从 ~4:1 掉到 ~2.8:1）。
- **停靠栏材质**：`VisualEffectBackground(material: .hudWindow, lightMaterial: .menu)`。`.hudWindow` 的浅色变体是中灰色（~`#C5`），对比度不足，因此浅色外观改用更明亮的菜单材质；深色外观保持 `.hudWindow` 不变。悬浮气泡使用 `.popover` 材质。
- 注意：`Color.accentColor`（`controlAccentColor`）与 `Color.blue`（`systemBlue`）是两个不同的系统色，默认蓝色强调下高亮元素会比旧版略深一点。

### 2.4 偏好设置、主菜单与开机自启

- **`⌘,` 偏好设置窗口**（`Views/SettingsView.swift` + `Views/FeatureGuideView.swift` + `Views/AICollaborationSettingsView.swift`）：独立无边框毛玻璃顶栏 `NSWindow`（`.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView`，`isReleasedWhenClosed = false`，始终居中并夹紧在 `remainingWorkspaceRect()` 内以防被停靠栏遮挡），顶栏采用统一 `46pt` 居中胶囊导航，分为 4 个 Tab：
  - **通用**：顶部内置 **5 幕原生 SwiftUI 微缩动画导览剧场**（`FeatureGuideView.swift`，第 1 幕实时联动「单页专注模式」开关，仅在设置页可见时驱动且自动适配「减弱动态效果」）、开机自动启动、单页专注模式（默认开启）、外观模式、菜单栏显示样式、当前版本与应用内自动更新；
  - **快捷键**：全局槽位切换修饰键、方向键「松开即切」快速切换修饰键、图标左下角槽位角标开关、呼出 / 隐藏快捷键开关、冲突说明；
  - **工作区**：停靠位置、自动避让剩余工作区、双窗分屏比例、多舞台场景分组管理、高内存小人提醒阈值与实时预览、「全桌面运行中」抽屉入口开关与忽略列表清理、切换过场动画及速度倍率；
  - **AI 协作**：本地 MCP 总控与提示音开关、指挥端（Owner）桌面工具一键接入、执行端分层 ACP Agent Pool（本机只读扫描 → 加入 Pool → 连通性自检 / 默认模型 / 全局与单 Agent 独立权限策略）。
- **入口**：主菜单「偏好设置… ⌘,」、菜单栏右键菜单「偏好设置…」、停靠栏的齿轮按钮（弹出面板为底部的「偏好设置…」）。
- **主菜单**：`LSUIElement` 应用没有默认主菜单，`AppDelegate.setupMainMenu()` 补了一份最小菜单（应用菜单 / 编辑 / 窗口）。它同时提供「偏好设置… ⌘,」「退出 ⌘Q」，并让文本输入框获得标准的 ⌘C / ⌘V / ⌘X / ⌘A / 撤销重做（AppKit 的编辑快捷键经由主菜单派发）。
- **开机自启**：`LoginItemController`（`Models.swift`）封装 `SMAppService.mainApp`：
  - `status` 映射为 `enabled / disabled / requiresApproval / unavailable`；
  - `setEnabled(_:)` 调用 `register()` / `unregister()`，在后台队列执行，并把系统拒绝的原因翻译成可读文案（例如未放入 `/Applications`：`isInstalledInApplications` 为 false 时直接给出明确提示）；
  - `requiresApproval` 状态提供 `SMAppService.openSystemSettingsLoginItems()` 跳转。

### 2.5 全局快捷键与方向键快速切换（`HotKeyManager.swift` & `ArrowQuickSwitch.swift`）

- `HotKeyModifierScheme`（`option` / `control` / `commandShift` / `disabled`）持久化于 `StageBar.hotKeyScheme.v1`；数字键 `1~9` 与 `` ` `` 固定不变，只换修饰键。
- **方向键「松开即切」预览切换**（`ArrowQuickSwitch.swift`）：支持 `ArrowQuickSwitchScheme`（`optionShift` 默认 `⌥⇧` / `controlOption` `⌃⌥` / `commandShift` `⌘⇧` / `off`），首次按方向键从当前活跃应用向相邻项移动高亮预览（弹出模式下若面板隐藏则临时无焦点亮出面板），`ArrowQuickSwitchReleaseWatcher` 监测修饰键全部松开瞬间提交切换（按 `Esc` 取消且不切换）。
- **图标左下角槽位序号角标**（`StageBar.showSlotNumberBadge.v1`）：在精简图标模式下展示 `1~9` 槽位序号（随全局快捷键开启联动）。
- `HotKeyManager.configure(scheme:toggleEnabled:onSelectSlot:onToggleSidebar:)` 首次注册回调与 HotKey；`apply(scheme:toggleEnabled:)` 先 `unregisterAll()` 再按新方案重新注册（回调不变），因此修改后旧快捷键立即失效、新快捷键立即生效，无需重启。
- 徽标文案由 `slotBadge(_:)` / `toggleBadge` 统一生成（`⌥1` / `⌃1` / `⌘⇧1` / `nil`），侧边栏、悬浮气泡、菜单栏右键菜单与状态栏 Tooltip 全部据此动态渲染；关闭全局快捷键时徽标自动隐藏。
- **冲突检测的局限**：Carbon `RegisterEventHotKey` 只拒绝**同一进程内**的重复注册（`eventHotKeyExistsErr`）；在当前 macOS 上不同进程可以同时注册相同的全局快捷键而不报错，因此与其它应用撞车无法通过注册失败来发现，只能靠设置页的说明提醒用户。`failedHotKeys` 仅在系统真的拒绝注册时才会非空。

### 2.6 节能轮询节拍（`StageStore.MonitorCadence`）

| 节拍 | 触发条件 | 轮询间隔 | `Timer.tolerance` |
| :--- | :--- | :--- | :--- |
| `active` | 默认 | 2 秒 | 0.4 |
| `reduced` | 停靠栏隐藏 **且** 菜单栏为「仅图标」（没有任何界面在展示实时数据） | 10 秒 | 2.0 |
| `paused` | 熄屏或锁屏 | 暂停 | — |

- 监听 `NSWorkspace.screensDidSleepNotification` / `screensDidWakeNotification` 与分布式通知 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`，用两个独立布尔值记录「熄屏」与「锁屏」，任一为真即暂停。
- 进入暂停前把今日时长落盘；从暂停恢复时重置计时起点（避免把离开期间的时间记到前台应用上）并立即刷新一次。
- 停靠栏显示 / 隐藏（`monitoringContextDidChange()`）、菜单栏档位变化、每个 tick 结束时都会重新评估节拍。回到 `active` 时由 `reconcileMonitorCadence()` 统一补采一次：暂停恢复，或从 `.reduced` 切回（此时上一次采样可能已是 10 秒前）。`startMonitoring()` 以「暂停」为起点交给同一个函数完成首采，启动时只采样一次；`AppDelegate.showPanel()` 另行触发一次立即采样，重复调用由 `isSampling` 去重。
- 兜底：若解锁通知丢失，任意应用激活事件会清除锁屏标记，避免轮询永久停摆。

### 2.7 进程树级资源监控（`ProcessMonitor.swift`）

- 通过 `Darwin` / `libproc` 实现与系统「活动监视器」对齐的资源统计：
  - `proc_listallpids` 获取系统全部 PID；
  - `proc_pidinfo(..., PROC_PIDTASKALLINFO, ...)` 读取父 PID（`ppid`）、总用户态/内核态 CPU Mach ticks；
  - `proc_pid_rusage(..., RUSAGE_INFO_V4, ...)` 读取 `ri_phys_footprint`（真实物理内存占用，比 RSS 更贴近活动监视器）；
  - `proc_pidpath` 读取可执行文件路径，按 `.app/` Bundle 前缀与进程父子树双向归并所有 Electron/WebView/Renderer Helper 子进程。
- **Apple Silicon CPU 换算**：使用 `mach_timebase_info` 将 Mach ticks 换算为纳秒，再与上次采样时间差相除得出百分比。
- **ACP 子进程监控**：`sampleSubprocessTrees(rootPIDs:)` 复用同一套扫描逻辑，实时汇总每个运行中 ACP CLI 及其衍生子进程（如 node、python、rg 等）的内存和 CPU。

### 2.8 原生 ACP v1 引擎与发现（`ACPDiscovery.swift` & `ACPClient.swift`）

- **环境 `PATH` 补齐**：GUI 启动的 macOS App 默认缺少用户 shell 的 PATH，因此 `ACPDiscovery` 主动拼接 `/opt/homebrew/bin`、`/usr/local/bin`、`~/.nvm/versions/node/*/bin`、`~/.bun/bin`、`~/.cargo/bin`、`~/.opencode/bin`、`~/.local/bin` 等路径。
- **内置探测表**：`agy acp`、`claude-code-acp`、`opencode acp`、`gemini --acp`、`codex-acp`、`goose acp`、`kimi acp`。
- **真实握手验证**：对命中的可执行文件拉起短生命周期子进程发送标准 JSON-RPC 2.0 `initialize`，解析 `protocolVersion` 与 `agentInfo`，避免把同名非 ACP 命令误报为可用 Agent。
- **完整 ACP v1 协议闭环（stdio 按行 NDJSON）**：
  - 请求：`initialize` → `session/new`（带 `cwd`）→ `session/prompt` → `session/cancel`
  - 服务端通知：`session/update`（支持流式正文 `agent_message_chunk`、思考过程 `agent_thought_chunk`、工具调用 `tool_call` / `tool_call_update`）
  - 服务端反向请求：
    - `session/request_permission`：在 `ACPWorkspaceView` 弹出审批卡片，回包采用 ACP 规范的双层结构 `{"outcome": {"outcome": "selected", "optionId": "..."}}`（或取消时的 `"cancelled"`）。
    - `fs/read_text_file` / `fs/write_text_file`：本地文件读写回调。

### 2.9 轻量版本更新检查（`UpdateChecker.swift`）

- **零依赖实现**：`URLSession` + `URLSessionConfiguration.ephemeral`（`waitsForConnectivity = false`，请求超时 15 秒），`GET https://api.github.com/repos/randomGear/StageBar/releases/latest`，带 `Accept: application/vnd.github+json` 与 `User-Agent: StageBar/<版本>`。
- **版本比较**：`normalize` 去掉 `v` 前缀与 `-rc1` / `+build` 后缀，`isNewer` 按语义化逐段比较；仅当远程版本**严格大于**本地版本时才提示，本地版本号缺失时不提示（避免误报）。
- **自动静默检查**：启动 5 秒后检查一次，此后常驻每 1 小时定时静默检查（`tolerance = 60s`），休眠唤醒后若满 1 小时也会延迟 10 秒补查；时间戳写入 `StageBar.lastUpdateCheck.v1`，1 小时内不重复，离线失败不覆盖已发现的新版本提示。
- **失败策略**：自动检查失败回到 `.idle`（静默）；手动检查失败进入 `.failed` 并展示可读原因（含 GitHub 未鉴权接口限流的 403 / 429）。
- **产物解析**：`UpdateInfo` 除版本与发布页外，还带 `zipDownloadURL`（资产名 `StageBar-<tag>-macos-arm64.zip`，与 `package_release.sh` 约定一致）、`checksumsURL`（`SHA256SUMS.txt`）与 `releaseNotes`（Release 正文）；`canAutoUpdate` 即 `zipDownloadURL != nil`，Release 没有 ZIP 时界面退回「前往下载」手动安装。
- **状态机**：`UpdateCheckState = idle / checking / upToDate / available / downloading(info:, progress:) / verifying / installing / failed`。`onStateChanged` **只在「阶段」变化时回调**（`UpdateCheckPhase`），下载进度每 100ms 一变但不触发，所以菜单栏 `NSMenu` 不会被高频重建。更新进行中 `check()` 直接返回，不会被新的检查打断。
- **入口**：`onStateChanged` 回调刷新菜单栏右键菜单，条目由 `UpdateChecker.updateMenuItems(for:failedUpdate:actions:)` 统一生成——有 ZIP 时是「立即更新到 vX…」（唤出偏好设置并开始下载）+「前往下载」+「复制一键升级命令」，更新进行中是可点击的状态项（点开偏好设置看进度），应用内更新失败后是「更新未完成… 查看详情…」；仅仅手动检查失败不打扰菜单。偏好设置「通用 › 版本」的主按钮、进度条、「取消」「重试」见 `Views/UpdateControls.swift`。

### 2.10 状态持久化（`Models.swift` 中的 `AppStorage`）

所有本地配置均存储在 `UserDefaults.standard`（域 `com.stagebar.app`），当前使用的键名如下：

| Key | 类型 / 默认值 | 说明 |
| :--- | :--- | :--- |
| `StageBar.managedApps.v1` | JSON `[ManagedApp]` | 受管原生应用列表（首次为空时默认取最多 6 个当前运行中的 `.regular` 应用） |
| `StageBar.focusMode.v3` | `Bool`（默认 `true`） | 单页专注模式（切应用时自动隐藏其它受管应用，v3 起默认开启） |
| `StageBar.sameSpaceMode.v1` | `Bool`（默认 `true`） | 自动铺满剩余工作区、退出原生全屏 & 随精简/列表模式自动伸缩 |
| `StageBar.sortMode.v1` | `String`（默认 `默认`） | 排序方式：`默认` / `内存` / `CPU` / `时长` |
| `StageBar.menuBarDisplayMode.v1` | `String`（默认 `iconAndFullStats`） | 菜单栏显示档位：`iconAndFullStats` / `iconAndMemory` / `iconOnly`（首次读取自动迁移旧键 `showMenuBarStats.v1`） |
| `StageBar.appearanceMode.v1` | `String`（默认 `system`） | 外观模式：`system` / `light` / `dark` |
| `StageBar.hotKeyScheme.v1` | `String`（默认 `option`） | 全局槽位快捷键修饰键方案：`option` / `control` / `commandShift` / `disabled` |
| `StageBar.toggleHotKeyEnabled.v1` | `Bool`（默认 `true`） | 是否启用「呼出 / 隐藏停靠栏」快捷键（修饰键 + `` ` ``） |
| `StageBar.arrowQuickSwitchScheme.v1` | `String`（默认 `optionShift`） | 修饰键 + 方向键「松开即切」方案：`optionShift` / `controlOption` / `commandShift` / `off` |
| `StageBar.showSlotNumberBadge.v1` | `Bool`（默认 `true`） | 精简模式下是否在应用图标左下角显示快捷键槽位序号 |
| `StageBar.acpDefaultDirectory.v1` | `String`（默认空） | 新建 ACP 会话的默认工作目录；为空时回落到 `StageStore.resolvedACPWorkingDirectory` |
| `StageBar.acpDefaultPermissionPolicy.v2` | `String`（默认 `auto_safe`） | 全局默认 ACP 权限策略：`ask_human`（人工审批）/ `auto_safe`（安全放行）/ `auto_all`（免审批）；单个 Agent 可在 `agents.permission_policy` 独立覆盖 |
| `StageBar.dockPosition.v1` | `String`（默认 `左侧`） | 停靠形态：`左侧` / `右侧` / `顶部` / `底部` / `弹出` |
| `StageBar.compactEdge.v2` | `Bool`（默认 `true`） | 边缘停靠栏是否处于精简纯图标模式 |
| `StageBar.acpExpanded.v1` | `Bool`（默认 `false`） | 侧边栏 ACP Hub 是否展开运行中子会话列表 |
| `StageBar.dailyUsage.v1` | JSON `DailyUsageRecord` | 当日各 App 前台活跃秒数（按 `yyyy-MM-dd` 跨天自动清零） |
| `StageBar.lastUpdateCheck.v1` | `Date` | 上次自动更新检查的时间戳（1 小时节流） |
| `StageBar.showACPEntry.v1` | `Bool`（默认 `true`） | 是否在停靠栏显示 ACP AI 入口；关闭后 `⌥1` 自动归还给第 1 个受管 GUI 应用 |
| `StageBar.ignoredRunningApps.v1` | JSON `[String]`（默认空） | 「全桌面运行中」里被忽略的 bundleID 列表 |
| `StageBar.showRunningDrawerEntry.v1` | `Bool`（默认 `true`） | 是否在边缘停靠栏显示「全桌面运行中」折叠入口 |
| `StageBar.switchTransitionStyle.v1` | `String`（默认 `focusGlow`） | 切换应用的过场动画：`none` / `focusGlow` / `mascotPull` |
| `StageBar.transitionSpeed.v1` | `Double`（默认 `1.0`） | 小人拖入过场播放速度倍率（`0.5` ~ `2.0`） |
| `StageBar.splitRatio.v1` | `String`（默认 `half`） | `⇧ + 点击` 一键双窗并排分屏默认比例：`half` / `primaryWide` / `secondaryWide` |
| `StageBar.stagePresets.v1` | JSON `[StagePreset]` | 多舞台场景分组列表（首次升级自动迁移旧 `managedApps`） |
| `StageBar.activeStageID.v1` | `String`（默认 `default`） | 当前激活的舞台分组 ID |
| `StageBar.memoryAlertEnabled.v1` | `Bool`（默认 `true`） | 是否开启高内存小人贴边提醒 |
| `StageBar.memoryAlertThresholdGB.v1` | `Double`（默认 `4.0`） | 高内存小人警戒阈值（单位 GB，范围 `1.0` ~ `16.0`） |
| `StageBar.agentMCPEnabled.v1` | `Bool`（默认 `true`） | 是否启用本地 Agent 协作台 MCP Server（仅监听 `127.0.0.1`） |
| `StageBar.agentMCPPort.v1` | `Int`（默认 `18421`） | 本地 MCP Server 监听端口（范围 `1024` ~ `65535`） |
| `StageBar.agentMailViewMode.v1` | `String`（默认 `单封`） | 协作信箱中栏视图模式（展示文案为「动态 / 协作单」，`rawValue` 保持兼容） |
| `StageBar.collaborationSoundEnabled.v1` | `Bool`（默认 `true`） | Owner 新收件（`Glass`）与 ACP 待审批（`Ping`）系统提示音开关 |
| `StageBar.disabledACPMailAgents.v1` | `[String]`（默认空） | 显式关闭「新建 ACP 会话自动携带本地 MCP」的 ACP 代理 ID 列表 |
| `StageBar.desktopMCPEnabled.v1` | `Bool`（默认 `false`） | 实验性只读桌面感知 `/desktop-mcp` 端点总开关 |

> 历史键 `StageBar.showMenuBarStats.v1` 已由 `StageBar.menuBarDisplayMode.v1` 取代。新增设置项请延续 `StageBar.<feature>.v1` 命名规范并统一收口到 `AppStorage`（自定义 ACP CLI 列表等尚未实现的设置项不在上表中）。

### 2.11 「全桌面运行中」抽屉（`Views/RunningDrawerView.swift` + `StageStore` + `StageBarApp.swift`）

- **定位**：主列表之外、所有桌面上正在运行的常规应用（`activationPolicy == .regular`）收纳进一个折叠入口和一块独立抽屉，**绝不平铺进主侧边栏**。
- **列表计算（`StageStore.refreshUnmanagedRunningApps`）**：每次采样前用 `NSWorkspace.shared.runningApplications` 重算——剔除主列表中的、StageBar 自身、忽略列表中的，以及进程已不存在的记录（`NSWorkspace` 偶尔残留启动途中崩溃的应用，用 `kill(pid, 0)` 确认），按 `localizedStandardCompare` 排序。新启动 / 退出的应用在一个节拍内反映到入口角标。
- **采样**：未接管应用与受管应用合并成**一次** `ProcessMonitor.sample(managedApps:…)` 调用，再按 bundleID 拆分到 `metricsByBundleID` / `unmanagedMetricsByBundleID`。`sample()` 以上一次调用为 CPU 基线并全量重扫进程，同一节拍调用两次会互相污染。
- **Space 状态**：基础分类只看窗口列表（`axDetail: false`，见 §2.2）。抽屉展开期间 `probeUnmanagedSpaceDetails()` 在 `com.stagebar.spaceprobe` 队列上做 AX 探测（同一时刻只有一轮在途），结果缓存在 `unmanagedSpaceDetails` 并细化出 `inNativeFullScreen` / `hiddenOrNoWindow`；切换桌面时缓存清空，应用重启（PID 变化）后旧结果作废。`isOffSpace` 把 `onOtherSpace` 与 `inNativeFullScreen` 都算作「异屏」：入口角标转橙、`仅异屏` 筛选与「一键收拢异屏」都以它为准。
- **操作**：`adoptRunningApp`（加入主列表并获得快捷键槽位，同时移出忽略列表）、`ignoreRunningApp` / `clearIgnoredRunningApps`、`selectUnmanagedApp`（直接切换，不贴合、不参与专注模式）、`gatherUnmanagedApp` / `gatherAllOffSpaceUnmanagedApps`（礼貌重启收拢，原生全屏的应用先退出全屏）、`quitUnmanagedApp(force:)`。
- **抽屉面板（`RunningAppsDrawerPanel`）**：无边框 `NSPanel`（`.nonactivatingPanel`，可成为 key 窗口以接收 `Esc`，但**不激活应用**），层级与 Space 行为和 `HUDPanel` 一致（`level` 相同，`.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle`），材质同为 `VisualEffectBackground(material: .hudWindow, lightMaterial: .menu)`，外观跟随 `appearanceMode`。
- **贴边展开（`RunningDrawerMetrics.placement`，纯函数）**：左停靠 → 抽屉贴其右侧、靠底部、向右展开；右停靠 → 贴左侧、向左展开；顶部 → 贴下方、靠末端、向下展开；底部 → 贴上方、向上展开；整体夹紧在 `screen.visibleFrame` 内。宽度 `468pt`（两列卡片），屏幕过窄时收窄（下限 `260pt`），过矮时网格区封顶并在抽屉内滚动；高度由 `RunningDrawerMetrics.gridHeight` 按可见条数直接算出，面板尺寸与 SwiftUI 内容共用同一组常量。
- **收起时机**：点击抽屉与入口以外的任意位置（全局 + 本地鼠标按下监听；右键菜单所在的菜单层级窗口不算，否则点选菜单项时抽屉会先被收起）、`Esc`、停靠栏隐藏、停靠形态切到「弹出」、关闭入口开关。停靠栏精简 / 展开或换屏后自动重新贴合。
- **折叠入口（三种布局各 1 格）**：精简侧边栏底部的 `运行中 / 含异屏` 小格、展开侧边栏底部的「全桌面运行中」行、顶部 / 底部横向条末端的图标按钮；图标 + 未接管数量角标（含异屏应用时用 `Color.statusOrange` 高亮，其余跟随强调色；数量为 0 时不显示角标），弹出模式下没有入口。`SettingsView`「工作区」Tab 提供入口开关与「清空已忽略应用」。

### 2.12 切换过场动画（`TransitionOverlayController.swift`）

- **三档**：`SwitchTransitionStyle`（`none` 极速瞬切 / `focusGlow` 窗口聚焦微光 / `mascotPull` 四向小人拖入），持久化于 `StageBar.switchTransitionStyle.v1`，默认 `focusGlow`（旧值 `frostedPulse` → `focusGlow`、`snapshotCrossfade` → `mascotPull` 自动迁移）。
- **窗口聚焦微光 `focusGlow`**：免权限、零切换延迟。目标应用就位后，经 `WindowController.frontmostWindowFrame(for:)`（只读 `CGWindowListCopyWindowInfo`）读取目标前台窗口的精确 AppKit 坐标，沿真实窗口外框短暂亮起一圈双层强调色微光并柔和散去，不遮挡内容。
- **四向小人拖入 `mascotPull`**：需要屏幕录制权限，未授权或工作区被本应用自身普通窗口遮挡时自动降级为 `focusGlow`。授权后先截取当前工作区画面 A 锁定在屏，星标蓝帽小人从停靠栏所在边缘探头并在幕后切至目标应用 B、穿透 StageBar 截下 B，随即以 6 帧小短腿狂蹬（`MascotRun0~5`）+ 抛物线蓝汗珠 + 脚底烟尘顺停靠方向把 B 拖/推满工作区（**左→右、右→左镜像、顶→下、底→上**），落位后站稳擦汗（`MascotWipe1`）→ 甩汗（`MascotWipe2`）退场并无缝淡出交还真实窗口。支持 `0.5× ~ 2.0×` 速度倍率（`StageBar.transitionSpeed.v1`），所有 layer 动画一律显式 `CABasicAnimation` + 看门狗兜底。
- **离线验证注入口**：`systemEnvironment`（替换屏幕录制权限与减弱动态效果查询）、`captureOverride`（替换截图来源）与 `abortForDiagnostics()`。
- **内置 ACP 工作台**：`openACPWorkspaceWindow()` / `hideACPWorkspaceWindow()` 用 `NSAnimationContext` 做 0.14s 淡入 / 淡出（减弱动态效果时不做），用递增代次作废过期回调。

### 2.15 一键双窗并排分屏（`WindowController.splitSideBySide` + `StageStore`）

- **触发**：按住 `⇧ Shift` + 点击停靠栏上任意受管应用（`StageStore.handleAppClick`），或右键选择「与当前应用并排分屏」（`50/50`、`60/40`、`40/60`）。
- **几何与保持**：`WindowController.splitRects(in:leftFraction:gap:)` 将剩余工作区切为左右两半（中间留 6pt 细缝），状态记录在 `StageStore.activeSplitPair`。在分屏期间，点击左右任一分屏窗口触发 `didActivateApplicationNotification` 时，自动避让只将其贴合回对应的半屏区域而不会拉回满屏；普通点击任意应用或点击「退出分屏」胶囊即解除分屏。

### 2.16 多舞台场景分组（`StagePreset` + `Views/StagePresetViews.swift`）

- **数据层**：`StageStore.stagePresets` + `activeStageID`，首次升级时自动把既有的 `managedApps` 迁移进 `default`（「默认」）舞台，每次增删排序受管应用时同步写回当前激活舞台与旧键。
- **入口**：精简边栏与顶/底横条提供紧凑 `StagePresetCompactMenu`，展开边栏与弹出面板顶部展示水平 `StagePresetRibbonView`；右键应用菜单支持「同步添加到其它舞台」；「偏好设置 › 工作区」提供完整增删改名与复制管理。

### 2.17 高内存小人提醒（`Views/MemoryAlertView.swift` + `StageBarApp.swift`）

- **监测与防抖**：在 `StageStore.triggerImmediateSample()` 的单次进程树采样结束后调用 `evaluateMemoryAlerts(...)`，仅当应用连续 2 个采样节拍（约 4 秒）持续超过阈值（默认 `4.0 GB`，可调 `1.0 ~ 16.0 GB`）才触发，防瞬时尖峰误报。支持「30 分钟后再说」静默与同 PID 会话内忽略。
- **表现**：独立的无边框非激活贴边面板 `memoryAlertPanel`（`MemoryAlertMetrics.panelFrame` 适配五种停靠位置），展示专属双帧扛重型珊瑚红 `RAM` 砖块小人（`MascotHeavy1.png` ↔ `MascotHeavy2.png`），支持一键礼貌重启减负与设置页「预览高内存小人提醒」。

### 2.13 受管应用拖拽排序（`Views/AppReorderSupport.swift`）

- **数据层**（`StageStore`）：`moveApp(fromID:toBeforeID:)` 让 source 占掉 target 原本的位置——向上拖排在 target **之前**，向下拖排在 target **之后**，拖到末项即排到最后一位；进入相邻的一格同样会交换，所以没有「已在原处」的空操作（方法名沿用，方向语义见注释）。`managedApps.move(fromOffsets:toOffset:)` 的 `toOffset` 是相对**移动前**数组的位置下标：向上拖取 `targetIndex`，向下拖取 `targetIndex + 1`。`moveUp` / `moveDown` 保留，另有 `moveAppToFront` / `moveAppToLast`。所有手动重排经 `commitManualReorder()` 收尾：若当前按内存 / CPU / 时长排序，自动切回 `.manual`（否则界面不反映 `managedApps` 的顺序，移动会「看起来没反应」），再持久化。
- **接线**：`AppReorderLink`（是否启用、`draggingID` 绑定、拖拽开始回调、`moveBefore` 闭包）由 `MonitorPanelView` 提供给三种应用项——`CompactEdgeAppTile`、`HorizontalAppChip`、`MonitorAppCard`——各挂一行 `.appReorderable(_:link:)`。`SidebarView.swift` 不含拖拽逻辑，避免本就很大的文件再增加类型推断负担。
- **载荷**：`NSItemProvider` 只携带 `app.bundleIdentifier`，类型是仅本进程可见的 `com.stagebar.app.managed-app-reorder`（`visibility: .ownProcess`），从其它应用拖进来的文本不会被当成排序。
- **实时让位**：`AppReorderDropDelegate.dropEntered` 调 `store.moveApp(fromID:toBeforeID:)`，包在 `withAnimation(.snappy(duration: 0.18))` 里；只有进入被拖拽项自身时不动。竖向展开列表的卡片用 `.id(app.id)`（标识跟随应用而不是位置），卡片才会滑动让位。
- **视觉与收尾**：拖拽开始时先清空悬浮气泡；被拖拽项 `opacity(0.45)`。`onDrag` 没有结束回调（松手在列表外时 `performDrop` 也不会被调用），所以 `AppDragSessionWatcher` 每 0.1s 查一次 `NSEvent.pressedMouseButtons`，全部松开即复位透明度。
- **禁用条件**：`store.searchText` 非空（搜索筛选）时不挂接拖拽——此时界面顺序不等于 `managedApps` 的顺序。右键菜单保留上移 / 下移（横向条为左移 / 右移），并补充「移到最前 / 移到最后」。

### 2.14 应用内自动更新（`AppUpdater.swift`）

零第三方依赖，只用 `URLSessionDownloadDelegate`、`CryptoKit.SHA256`、`/usr/bin/ditto` 与 `/usr/bin/codesign`。`AppUpdater` 只负责「下载 → 校验 → 替换」这一条流水线并把事件回报给 `UpdateChecker`；任何一步失败都会清掉临时目录，**当前运行的版本不受影响**。

1. **安装位置预检**（`UpdaterSupport.installLocationIssue`，不满足时连下载都不开始）：`Bundle.main.bundleURL` 必须以 `.app` 结尾；路径含 `/AppTranslocation/`（从「下载」直接打开被系统隔离）或所在卷只读（挂载的 DMG）时提示先把 `StageBar.app` 拖进「应用程序」；`.app` 或其父目录不可写时提示需要管理员权限并给出手动升级命令。
2. **下载**：`URLSessionDownloadTask` 落到 `<temporaryDirectory>/StageBarUpdate-<UUID>/`，只接受 HTTPS。进度按「变化 ≥ 2% 或间隔 ≥ 100ms」节流（`UpdaterSupport.shouldReportProgress`），总大小未知时不报进度、界面走不确定进度条。`cancel()` 之后所有迟到的回调凭 `generation` 计数作废，并且每个 delegate 回调都把 `session` 带进主线程、入口校验 `session === 当前会话`：取消后立刻重新开始时，旧会话迟到的完成回调（含 `URLError.cancelled`）会被丢弃，不会中止新下载或清掉新的工作目录。搬文件的失败原因在 delegate 队列上记入加锁存储（按「会话 + 任务」配对），随同一任务的完成回调一起传走，不依赖两个 `Task` 的执行顺序。`AppUpdater` 初始化时顺带清掉一小时前遗留的 `StageBarUpdate-*`。
3. **三道校验**（全部在临时目录内完成）：
   - **SHA-256**：下载 `SHA256SUMS.txt`，按 `shasum -a 256` 的 `<哈希>  <文件名>` 格式取本 ZIP 的期望值（兼容 CRLF 与 `*` 二进制标记），`CryptoKit` 逐 1 MiB 流式计算比对；Release 没有列出 `SHA256SUMS.txt` 资产时跳过这一步（签名校验仍然执行）。
   - **身份**：`ditto -x -k` 解压后，顶层必须有 `StageBar.app` 且其 `CFBundleIdentifier` 为 `com.stagebar.app`。
   - **签名**：`/usr/bin/codesign --verify --deep --strict <新 StageBar.app>`。
4. **签名身份比对**（`UpdaterSupport.signatureIdentity`）：`codesign -d --extract-certificates=<前缀>` 不产出证书即 Ad-hoc，否则取叶子证书（`<前缀>0`）的 SHA-256 作为身份。**只有同一张证书签发才静默替换**（`UpdaterSupport.needsSignatureChangeConfirmation`）；新版是 Ad-hoc 签名（指定要求是 `designated => cdhash …`，每次编译都不同，哪怕当前版本也是 Ad-hoc）或者签发证书变了，都弹原生 `NSAlert` 让用户确认「重启后可能需要在系统设置中重新授予一次权限，是否继续更新？」，取消则回到 `.available`。Ad-hoc → Ad-hoc 时标题为「新版仍是 Ad-hoc 签名，重启后需要重新授权」。
5. **脱离式替换并重启**：生成 `/bin/sh` 脚本写入工作目录，经 `sh -c 'nohup /bin/sh "$1" … "$5" >/dev/null 2>&1 &' -- <脚本> <旧PID> <目标.app> <新.app> <工作目录>` 启动——路径全部走 argv，脚本里不拼接任何路径，空格 / 引号 / `$` 都无需转义；随后主程序 `NSApp.terminate`。脚本每 0.1s 用 `kill -0` 等旧进程退出（最多 5s，超时放弃且不动现有安装）→ `mv` 旧版到工作目录做备份 → `mv` 新版到原位置，**第二步失败就把备份挪回去**（回滚也失败时保留备份，绝不删掉仅剩的可用版本）→ `xattr -dr com.apple.quarantine` → `open` 拉起新版 → 1s 后清理工作目录。
6. **界面**：`Views/UpdateControls.swift` 按状态拆成小视图——`.available` 主按钮「立即更新到 vX」(`.borderedProminent`) + 「前往下载」/「复制一键升级命令」+ 紧凑的更新说明（Foundation 的 Markdown 解析器识别标题 / 列表 / 链接，默认露三行可展开）；`.downloading` 确定进度条 + 百分比（总大小未知时转圈）+「取消」；`.verifying` / `.installing` 小号转圈 + 一句说明；`.failed` 红色原因 +「重试」「前往下载」。「重试」在更新失败时直接用上一次的版本信息重新下载，检查失败时才重新查询。

> **为什么固定签名身份很重要**：macOS 的辅助功能 / 屏幕录制授权绑定代码签名的「指定要求」。Ad-hoc 签名（`codesign -s -`）每次重新编译后指定要求都会变，覆盖安装或应用内更新后权限被系统重置；用同一张自签名证书签名的版本之间指定要求不变，更新后权限保留。本地与 CI 的证书配置见第 3 节。

### 2.18 Agent 邮局（`AgentMailModels.swift` + `AgentMailStore.swift` + `AgentMCPServer.swift`）

让本机多个 AI 代理按「项目 / 角色」互留时序邮件的本地服务，零第三方依赖：存储用系统 `libsqlite3`，监听用 `Network.NWListener`。

- **接入**：`StageStore.setupAgentMail()` 在启动时创建 `AgentMailStore` 与 `AgentMCPServer`，按 `StageBar.agentMCPEnabled.v1` / `StageBar.agentMCPPort.v1`（默认开、`18421`）启动。`mailStore.onChange`（80 ms 内的写入合并成一次）→ `refreshAgentMailSnapshot()` 重算 `mailProjects` / `totalUnreadMailCount` / `unreadMailCountByBundleID`，**值没变就不发布**（停靠栏监听的是整个 store）。界面是 `Views/AgentMailWindowView.swift`（邮局窗口）、`Views/AgentMailSettingsView.swift`（偏好设置 Tab）与 `Views/SidebarView.swift` 里的入口按钮。正文按行内 Markdown 显示：`MailMarkdown` 在解析前把行内代码与带协议头的 URL 之外、会被解析器吞掉的写法转义掉（`__init__.py`、`C:\Users\…`、`2*3*4`、`Array<T>` 原样显示），围栏代码块整块按普通文本显示；只放行 http(s) 链接，其余链接不带链接样式。
- **端点**：只绑定 `127.0.0.1`。`POST /mcp` 是 Streamable HTTP 的 JSON-RPC 2.0 入口（支持批量请求；通知回 202），`GET /mcp`（不提供 SSE）与其它方法回 405，`GET /health` 供探测。端口被占用（监听器进入 `.waiting`）时立刻取消监听器并报失败，不会在后台等着之后自己变成就绪；要重试就重新启动服务。只支持 Stdio 的客户端走应用生成的 bash 桥接脚本 `~/.stagebar/bin/stagebar-mcp-bridge.sh`（逐行读 JSON-RPC，用 `curl` 转发）。
- **请求筛查（所有请求的第一道关，`AgentMCPServer.rejection(for:)`）**：带 `Origin` → 403；`Host` 不是 `127.0.0.1` / `localhost`（至多跟一个端口）→ 403；`POST /mcp`、`POST /desktop-mcp` 的 `Content-Type` 不是 `application/json` → 415。本服务没有鉴权、不发 CORS 头：网页既读不到响应，也写不进来；本机其它进程仍然可以连接，所以不要把端口转发出去。HTTP 解析的请求头（64 KB）、块长度行（1 KB）、trailer（16 KB）与请求体（4 MB）都有上限。
- **六个工具**：`register_session`（注册 / 续期并取回未读摘要）、`send_mail`、`check_inbox`、`read_thread`、`ack_mail`、`list_project_status`。`ack_mail` 必须带 `project` 与 `role`，只有收件角色能确认自己项目里的信；状态只前进（`unread → read → done`），已结单的不会被降回已读。`read_thread` 与 `check_inbox(unread_only: false)` 返回**最新**的 `limit` 封（时间正序）并带 `total_count` / `truncated`；只看未读时仍是先到先处理。工具不存在回 JSON-RPC 错误 `-32602`。
- **存储**：所有读写走一条串行队列（WAL + `busy_timeout`，写操作在 `BEGIN IMMEDIATE` 事务里），文本按字节长度绑定和读取，正文里的 U+0000 不会截断后面的内容。`messages.body` 排在最后一列、摘要预存在 `body_preview`——大字段后面的列会跟着进 SQLite 的溢出链，所以概览与未读摘要只读小字段：200 封 × 300 KB 时一次概览 4 ~ 9 ms（原始实现 670 ms）。`migrateSchemaLocked()` 把旧布局整表重建。
- **上限与清理（`AgentMailLimits`）**：正文 262_144 字符、主题 500、`cwd` 1024、角色 64、项目 120、会话 ID 128、附件 50 个 × 1024 字符，超了报错、不悄悄截断。会话超过 15 分钟没续期按「空闲」显示，超过 30 天的在下次有会话注册时删除。

### 2.19 「去处理」与客户端适配层（`AgentMailDispatchService.swift` + `AgentAppAdapters.swift` + `Views/MailDispatchViews.swift`）

界面上的叫法统一成「协作台」：模块叫协作台（侧边栏简称协作）、一条消息叫动态、一个话题叫协作单、`unread / read / done` 显示为待处理 / 进行中 / 已完成、确认动作叫接手 / 完成、发起方 / 接收方叫发起 / 交给。只改展示文案（`label` / `title`）：数据库表名、状态枚举的 `rawValue`、`MailListViewMode` 存在 UserDefaults 里的 `rawValue`、MCP 工具名与工具描述、给 Agent 的接入提示词都不变——后两样是对 Agent 说的，和工具语义一一对应。

- **入口**：速览浮层里有待处理的角色行（纸飞机图标）、协作单窗口里发给非 `owner` 角色的消息卡片（带文字）与动态行（右键 `去处理 ▸`）、角色行右键 `去处理 N 条待处理动态 ▸`。左键 = 填入并发送；右键另有「仅填入不回车」「仅复制指令」。发给 `owner` 的协作单是给人看的，没有这个入口。点「去处理」**不代签**：状态仍由目标 Agent 调 `ack_mail` 改。
- **指令**（`MailDispatchInstruction`）：只有一行——多行的话有些客户端在换行处就提交了。单封：`请处理 stagebar-mail 中「项目」项目交给「角色」的协作单（标题：…，thread_id：…，message_id：…）。`；角色级：`…交给「角色」的 N 条待处理动态，并逐一处理。`
- **管线**（`AgentMailDispatchService.dispatch`，全程不在主线程做 AX）：防连点 2 秒 → 指令写进剪贴板（从这一步起，后面每一条路都保证指令已在剪贴板里）→ 辅助功能权限（没有就先保证指令已复制，再弹授权）→ 角色没关联 App 时弹菜单选一个、写完绑定接着走 → App 没在运行就拉起并降级 → **按项目挑窗口** → 切前台 → 确认当前开着的就是目标项目 → 定位聊天输入框并聚焦 → 焦点 / 非空检查 → ⌘V → 等 0.15 s → 回车前复核（前台没变、焦点还在那个输入框上、指令确实贴进去了）→ 回车 → 等 0.5 s 还原剪贴板。
- **按项目挑窗口**（`AgentWindowMatcher`，纯函数）：优先级是「指定匹配窗口」的关键字（`role_bindings.window_title_hint`，`PRAGMA table_info` 增量迁移）> 窗口文档路径落在项目根目录下 > 标题整词命中 `[显示名, project_id, 根目录末级, 倒数第二级]`。结果三档：唯一 → 取消最小化、置顶、设为主窗口和焦点窗口；多个 → 菜单列出标题让用户选；没有 → **只切过去、不贴字**。只认整词，不退回「包含」（项目 `Stage` 会「包含」在 `StageBar — Cursor` 里）；判断词边界时汉字不算词字符。单窗口的 App 不按标题挑窗口，但指定了关键字时要对得上当前窗口标题（可以用来钉住某个对话）。窗口被拉到最前后 `AXWindows` 的顺序会变，重读之后按标题 + 文档 + 位置把刚才那一个认回来，认不回来就降级。
- **点角色行「切过去」也走同一套挑窗口**（`AgentMailDispatchService.raiseProjectWindow`，选择逻辑 `pickProjectWindow` 与派发共用）：速览浮层里点一个已关联 App 的角色行（`StageStore.switchToMailRole`），先按项目把它在关联 App 里的窗口拉到最前——对上几扇也一样弹菜单让用户选——再走和点击图标一样的切换链路（受管应用的过场、同桌面避让）。不贴字、不碰剪贴板、不受两秒防连点影响；没有可挑的窗口（单窗口的 App 没指定关键字 / 这个项目没有开着的窗口 / App 没在运行 / 没有辅助功能权限）就直接切 App；用户在选择窗口的菜单里取消就不切。「窗口就绪 / 未打开」这类状态没有做：那要为每个角色持续读 AX 窗口列表。
- **客户端适配**（`AgentAppAdapterRegistry` 按 `bundle_id` 分发，不用散落的 `if/else`）：IDE 多窗口（Cursor / VS Code / Antigravity / MiniMax Code）、单窗口 IDE（ZCode：一个窗口里切项目，贴字前先看顶栏的「项目 · 分支」）、单窗口多对话（`com.google.GeminiMacOS` 在本机其实是 Antigravity；Claude / ChatGPT：看面包屑里有没有目标项目，看不出就默认不贴，可在设置里放开）、终端（按标题里的当前目录挑窗口，终端的整屏文字不拿来判非空）、通用兜底（默认只填入不回车）。
- **防贴进源码**：IDE 类必须在窗口里找到「明确的聊天输入框」（占位文字 / 描述 / 标题带聊天关键词，或位置在窗口下部且和内容区差不多宽；没在本机探测过的还必须带关键词），并把焦点放上去、读回来确认；代码编辑器（`monaco` / `editor` / `source code` …）和 IDE 内嵌的终端（`xterm` / `terminal`）一律不贴。其余 App 能找到聊天输入框就先把焦点挪过去（焦点可能停在上面的搜索框里），找不到才只看焦点是不是在可编辑文本框上。回车之前再复核一次，任何一项不满足就不回车。
- **剪贴板**（`SystemMailDispatchClipboard`）：完整快照各条目的全部类型 → 写指令并记下 `changeCount` → 发送后 `changeCount` 没变才还原；用户在这期间复制了别的东西就保留人家的。降级时指令留在剪贴板里，提示文字都写明可以自己 ⌘V。
- **提示**（`MailDispatchToastController`）：目标是别的 App，切过去以后协作台窗口里自己的提示就看不见了，所以提示条是屏幕顶部居中、不抢焦点也不接鼠标的独立面板。降级的提示用橙色图标，文案由纯函数 `MailDispatchMessages` 生成。
- **设置**（偏好设置「AI 协作」→「一键处理」）：`StageBar.agentMailAutoSubmit.v1`（填入后自动回车，默认开）、`StageBar.agentMailSingleWindowDirectFill.v1`（单窗口多对话的 App 看不出当前对话属于哪个项目时也直接填入，默认关）、`StageBar.agentMailSubmitKeyOverrides.v1`（按 App 把回车改成 ⌘回车）。
- **诊断**（角色右键「探测关联 App 的窗口元素（复制诊断）」）：只读采集目标 App 的窗口、无障碍树规模、候选输入框与判定、顶栏文字、焦点元素，复制到剪贴板。不带消息正文，也不带输入框里的内容。
- **离线验证怎么做的**：`MailDispatchEnvironment` 把辅助功能、激活、AX、菜单、剪贴板、按键、时钟全部做成可注入，测试整套换成假的（139 项：成功 / 仅填入 / 仅复制、防连点、没关联、没运行、没权限、窗口三档、项目不符、输入框与焦点、没贴上不回车、真剪贴板实现的还原规则、点角色行切到项目窗口），并逐个拆掉守卫做变异验证（37 个变异全部被抓住）。真实客户端的 AX 结构只能靠上面的诊断功能在本机只读探测：2026-12-09 的结论见 `AGENTS.md`「模拟输入之前，先把该往哪儿贴确认到位」一条。模拟按键本身离线验证不了，必须在真机上由人来看。

### 2.20 桌面感知 MCP（P0-A，只读）（`DesktopSurfaceBackend.swift` + `MacOSDesktopSurface.swift` + `DesktopMCPService.swift`）

让本机 Agent「看得见桌面」的底座：列出窗口、读某个窗口的无障碍控件摘要、窗口被挡住时后台截屏。点击、输入、云端定位是 P0-B / P0-C，这一期不提供（`trySemanticAction` / `perform` 一律回 `read_only`）。设计与三阶段拆单见 `docs/AGENT_DESKTOP_MCP.md`。

- **接入与开关**：和邮局同一个监听器、同一个端口，独立路径 `/desktop-mcp`（`desktop_*` 工具不混进 `/mcp`）。总开关 `StageBar.desktopMCPEnabled.v1`，默认关，每次请求时现读（运行中改了立即生效）；P0-A 没有设置页，只能 `defaults write com.stagebar.app StageBar.desktopMCPEnabled.v1 -bool true` 后重启。
- **鉴权**：所有 `/desktop-mcp` 请求都要带 `Authorization: Bearer <令牌>`。令牌是 32 字节随机数的十六进制，存在 `~/.stagebar/desktop-mcp.token`（0600），开关打开的服务一启动就备好。没带 / 不匹配 → 401（带 `WWW-Authenticate`）；开关关闭 → 403；令牌文件坏了 → 500 `token_unavailable`（只报错，不覆盖）。这些 HTTP 层的拒绝都是 JSON-RPC 错误对象（和 `/mcp` 的拒绝一个形状：错误码 `-32002`，机器可读的码在 `error.data.code`）。跨站筛查（`Origin` / `Host` / `Content-Type`）对这条路径同样生效，且先于其它判断。
- **和邮局隔离**：`/mcp` 仍是同步快速路径。`/desktop-mcp` 的动作交给 `DesktopSerialQueue`（异步串行执行器：同一时刻只有一个桌面动作在途，不占着线程等）。连接层为此支持异步请求——在途期间这条连接不再消费后面的请求、也不再读数据（见 `AGENTS.md`）。超时 20 秒**从请求到达算起**（排队的时间算在内），超时回 504，之后排到也不再执行；连接层另有 30 秒兜底。鉴权不排队。
- **`desktop_list_surfaces`**：`CGWindowListCopyWindowInfo` 里普通层的窗口，过滤幽灵窗口（alpha < 0.05 或不足 200 × 160，阈值和 `WindowController` 一致）、StageBar 自己的进程和隐私黑名单（钥匙串访问、系统设置、常见密码管理器：Bundle ID 精确匹配 + 应用名兜底，没有绕过开关）。保持前后顺序，`is_on_current_space` 标明是否在当前桌面。`surface_id` 是 `macos:win:<窗口编号>`。
- **`desktop_observe(surface_id, include_ax_tree = true, include_screenshot_meta = false, ax_limit = 60)`**：窗口状态 + 无障碍控件摘要 + 截屏元信息（像素尺寸、抓图那一刻的窗口矩形、JPEG 字节数；不返回图片本身）。一段失败不影响另一段，错误是 `{"code","message"}`；窗口不存在才是整次失败。
- **无障碍摘要**：复用 `AgentAXReader`（后台队列、逐次超时），先按矩形、再按标题把 AX 窗口和窗口列表对上，`window_match` 报告是哪一种；**都对不上就返回空清单**——调用方要的是这一扇窗口，不拿别的窗口的控件冒充；广度优先收集前 N 个可交互控件（常见控件角色，或带按压动作的未知角色；容器、静态文本、表格的行列不算）。被观察的 App 每次都会被设一次 `AXManualAccessibility`（派发链路只对画像里需要的 App 设；这里只有 pid，拿不到画像）——Electron / Chromium / Qt 靠它才建无障碍树，打开后这些 App 自己会有一些开销；设在原生 AppKit 应用上只得到 `attributeUnsupported`、十几毫秒（2026-12-10 实测）。每个控件带 `actions`，用的是 `AXUIElementCopyActionNames`（动作列表不是属性）。窗口自己的红绿灯按钮（`AXButton` + `AXCloseButton` 等子角色）也在清单里——它们确实可交互，嫌吵的调用方按 `subrole` 过滤。**密码框只读「角色」来认出它**：不进清单、不读标题和值、不走它的子树，只留一个 `contains_secure_field` 标记（P0-B 往云端发截图之前要先看它）。文本输入框只报占位和标识，不带用户敲进去的内容。
- **截屏**：`SCContentFilter(desktopIndependentWindow:)`，`ignoreShadowsSingleWindow = true`（带阴影的截图会比 `SCWindow.frame` 四周多出一段，照它换算坐标会系统性偏移），`showsCursor = false`；输出长边不超过 1280 像素（小窗口最多按 2 倍取），ImageIO 编 JPEG 0.8。`SCShareableContent` 缓存 5 秒，复用的缓存过期就刷新重试一次。没有屏幕录制权限时在调用 ScreenCaptureKit 之前就返回（只查询、不弹授权框）。
- **坐标**：`mapNormalizedPoint` 把 0 ~ 1000 的归一化坐标按 `origin + n / 1000 × size` 换算成 Quartz 顶左原点的逻辑坐标，**不做 `max(0, x)` 截断**（副屏在负坐标区）；归一化值越界、落点不在窗口里、不在任何一块显示器上一律报错。P0-A 没有工具会调用它，P0-B 的准星预览开始用。
- **离线验证怎么做的**：后端的外部能力全部收在 `MacOSDesktopSurfaceEnvironment` 里（窗口列表、权限、截屏、无障碍摘要、显示器范围），遍历规则是和 AX 调用解耦的纯函数。测试用假环境、假树和假后端（239 项：坐标、过滤、令牌文件、JPEG 编码、后端、遍历假树、`/desktop-mcp` 黑盒——鉴权、筛查、两个工具、批请求、并发隔离、同连接顺序、Keep-Alive 连接复用时旧的兜底计时器不错杀后面的请求、半关闭、超时），并逐个拆掉守卫做变异验证（55 个变异全部被抓住）。**包着真实系统调用的那一层（`AgentAXReader.desktopAXAccess`）假树一行都测不到，所以另有一套真机检查**：起一个自己的、不透明、放在所有屏幕之外的窗口当靶子，让产品的真实代码去读它——11 项（窗口列表里的矩形、按矩形对上 AX 窗口、密码框、按钮和未知角色的动作名、文本框不带值、控件矩形落在窗口里、静态文本不进清单、没有屏幕录制权限时直接回 `screen_recording_denied`）全过，针对这一层的 3 个变异（动作名、子角色、矩形读成空 / 0）全部被抓住。这一层缺了它会怎样：2026-12-10 developer 复审抓到「动作列表按属性读」，离线 234 项全过、变异全抓住，真机上却永远拿不到动作名。**没验到的**：别的 App（尤其 Electron / Chromium / Qt）的真实无障碍树、被遮挡窗口的后台截屏、`ignoreShadowsSingleWindow` 的实际效果（要比矩形或看图才知道对不对齐，而 P0-A 的工具不返回图）——只能在装了新版、有权限的正式 App 里由人自测。

### 2.21 多 Agent 协作框架 Phase 1（`AgentCollaborationModels.swift` + `AgentCollaborationStore.swift` + `AgentMCPServer+Collaboration.swift`）

把「物理 Agent」和「项目里的虚拟角色」分开、给任务流转记账的底座。Phase 1 只有数据、规则和 4 个 MCP 工具；自动唤醒（Phase 2 的 ACP 无头多会话、Phase 3 的 GUI 租约）不在这一期。

- **四张表**：`agents` 是全局的物理 Agent 池（一个 CLI、一个桌面 App 各一行；`agent_id` 的前缀说明来源——`acp:<扫描到的 ID>`、`gui:<Bundle ID>`、`manual:<slug>`，通道 `acp` / `cli` / `gui`，并发方式 `multi_session` / `serial_queue` / `exclusive`）。`project_roles` 是项目里的角色和它绑定的 Agent（权限、职责、互斥、匹配窗口）。`tasks` 是任务（阶段、负责人、流转 / 打回计数与上限、测试状态、乐观锁版本）。`task_events` 是只追加的时间线，同一个任务里 `seq` 严格递增（唯一索引），每条带**事件发生那一刻 `from_role` 绑定的 Agent 和模型**——之后再怎么热切换，旧事件不动。长文本列都排在各表的最后（沿用 `messages.body` 的规矩）。
- **迁移**（`migrateCollaborationSchemaLocked`）：`PRAGMA user_version` 0 → 1——建四张表、把 `role_bindings` 回填进 `agents`（只回填非空 Bundle ID，显示名先拿 Bundle ID 占位）和 `project_roles`（空串那行是「用户明确取消关联」：角色建出来、不绑 Agent，匹配窗口跟着搬）。整个过程在一个事务里（SQLite 的 DDL 也回滚），中途失败或进程被杀就当没发生过、下次打开重来；已经升过的库直接返回。原有的 `messages` 整表重建照旧先跑，所以更老的布局（`body` 不在末列、没有摘要）也能一步到位。
- **升级前快照**（需求单没要求，加的保险）：库里有项目就先 `VACUUM INTO` 一份 `<库名>.pre-v<旧版本>-<时间>.sqlite`（0600，放在库旁边，不依赖 WAL 的独立库）；空库不留，留失败不拦升级（迁移本身在事务里）。目标文件已经存在时 `VACUUM INTO` 直接失败、不会覆盖，所以文件名先挑一个空名（`AgentMailStore.backupURL`，同一个时间戳下往后加 `-2`、`-3`），失败时只收掉这一次自己写的半成品。
- **Agent 池同步**（`syncDiscoveredAgents`，由 `StageStore.syncAgentPool()` 驱动）：ACP 扫描结果 → `acp:<id>`（多会话，握手通过 online、否则 offline，记下命令路径）；装了的桌面 Agent App → `gui:<本机实际装的那个 Bundle ID>`（独占；没在运行 offline，`working` / `waiting` 是 busy，`idle` / `justFinished` 是 idle，在运行但没有快照时有信号来源算 idle、否则 online——映射是纯函数 `AgentPoolMapping`）。触发点要覆盖映射读的**每一个**输入（漏一个，池子就会停在旧状态）：`rescanACPAgents()`、启动时的握手探测回来、**用户开会话时的真实握手**（`ACPSessionController.onAgentVerified`，在 IO 队列上收到、回主线程回调）、`onSignalsChanged`、`refreshAgentApps()`、`refreshAgentHookStates()`、Gemini 窗口探测开关、**桌面 Agent App 的启动 / 退出通知**（`syncAgentPoolAfterAppChange`：只认支持的那几款；通知到达时 `runningApplications` 不一定已经更新，所以立刻同步一次、节流窗口之外再补一次）、**辅助功能权限翻转**（`refreshAccessibilityPermission()` 和 `tickMonitor()`——它决定 Gemini「在运行但没有信号」算空闲还是在线）、`setupAgentMail()`。节流到最多每秒一次，窗口里的最后一次一定补跑，写库在后台队列，失败只记日志。离线自测模式（`startsBackgroundServices == false`）下这些都不写库。**合并纪律**：只刷新运行态（`status` / `command_path` / `bundle_id`）和还是占位符的显示名（等于 Bundle ID / 命令路径 / ID 的那种）；`model_id` / `capabilities` / 并发模式 / 正经名字一律不碰，`manual` 来源的行整行不碰。这一轮没出现的该通道自动发现行记为下线。没有行变化就不写、不调 `onChange`（它会触发界面概览重算）。
- **和「去处理」的双向同步**：界面里改角色的关联 App / 匹配窗口（`setRoleBinding` / `setRoleWindowHint`）时，在同一个事务里把 `project_roles` 跟上（角色没有配置行就建一行；绑着非 GUI Agent 的角色不动，也不会被界面解绑）。**界面换了一个 App 才换 Agent**：绑定的 App 没换（只是改匹配窗口、或者把同一个 App 又选了一遍）时，角色现有的 Agent 原样保留——它可能是经 `configure_project` 登记的 `manual:*` GUI Agent，带着自定义的 `model_id` / `capabilities`，换成 `gui:<bundle>` 会把它们弄丢、还会绕过同模型互斥。反方向，`configure_project` 把角色绑到 GUI Agent 时往 `role_bindings` 写它的 Bundle ID；从 GUI 换成别的或解除绑定时留一行空串（明确「不关联」，「去处理」不再按会话 / 推断去找原来的 App）；两边都不是 GUI 时不碰。换了 App 又没给新关键字时，两边的 `window_title_hint` 都清掉（和界面换 App 的规矩一致）。
- **`configure_project`**：建项（显式传的 `root_path` 生效——邮局的 `ensureProjectLocked` 是先到先得，这里补一次更新）、登记 Agent、upsert 角色，整事务。校验的是「应用完这次改动之后」的整个项目，任何一条不过就整体回滚，连项目都不建。规矩：角色不能是 `self`；`write_exclusive` 最多一个；互斥双向生效——双方都绑了 Agent 时不能是同一个 Agent，`model_id` 都非空时还不能是同一个模型（不分大小写）；`exclusive_with` 必须指向项目里有的角色。新 Agent 只能是 `manual:*`；已有的 Agent 只能补 `model_id` / `capabilities` / `concurrency_mode`。只传 `{role, agent_id}` 是热切换，只换映射，任务 / 事件 / 邮件都不动；`agent_id` 传 null 或空串是解除绑定。没出现在调用里的角色不动。
- **`update_task`**：不传 `task_id` 是建任务（`from_role` 创建、`to_role` 负责、默认阶段 `design`、默认 `max_rejections` 3 / `max_transitions` 10，0 = 不限）；传了是流转（`advance` 要 `to_stage`、`reject`、`reassign` 要另一个 `to_role`、`test_report` 要 `test_passed` 且不能顺带改阶段 / 负责人、`close` 流向 `done` 或 `cancelled`）。`to_role` 缺省沿用当前负责人；任何动作都可以顺带上报 `test_passed`。检查的顺序是**角色存在性护栏 → 乐观锁 → 已结单 → 纯规则 `TaskFlow` → 互斥 → 熔断**，任何一步不过就什么都不写。
  - 护栏：项目配置过角色之后，`from_role` / `to_role` 必须是其中之一（防拼错角色名把任务发进黑洞；从没配置过角色的项目不管）。
  - 乐观锁：`expected_version` / `expected_stage` 对不上回 `version_conflict` / `stage_conflict`，并带上现在的值。已结单（`done` / `cancelled`）的任务拒绝一切流转。
  - 计数：`advance` / `reject` / `reassign` 流转 +1，`reject` 另外打回 +1，`test_report` 和 `close` 不占计数；每次成功的流转版本 +1。
  - 熔断：流转之后还没到终态，且打回 ≥ `max_rejections` 或流转 ≥ `max_transitions` → 阶段置为 `needs_human`，动作本身照常记一条，再追加一条 `circuit_break` 事件，返回 `circuit_broken: true`，联动邮件带熔断说明。**已经在 `needs_human` 的任务，不调高上限的流转直接拒绝（`circuit_broken`）**，不写事件、不发信——照字面实现的话每重试一次就多一条事件和一封邮件，熔断挡不住刷屏。人工确认后带上调高的 `max_rejections` / `max_transitions` 就能推进，新上限留在任务上。
  - 互斥兜底：界面里改关联 App 不经过 `configure_project` 的校验，所以建任务和每次流转都再看一眼——这一次里出现的角色（建任务：创建人、负责人；流转：操作人、流转前后的负责人）两两之间按同一条互斥规矩校验；流转里的 `close`（收尾）和 `test_report`（只有负责人自己）除外。
  - 物理快照：先取角色在 `project_roles` 里的显式映射和该 Agent 的 `model_id`；没有映射时退到「去处理」实际会用的桌面 App（手动绑定 > 会话上报）；都没有就是空串。
  - 联动邮件：`notify_mail`（默认 true）时往任务关联的协作单写一封（发件人 `from_role`、收件人流转后的负责人、主题 `[任务] <标题>`，正文有任务 ID、阶段变更、偏差说明、测试命令与结果、熔断说明），和流转在同一个事务里；任务还没关联协作单时此时新建并挂上。不发信又没给 `thread_id` 时不建空主题。
- **`query_tasks` 与 `list_project_status`**：不传 `task_id` 是看板（按阶段 / 负责人 / 测试状态筛，`limit` 默认 50、夹到 1 ~ 200，列表不带 `description`）；`summary` 永远是**整个项目**的统计（`total` / `by_stage` / `total_rejections` / `test_counts` / `circuit_broken_count`），`matched_count` 才是筛选条件下的数量。传 `task_id` 返回单任务（带 `description`）和按 `seq` 升序的完整时间线。`list_project_status` 在原有字段之外追加 `roles_count` / `open_tasks_count`（阶段不是 `done` / `cancelled`，`needs_human` 算未结）/ `circuit_broken_tasks_count`（有过 `circuit_break` 事件的）；界面的概览快照 `fetchOverviewSnapshot()` 不多跑这三个统计。
- **错误形状**：这 4 个工具的业务错误是工具结果 `isError: true`，文本内容是 `{"error": {"code", "message", "current_version"?, "current_stage"?}}`；码有 `invalid_argument` / `project_not_found` / `thread_not_found` / `task_not_found` / `task_closed` / `version_conflict` / `stage_conflict` / `circuit_broken` / `role_not_configured` / `agent_not_found` / `write_exclusive_conflict` / `exclusive_agent_conflict` / `exclusive_model_conflict` / `database_error`。原 6 个工具的入参出参、纯文本报错和 `tools/list` 里的顺序都不变，新工具排在后面。
- **没做的 / 已知限制**：`/mcp` 没有鉴权、角色是自报的，所以 `update_task` **不校验** `from_role` 是不是负责人——拦不住冒名，只会挡住正常流转（比如评审人在不持有任务时打回），真要限制得等 Phase 2 / 3 的会话身份。`manual:*` 的 Agent 在 Phase 1 没有运行态，状态一直是 offline。打回可以改用 `advance` 绕开 `rejection_count`（但 `transition_count` 照样 +1，总流转上限兜底）。上限的调整不进事件时间线（表结构是需求单定的，没有这两列）。没有删除角色、归档 Agent 的工具。删项目时角色、任务、事件靠外键级联删除，Agent 池是跨项目的、不动。**回滚**：旧版代码能直接打开升级后的库（`user_version` 不重置、四张新表不动，收发信照常）；但回滚期间用旧版改过的角色绑定，再升回来之后不会自动跟到 `project_roles`（迁移不重跑、回填不重做），需要时重新调一次 `configure_project`。离线自测模式（`StageStore(startsBackgroundServices: false)`）不写 Agent 池。
- **离线验证怎么做的**：新写了一套离线套件（放 `/tmp`，不进仓库），在隔离的 HOME / TMPDIR 里跑，共 312 项全过——A 表结构 19、B 旧库无损升级 26（库由 Phase 1 之前的代码生成：超长正文、带 NUL 的正文、更老的 `messages` 布局、迁移中途失败整事务回滚、同一个 App 绑给多个角色）、C Agent 池 28、D `configure_project` 48 + E 界面同步 17（含手动登记的 GUI Agent 不被界面换掉）、F `update_task` 90（含建任务时的互斥兜底）、G `query_tasks` 24、H 状态汇总与删项目 10、I `/mcp` HTTP 端到端 42（`tools/list` 10 个，旧 6 个逐个调用）、J 并发与通知 8。变异测试：给关键分支逐个制造缺陷共 90 个，每个单独编译并跑整套新套件，全部被抓住（84 个死在预期的那条用例上，6 个让套件在更早一步意外报错而中止）；其中 3 个是把 2026-12-10 复审修复退回去的回归变异；第一轮 89 个里有 11 个存活，追查出 2 个真缺陷（`configure_project` 显式传的 `root_path` 不生效、升级前快照的同名重试会删掉上一份好快照）和一批写得不够狠的断言；对着真实库的形状自查时又修掉 1 个（快照写好后收紧权限失败会被一起删掉）。回滚检查 14 项：先用旧代码打开升级后的库并收发信、改绑定，再换新代码打开。Agent 池触发的接线检查 13 项（**读源码的结构检查，不是行为测试**：确认启动 / 退出通知、两处权限翻转、ACP 握手回调这 5 处触发都在位，并用 10 种故意改坏的版本确认检查会红）。原有套件回归：邮局 208 / 0、派发 139 / 0、桌面感知 239 / 0、离屏界面 307 / 0；`./build_app.sh` 0 错误 0 警告。**没验证的**：`StageStore` 的触发胶水（`syncAgentPool` 和触发点）只有读源码的结构检查，没在跑起来的 App 里看过池子真的被并进去（2026-12-10 developer 复审就在这块抓到过漏掉的触发点——离线全绿不等于运行态没问题）；迁移没在真实数据库上跑过（只读核对过真实库的形状：5 张表、`user_version` 0、4 条绑定、其中 2 个 App 各绑给多个角色）。

### 2.22 执行驱动的任务看板 Phase 1.5（`TaskExecutionGraph.swift` + `Views/TaskBoard*.swift` + `Views/TaskExecutionGraphView.swift`）

协作台的第一屏从信箱换成任务看板：Agent 通过 MCP 写下的每一次任务流转，直接变成图上的节点和线。没有硬编码的阶段，也没有「以后会走到」的占位节点——**图上只有实际发生过的事**：到过的阶段、拆出来的子任务、声明过的依赖。信箱降级为二级视图：右下角收成一行的 `Communication & MCP Log`，和顶栏的 `Raw Logs`（原来的三栏信箱，「去处理」原样保留）。

- **迁移 `user_version` 1 → 2**（`migrateCollaborationSchemaLocked`）：`tasks` 追加两列——`parent_task_id TEXT REFERENCES tasks(task_id) ON DELETE SET NULL`、`depends_on_json TEXT NOT NULL DEFAULT '[]'`，外加索引 `idx_tasks_project_parent(project_id, parent_task_id, updated_at)`。
  - 用 `ALTER TABLE ADD COLUMN` 追加、**不重建表**：应用的连接开着 `PRAGMA foreign_keys = ON`，而它不能在事务里切换；重建表的第一步是 `DROP TABLE tasks`，外键级联会把 `task_events` 一起删掉。代价是新列排在 `description` 后面（行是按列名读的，列序不影响）。
  - 外键策略选 `SET NULL`：父任务被删（删项目时整棵树靠 `tasks` 自己的外键级联一起删；单独删父任务只发生在原始 SQL 层——MCP 没有删任务的工具）时，子任务升成顶层任务，而不是跟着消失。同项目、引用存在、不成环这些靠纯规则校验，外键只兜「引用的行还在」。
  - 升级前照例留快照 `<库名>.pre-v<旧版本>-<时间>.sqlite`（0600）；从 Phase 1 之前的库（0）一步升到 2 的只留一份 `pre-v0`。已经有列但 `user_version` 没跟上的库（有人手工加过）升级照样完成、列不重复。比 2 还新的库照常打开、不改版本号。
  - **回滚**：Phase 1 的代码能直接打开升级后的库并照常收发信、流转任务——新列有默认值，旧代码不读也不写它们；旧代码建出来的任务两个新列是默认值（顶层、不依赖谁），再升回来之后可以照常补依赖。已验证（`rollback` 检查 14 + 8 项）。
- **DAG 的纯规则（`TaskLinkRules`，不碰数据库）**：引用的任务必须存在、是同一个项目、不是自己；**父子关系必须是森林、依赖必须无环，两件事分开查**——「既是子任务、又反过来被父任务依赖」的混合情况不算死锁，放行。错误码 `task_self_reference` / `task_not_found` / `task_cross_project` / `parent_cycle` / `dependency_cycle`，都是 `isError: true` 的结构化结果。`depends_on` 进来先规范化（去空白、去重，最多 32 项）。父任务只能在建任务时定；依赖运行中随时可以补 / 改 / 清。
- **在等上游不拦流转**：依赖只是计数（`waiting_on_count` = 上游里没到 `done` 的个数），不是闸门——真拦的话 `advance` 会因为「上游没完」报错，Agent 就卡在那里；汇合由 Agent 自己看着数决定。
- **`update_task`**（还是 10 个工具，旧调用完全兼容）：建任务多收 `parent_task_id` / `depends_on`；流转多收 `depends_on`。**只传 `task_id` + `depends_on`、不带 `action` 是「只调依赖」**：版本 +1、不记事件、不发信、不占流转次数，依赖没变时什么都不写。同一个任务里的 `reject` 是任务内返工，和 DAG 无关，照常允许。邮件正文在依赖变了时多一段「### 前置依赖」。
- **`query_tasks`**：`parent_task_id` 传 `"root"` 只看顶层任务、传某个任务的 ID 只看它的直接子任务；`include_graph`（默认 false）给每个任务带一份 `graph`（查单个任务时永远带）。任务对象多 `parent_task_id`（顶层是 `null`）/ `depends_on` / `child_count` / `completed_child_count` / `waiting_on_count` / `waiting_done` / `waiting_total`。
- **人工恢复（`resumeTask`）**：交给人的任务由人（操作人记成 `owner`）恢复到熔断前的阶段，可以顺带把上限调高（0 = 不限）；记一条 `advance` 事件（没有 Agent 快照），默认给负责人发一封「### 人工恢复」的邮件。不调高上限就恢复 → `limits_still_exceeded`（什么都没写）；不在 `needs_human` → `task_not_interrupted`；熔断前在哪个阶段已经无从查起 → `resume_stage_unknown`。看板右栏的 `Intervene` 走这条，选项由纯函数 `TaskIntervention` 出（打回 +3、流转 +10，原来就不限的那一项不动；不限次数；回到到过的某个阶段）。
- **执行图（`TaskExecutionGraph`，纯函数）**：MCP 的 `query_tasks(include_graph)` 和界面右栏的 `Live Execution Graph` 是**同一份结果**（存储层 `executionGraphLocked` 调同一个 `build`）。
  - 节点：`id`（任务图里是 `task_id`，阶段图里是阶段名）、`stage`（自由字符串）、`owner_role`、状态 `running / completed / waiting / needs_human / cancelled`、`retry_count`、`waiting_done / waiting_total`、`task_id`、`updated_at`。线：`spawn`（父 → 子，并发分叉）、`depends_on`（上游 → 下游，汇合）、`transition`（阶段 → 阶段，串行推进），带 `returned` 和 `count`。
  - **有子任务的任务画任务图**：它自己 + 整棵子树 + 等着这批任务里任何一个的下游任务（连同下游的子树，反复扫到不再有新的）+ 这批任务依赖的、还没进来的上游（只加它自己）。超过 200 个节点只画离根最近的 200 个（`truncated`）。
  - **没有子任务的任务画阶段图**：按它自己的 `task_events` 实际到过的阶段画，第一次到的先后就是左右顺序；每一次换阶段记一条 `transition` 线，同一对阶段走过几次并成一条（`count`）。**同一个任务内的打回是局部返工**：落到的阶段 `retry_count` +1（节点顶上琥珀色回环），那一条线标 `returned`（琥珀色返回线）；阶段第一次就是被打回落到的也算一次。任务现在所在的节点状态跟着任务走（在等上游是 `waiting`，带着 `Waiting 1/3`），其余节点是 `completed`。没到过的阶段不画。
  - 活动流按节点过滤的规矩：阶段图的一个节点对应「把任务带进这个阶段」的事件（建立、推进、打回到这个阶段都算），同一个任务的事件恰好分给各个节点、不重不漏；任务图的一个节点对应那个任务的全部事件。
- **分层布局（`TaskGraphLayout.compute`，纯函数）**：自左向右分三步——① 先定哪些线「往回走」：打回造成的返回线一开始就算；其余的线做一次拓扑排序（就绪的节点里挑图里顺序最靠前的），排到一半剩下的互相等着（环，只有数据自相矛盾时才会出现）就把其中最靠前的节点的入线全改成回线；② 列号 = 最长路径（上游里最靠右的那个再往右一列）——长短不一的两条路汇合时，汇合点排在最长那条路后面，中间留白；③ 每一列里的上下顺序用重心法理三遍（按连线另一端的平均行号排，少交叉），整列竖向居中。同样的输入算出来永远一样；任务给的顺序乱了，结果也一样（按创建先后）。往回走的线从两个节点的底边出、从底下绕回去，不和前进的线挤在一起；不是打回造成的回线（`advance` 回到早先的阶段）画成虚线和打回区分。
- **界面**（`TaskBoardView` 三栏，宽 1060 的窗口下是 196 / 300 / 其余）：
  - 顶栏：`Leader MCP · Connected / Connecting / Offline / Error` 胶囊（就是本地 MCP 服务的状态——leader Agent 的指令通道）、搜索框、`Raw Logs` / `任务看板` 切换按钮。
  - 左栏：`PROJECTS`（名字 + 进行中的任务数，熔断过的带红色小三角，选中高亮）和 `AGENT POOL`（状态灯 + 通道 + `idle / busy / online / offline`）。
  - 中栏：`All / Running / Blocked`（交给人的 + 还在等上游的）`/ Done` 筛选胶囊；顶层任务是一张卡片（标题、汇总 `Running · 3 parallel · Waiting 1/3` / `Needs Human` / `Done`、负责人、阶段），子任务是缩进的一行（阶段、负责人），行尾的箭头只管展开 / 收起。搜索匹配标题 / 阶段 / 负责人 / 任务 ID，不分大小写；**命中的子任务在两层以下时，通到它的那几行都画出来，并且不看折叠状态**。
  - 右栏：`Selected Task`（标题、`Driven by leader MCP`、交给人的任务才有 `Intervene` 菜单：恢复并继续 · 上限调高 / 不限次数 / 恢复到某个阶段 / 去处理：打开协作单；其余任务只有一个去协作单的入口。**上限是 0 的地方一律写「不限」**（`TaskBoardText.limitText`；菜单第一项的标题由 `raisedLimitsTitle` 拼，恢复后的提示条 `resumeNotice` 用同一个）——不写「打回 0」，那会被读成一次都不许）→ `Live Execution Graph (Runtime)` 卡片 → `Activity · <节点 | 全部>`（时间、`from → to`、阶段变更 / 打回 / 改派 / 测试结果、偏差说明、`Returned` / `Circuit Break` 标签；打开就停在最新的一条）→ 底部的 `Communication & MCP Log (N)`（展开看这个任务协作单里的邮件，每封带「去处理」）。
  - 活动流怎么停在最新的一条（`TaskBoardActivityList`）：行是普通的 `VStack`，一次最多铺开最新的 300 条（`TaskBoardText.activityRows`，再多时计数写成「最近 300 条」）；事件先不放进滚动视图，`onAppear` / 换任务 / 换节点时才放进去，然后 `ScrollViewReader.scrollTo(最后一条, anchor: .bottom)` 带动画滚一次、0.18 秒后再不带动画校正一次——和信箱里主题视图「滚到某一封」是同一个路数。放得下的时候滚到底就是顶对齐。**两个走不通的写法**（都是离屏实测）：① `LazyVStack` + `.defaultScrollAnchor(.bottom)`：懒加载的行按估出来的高度决定铺不铺，贴底时上面的行整条是空白（第 1 条、第 6 条没画）；② 不懒加载的 `VStack` + `.defaultScrollAnchor(.bottom)`：锚点只在内容尺寸变化时才生效，`VStack` 第一遍布局尺寸就定了，锚点一次都没用上，停在第一条。
  - 事件和「每条之前的负责人」是算好捆在一起再交给视图的（`ActivityRows`）：视图里事件晚一拍才铺出来，那一拍如果拿旧的条数去索引新的那一串，点节点时会数组越界崩溃（离屏测试抓到过）。
  - 选中的任务和筛选胶囊的状态放在窗口那一层（`AgentMailWindowView`），从 `Raw Logs` 切回来看板还停在刚才那个任务上；项目换了或者任务没了会回到默认选中。
  - 画布：暗色点阵（浅色外观下也是暗的，配色是 `Theme.swift` 里固定的 `graph*` 一组——浅色外观的 `status*` 是为浅底调的深色，放到暗底上发闷，不能直接用）；点阵和线用 `Canvas` 画，节点是原生卡片（能点、有无障碍标签）；点节点活动流只看它的，「全部」恢复。放不下时整体缩小到 0.7 为止，再宽靠横向滚动；内容比视口小时居中。
    - 箭头朝哪边由线从哪个方向进节点决定（`TaskGraphPainter.arrowhead(tip:direction:)`，三种：`.right` / `.up` / `.down`）：前进的线从左边水平进节点的左边缘，箭头朝右；往回走的线从底下绕上来、进节点的底边，箭头朝上；打回的回环从上面下来、进节点的顶边，箭头朝下。第一版只会画竖着的三角，前进的线也朝下——planner 复审看出来的；当时的离屏检查只量了「有没有这种颜色的像素、有几块」，没量形状，所以没抓到。现在的检查按三角形的形状量（底边在尖的哪一侧）。
  - 数据怎么跟着变：`StageStore.agentCollaborationTick` 在邮局每次写入后加一（MCP 请求在后台线程写库，也走 `mailStore.onChange` 这条），看板靠它重读任务 / 事件 / Agent 池——快照 `mailProjects` 只在内容真变了的时候才发布，同一个数的增减带不动它。`fetchOverviewSnapshot` 现在也带上协作框架的三个数（速览浮层多了一行任务概况：`N 个进行中` + 熔断提示，点一下打开这个项目的看板，`MailFocusRequest.Intent.board`）。
- **取舍 / 已知限制**：
  - 父子成环只能靠纯规则挡（`parent_cycle`）：父任务只能在建任务时定，MCP 上造不出环，所以存储层的父链读取没有「真环」可测（相关变异在 API 层面等价）。
  - 没有子任务、但参与依赖的任务（比如一个汇合任务）单独看时画的是它自己的阶段图（节点上带 `Waiting 0/3`），不画上游——需求单写的是「childless task draws nodes from its actual `task_events` stage sequence」，照字面实现；要看整条依赖链，点有子任务的那个父任务。
  - 等上游只是计数，不拦流转（见上）；`needs_human` 的恢复只有人能做（`owner`），没有 MCP 工具。
  - `StageBarApp.swift` 没动：窗口最小尺寸还是 880 × 560，看板在这个尺寸下三栏偏窄但放得下。
  - 活动流一次最多铺开 300 条：条数不限的任务会一直长下去，全铺开一次就慢。更早的事件还在库里（`query_tasks` 查单任务给完整时间线，Raw Logs 里的邮件也都在），只是不在这一栏里铺。
  - 概览快照（`fetchOverviewSnapshot`）现在每次邮局变化都多算每个项目的三个协作计数：需求单要求速览浮层和看板左栏展示任务数与熔断提示，而它们读的都是这份快照。Phase 1 时特意不让这个热路径跑统计；现在多的是每个项目三条 `COUNT`，和快照本来就要做的（每个项目 100 个主题的概要、按角色数未读）比是小头。如果还是不想放在热路径上，可以改成浮层 / 看板打开时单独查。
  - `Intervene` 菜单点下去的效果没法离屏验证：`NSMenu` 的弹出窗口会被系统拉回屏幕内（离屏窗口也不例外），驱动它就会在真屏幕上闪出菜单。选项的取值和恢复的存储逻辑有离线检查；「点菜单项」和恢复之后的界面（提示条、`Intervene` 消失）没有离屏检查，只能真机看。
- **离线验证怎么做的**（2026-12-10，测试都在 `/tmp`、不进仓库，隔离的 HOME / TMPDIR）：后端套件共 256 项全过——K 迁移 1 → 2 共 25（拿 Phase 1 验收版代码生成的库升级：既有数据无损、快照、重入、0 → 2 一步到位、比 2 新的库不改）、L 父子与依赖 61（DAG 规则与存储、只调依赖、人工恢复）、M MCP 端到端 38（`tools/list` 还是 10 个，旧调用逐个兼容）、N 执行图与分层布局 77、O 看板纯规则 55（含上限 0 写成「不限」、`Intervene` 菜单第一项的标题）。变异测试 129 个，全部对着最终代码单独编译并跑整套后端套件：127 个死在预期的那条用例上，0 个存活，0 个编译不过，2 个核对后是等价变异。回滚检查 14 + 8（Phase 1 的代码打开升到 2 的库、建任务推进发信，再换回新代码）。原有套件回归：邮局 208 / 0、派发 139 / 0、桌面感知 239 / 0、Phase 1 套件 312 / 0（其中一条断言按 Phase 1 的设计写的是「概览快照不跑三个统计」，这一版的需求单要求速览浮层展示任务数和熔断提示，已改成断言三个数和 `list_project_status` 对得上）、离屏界面 372 / 0（旧 307 + 看板一节 65：线性、没到过的阶段不画、1 → 3 分叉 + 汇合等待、`retry #1` 回环和返回线、熔断、空状态、空项目、点节点过滤 / 「全部」/ 再点一次取消、日志栏展开和「去处理」、`Raw Logs` 来回切、筛选胶囊、Agent 写一笔看板自己变、深色外观、880 × 560、三种箭头各朝各的方向——按三角形的形状量，并且把修复退回去重编对照过，确认检查会红）。**在真实库的副本上试跑过迁移**（`sqlite3 -readonly` 备份一份到 `/tmp`，原库没碰）：版本 1 → 2、留一份 `pre-v1` 快照（0600）、`integrity_check` 前后都是 ok、九张表行数一致、索引在、`foreign_key_check` 无报错，共 11 项；Phase 1 的代码打开这份升过的库、建任务推进 6 项；再换回新代码打开并给旧代码建的任务补依赖 7 项。真实库此刻一个任务都还没有（`tasks` / `task_events` 都是 0 行），所以这次升级没有旧任务数据要迁。`./build_app.sh` 0 错误 0 警告，`StageBar Dev Signer` 签名，严格校验通过，配色扫描只命中 `Theme.swift`。离屏和变异测试抓到、已经修掉的真缺陷：树的搜索跳过「自己没命中」的父任务；「改由 X 负责」拿操作人当负责人比；五列图放不下；活动流懒加载留空白行、打开没停在最新一条；点节点时新旧事件混用数组越界崩溃；日志栏的「去处理」找不到角色时没反应。**离线测试没抓到、planner 复审看出来的 1 个**：正向连线的箭头画成了朝下（当时的像素检查只量颜色和块数，没量形状）——2026-12-10 晚连同菜单里上限 0 的写法一起修掉，上面这些数字都是修复之后重跑的。**没验证的**：`Intervene` 菜单用鼠标点（离屏驱动 `NSMenu` 会被系统拉回真屏幕）；看板在浅色 / 深色 / 各强调色下的观感和 880 × 560 下的实际可读性；搜索框打字；leader 通过 MCP 真实建任务之后看板自动更新的运行态（离屏是在假环境里让 `onChange` 拨动 `agentCollaborationTick`）。

### 2.23 协作台卡顿排查与性能隔离（`CollabPerfProbe.swift` + `Views/AgentMailWindowState.swift` + `StageStore.load*`）

Owner 反馈「协作台（任务看板与 Raw Logs）用起来很卡」（2026-12-10）。做法是先打点、量出根因再动手。探针 `CollabPerf` 留在代码里（视图在 `body` 第一行、读库前后、算布局前后各报一声；平时没人读，每一下是一次不争用的加锁和数组自增），离屏 harness（放 `/tmp`，不进仓库）接上它数「一次刷新里各做了多少事、各花了多久」。

- **怎么量的**：同一份 harness 用 `-O` 编「改动前」「改动后」两份源码，交替着跑（完整版在两个时段各配了前后，快速版一组）。改动前 = 动手之前的源码快照 + 现在的探针文件（不含 developer 后来在同一批文件里加的 Phase 2 界面；性能舞台里没有派发记录，那块横幅本来也不显示）。窗口在所有屏幕之外、全透明、不接鼠标，按 4 ms 一片驱动事件循环。每个动作看三个数：主线程 CPU（减掉同一轮里什么都不做也要用的）、从动作到主线程最后一次干活、主线程最长一次被占住（后台队列每 2 ms 往主队列丢一个探针包，晚回来的时间就是被占住的时长）。「到界面安静」不看不比——里面含测量窗口固定等的那一段。看板里切任务、切节点、换项目的「最后一次干活」也不看：活动流在 0.18 秒后有一次校正滚动（`TaskBoardActivityList`），前后都是 225–255 ms，没有参考价值。
- **先更正一版量错的基线**：第一版基线是在舞台上多留了一扇窗口的情况下量的（定位请求是广播的，两扇窗口都在干活），心跳和打字的数字被放大了好几倍——进度信里写的「看板心跳 96 ms、Raw Logs 心跳 110 ms、写信框每敲两个字 63 ms、搜索框 97 ms」，重量的结果是 4.6、42、19、10 ms。下面的表全是更正之后量的。拿新 harness 量出来的「改动后」去比旧 harness 量出来的「改动前」，等于没比。
- **前后对比**（主线程，毫秒；优化前、优化后各两轮，写的是两轮的范围）：

  | 场景 | 优化前 | 优化后 |
  | :--- | :--- | :--- |
  | 采样心跳 · 看板（0 个 / 30 个任务），每 2 秒 | 更新 4.5–4.6；不重画 | 更新 0.20–0.26；不重算、不重画 |
  | 采样心跳 · Raw Logs（7 封 / 24 封），每 2 秒 | 更新 26–28 + 重画 15–16 | 更新 1.3–1.5；不重画 |
  | 采样心跳 · 协作台窗口关着之后（开过一次），每 2 秒 | 更新 57（没人看也在算） | 更新 1.3 |
  | 看板搜索框 · 每敲两个字 | 10.2–11.1 | 8.2–8.7 |
  | Raw Logs 写信框 · 每敲两个字 | 19.2–19.4 | 18.4–18.7 |
  | 看板 · 一次写入（推进并通知） | 19.0–19.4；被占住 9.8–10.1；主线程同步读库 9 次 | 11.8–12.4；被占住 4.5–4.9；同步读库 0 次（后台 5 次） |
  | Raw Logs · 来了一封（收件箱落在通知类协作单上） | 118–123；被占住 46 | 60–66；被占住 39 |
  | Raw Logs · 来了一封（停在打开的长协作单上；快速版各两轮） | 181–208（最重 244–247）；被占住 94–97（最重 135–162） | 92–108（最重 108–113）；被占住 41–59（最重 61–63） |
  | Raw Logs · 切项目 ※ | 225–227（最重 431–495）；被占住 110–117（最重 310–346） | 104–112（最重 135）；被占住 56–57（最重 78） |
  | Raw Logs · 切协作单 ※ | 343–364（最重 422）；被占住 270–288（最重 362） | 152–171（最重 264）；被占住 55（最重 181） |
  | 看板 ↔ Raw Logs 切屏 | 129–131；被占住 118–121 | 124–130；被占住 99–103 |
  | 看板 · 切任务 | 62–66；被占住 51–53 | 63–65；被占住 38–40 |
  | 看板 · 切节点 | 18–19；被占住 13 | 18–20；被占住 12–13 |
  | 看板 · 切项目 | 56–58；被占住 46–48 | 51–57；被占住 38–41 |

  ※ 这两行量的时候右栏的落位还没修完（切项目被拆掉重建、没跟到最下面；切协作单是带动画滚过去的），不能算数；最终代码的数在下面慢的时段那张表里（切项目 278 → 122、切协作单 339 → 89 ms）。快速版（只跑 Raw Logs 的那几段，交互段照跑）前后各两轮里别的数：写信框 16.9–18.8 → 15.4–15.8 ms，搜索框 9.0–9.8 → 6.9–7.0 ms（切协作单 322–326 → 154–185 ms、切项目 234–267 → 121–130 ms 同样带着 ※ 的问题，最终代码的快速版 + 交互段上切项目 124–126 ms、切协作单 88–89 ms）。**绝对值随时段变，前后只在同一时段内交替着比**：05:40 之后这台机器整体慢了一截——同一个「优化后」二进制，什么都不做时空转 0.4 秒用的主线程 CPU 从 3.7 涨到 10.7 ms；探针计数完全一样，看板的切任务 63 → 97 ms、切节点 18 → 49 ms、一次写入 12 → 39 ms，Raw Logs 来一封 60–66 → 91 ms、切项目 104–112 → 121 ms。是同样的活干得慢了，不是多干了活；原因没查。上表是 04:07–04:32（快的时段）完整版的两组前后；快速版的两组在 04:32–04:46；慢的时段里完整版的前后配了三组（06:12 / 06:17、07:43 / 07:48、08:39 / 08:44），下表是最后一组——优化后是**最终代码**（各一轮）。两个时段里「看板这几项 CPU 没降、最长一次被占住降了」「Raw Logs 的几项大幅下降」都成立：

  | 场景 | 优化前 | 优化后 |
  | :--- | :--- | :--- |
  | 采样心跳 · 看板（0 个 / 30 个任务），每 2 秒 | 更新 3.9 / 3.9 | 更新 0.29 / 0.31 |
  | 采样心跳 · Raw Logs（7 封 / 24 封），每 2 秒 | 更新 23.9 / 22.6 | 更新 1.3 / 1.3 |
  | 看板搜索框 · 每敲两个字 | 8.8 | 6.9 |
  | Raw Logs 写信框 · 每敲两个字 | 16.6 | 15.7 |
  | 看板 · 一次写入 | 46.2；被占住 22.6 | 38.5；被占住 15.9 |
  | Raw Logs · 来了一封 | 146；被占住 51 | 87；被占住 41 |
  | Raw Logs · 切项目 | 278（最重 490）；被占住 141（最重 259） | 122（最重 143）；被占住 79（最重 85） |
  | Raw Logs · 切协作单 | 339（最重 406）；被占住 276（最重 350） | 89（最重 122）；被占住 35（最重 58） |
  | 看板 ↔ Raw Logs 切屏 | 147；被占住 130 | 141；被占住 101 |
  | 看板 · 切任务 | 98；被占住 74 | 94；被占住 48 |
  | 看板 · 切节点 | 47；被占住 33 | 39；被占住 29 |
  | 看板 · 切项目 | 92；被占住 69 | 78；被占住 50 |


- **按量出来的影响从大到小**：
  - **① Raw Logs 每 2 秒跟着 `StageStore` 的心跳白算一遍、白画一遍**。窗口根视图原来写 `@ObservedObject var store`，而 `StageStore` 的 `@Published` 每 2 秒跳一次（受管应用的内存 / CPU、窗口所在桌面、Agent 信号），每一拍整窗重算 + 重画。Raw Logs 一拍是重算 26–28 ms 加重画 15–16 ms——「开着 Raw Logs 什么都不做，每两秒卡一下」就是它；看板同样在重算，但只要 4.6 ms，而且画出来一样、不重画。**窗口关着的时候也一样**：真实的 App 里协作台窗口关掉之后不销毁（`openAgentMailWindow` 下次打开接着用），视图树还在，心跳照旧让它整窗重算——离屏实测只关窗口、不动视图树，一拍 57 ms（慢的时段量的）。也就是说这个窗口自启动以来开过一次之后，哪怕一直关着，主线程也每 2 秒被它占掉几十毫秒；这一条是 Owner 看不见的。
    - 改法：窗口只观察 `AgentMailFeed`（`Views/AgentMailWindowState.swift`）。它订阅 `StageStore` 上协作用得着的那几个属性的发布器（项目列表、未读数、MCP 状态 / 端口、受管应用、定位请求、列表模式、邮局变更计数），**比过值、变了才转发**。不经过主队列：`@Published` 的 `$属性` 在赋值那一刻同步发出，而没有前台窗口的进程往主队列丢的块会被系统合并定时器、晚几百毫秒才执行（离屏实测）。采样心跳于是传不进视图树（0 次重算、0 次重画）。
    - 看板上的无头派发横幅（运行中标识、最近一次工具调用、内存 / CPU、「停止」）跟着邮局变更计数走：派发的每次写入（标记运行、更新工具调用、结束）都记在同一个邮局库里，窗口重读时把当时的派发记录和资源占用一起读回来（`TaskBoardSnapshot.load`）。
  - **② 时序流不懒加载，加上一件事拆成好几次事务**。
    - 时序流 30 封以内原来是普通的 `VStack`，整体重排：每来一封新邮件所有卡片跟着重量。同一个二进制上的开关对照（4 批）：24 封的协作单每来一封，不懒加载是主线程 CPU 108–133 ms、最长一次被占住 61–161 ms；懒加载是 84 ms、43 ms，和「把整个时序流拿掉」一样好（83 ms、48 ms）。卡片上的文本选择（`textSelection(.enabled)`，每张卡片一个 `NSTextField`）不是主因（去掉它 108 ms，和不去掉一样），没动。Markdown 解析也不是：一封 4 KB 的正文 0–1 ms。
    - 改法：时序流一律 `LazyVStack`；落不准靠 `scrollTo` 之后 0.18 秒的第二次校正（原来只有「滚到某一封」有，现在「新邮件跟到最下面」也有）。
    - 事务：`feed` 一发布，整窗 `body` 和各栏都重算；看板原来还分别监听「变更计数」和「项目列表」，同一笔写入各读一次（一次写入读库 9 次）。改法：Raw Logs 各块视图做成 `Equatable` 的壳（`AgentMailTopBar` / `AgentMailSidebarColumn` / `MailRoleRow` / `AgentMailThreadDetailHeader` / `AgentMailTimelineView` / `AgentMailMessageCard` / `AgentMailComposerView` / `AgentMailMiddleColumn` / `AgentMailMessageRow`），看板是 `TaskBoardView` 和 `TaskBoardDetailPane`。`==` **比数据、不比回调**（闭包不参与比较；`@State` / `@ObservedObject` / `@Binding` 仍由那份状态自己驱动）。读回来的结果和现在一样就不赋值（`mailMessagesApplied` / `mailItemsApplied` 探针只在真换了数据时响）。看板把「变更计数」和「项目列表」并成一个 `DataTrigger`，同一拍里两样都变只读一次。
  - **③ 读库放在主线程上，读回来之前界面只能干等；Raw Logs 里切项目、切协作单是「清掉 → 读完 → 再画」的好几拍**。
    - 改法：界面一律走 `StageStore.loadTaskBoard` / `loadMailMessages` / `loadMailThreadSummaries`——在 `mailRefreshQueue` 上读完、回主线程应用，调用方带世代号（读回来时已经又读了一次、或切了项目 / 协作单，就丢弃），读回来的结果和现在一样就不动界面。`TaskBoardSnapshot` 在后台顺手把任务索引、执行图的分层布局算好（原来在 `body` 里现算，卡片和画布各算一遍）。`fetch*` 那几个同步入口只留给离线测试。探针 `db*` 的主线程样本现在是 0（性能 harness 带断言）。
  - **④ 看板换项目时右栏先空一拍**。`onChange(of: selectedProjectID)` 原来先把选中的任务清掉，读回来再选中默认任务，右栏在中间空一拍。
    - 改法：换项目时不清选中，中栏和右栏先留着上一个项目的；`TaskBoardSnapshot.load` 发现指定的任务不在新项目里就读最早建的顶层任务；`apply` 把右栏、选中的节点、展开的日志栏、选中的任务在同一个拍里一起换。去后台读一回（`boardReload ×1`）、右栏重算 1 次（性能 harness 带断言）。Raw Logs 那一侧一次换项目照旧读 3 次——它的状态还挂在窗口根上（见下面「没解决的」）。
- **量出来很小、如实降级的三条**（结构上该这么改，但不是卡顿的主因）：
  - 输入框的字挪出窗口级 `@State`：草稿（`MailComposerDraft`）、正文（`MailComposerBody`）、搜索词（`TaskBoardSearchModel`）、提示条（`CollabToast`）各是一个 `ObservableObject`，窗口用 `@State` 只存引用，谁显示谁观察；正文和草稿的头一行分开。写信框每敲两个字 19.2–19.4 → 18.4–18.7 ms，搜索框 10.2–11.1 → 8.2–8.7 ms。正文单独拆出来省了多少没有单独量（这几个数是一组的合计）。
  - 主线程同步读库本身很便宜：任务列表 0.08 ms、右栏 0.23 ms、24 封邮件 0.13 ms；4 个后台线程不停地读库时最慢 2.1 ms。挪到后台图的是「界面不等锁」和「少几拍事务」，不是省 CPU。
  - `Equatable` 的壳只省 `body`，省不了布局（见下）。
- **没解决的（量过的）：SwiftUI 每次事务都把整窗重排一遍**。`sample` 采样：一次更新里 `body` 重算只占 0.3%，布局占 85% 以上；视图图里任何一处一变，布局失效一路传到根。所以写信框每敲一次字还是约 18 ms、看板搜索框约 8 ms，拿掉哪一块面板都差不多（10 个变体的对照实验）；看板的切任务 62–66 → 63–65 ms、切节点 18 → 18–20 ms、切屏 129–131 → 124–130 ms、换项目 56–58 → 51–57 ms，CPU 都没降——降的只是最长一次被占住（读库不在主线程上了）。**剩下的开销在哪一块**——同一个二进制上把各块换成占位的对照（快速版 + 交互段，05:45–06:04 量的，是下面说的「慢的时段」里的绝对值）：
  - 看板切任务 96 ms：**活动流（`TaskBoardActivityList`，42 条事件）占 48**，执行图那一块卡片（`Canvas` 的点阵连线 + 节点卡片）占 11，右栏其余的部分约 13——整个右栏 72，右栏整个拿掉只剩 24 ms；最长一次被占住 50 → 20 ms（拿掉活动流）。切节点 49 ms：活动流占 25。换项目 83 ms：右栏 48（其中活动流 32、执行图卡片 8）。搜索框每敲两个字 7.1 ms：右栏只占 2.2。
  - Raw Logs 切协作单 155 ms：**时序流（消息卡片）占 110**（整个拿掉是 44 ms），最长一次被占住 38 → 24 ms。来了一封 109 ms：把时序流整个拿掉还是 105——懒加载之后它在这一步里只占 4 ms 左右，剩下的是两次事务各自把整窗重排一遍。切项目 129 ms：时序流占 29。切屏 139 ms：右栏 18、时序流 12，其余是整窗重排。
  - 一封信到达仍是两次事务（`feed` 发布一次、消息读回来一次）；看板显示着的时候 Raw Logs 的状态还在后台同步，它的每一次变化窗口根都要跟着重排（看板自己不重算了，见 ② 的 `Equatable`）。试过、无效的（都离屏实测）：给输入框定宽定高（18.66 → 18.66 ms）、把输入框放进嵌套的 `NSHostingView`（反而 19 → 31 ms）。
  - **下一步的方向（没做，按上面拆出来的大小排）**：① 看板的活动流（切任务的一半）——它是不懒加载的 `VStack`（为了贴底打开时上面不留空白），42 条事件每条 3–5 个 `Text`，换一次任务全部重排；可以先把时间、角色、标签并成一个 `Text`，或者只先铺最近的十几条、往上滚再补；② Raw Logs 的消息卡片（切协作单的七成）——是正文的文本排版：把卡片上的文本选择去掉只省 10 ms 左右（切协作单 155 → 144 ms，同一个二进制上的对照；来一封、打字不变），所以不用为了性能去掉它；可以考虑按邮件记住卡片高度、切换时不重新量；③ 把一封信到达的两次事务并成一次（`feed` 的发布扣到消息读回来再一起应用），把 Raw Logs 那一屏的状态挪出窗口根；真要拦住整窗重排，得把整块面板做成岛、让外层的视图图只剩几个节点。
- **取舍 / 已知限制**：
  - 按钮动作里的写库（接手 / 完成 / 全部已读 / 恢复 / 停止派发）还是同步的：各是一次小写入，没争用时几毫秒。这轮只把「读」挪到了后台。
  - 切过去的内容不再是「等读回来再一起出现」：Raw Logs 切项目、切协作单和看板换项目时，旧内容会先多留一小会儿（读库那几毫秒），读回来一拍换完。快速连点时中间那一下不显示，只显示最后点的那一个（世代号丢弃过期的那份）。（Raw Logs 切项目起初并没有做到——右栏先空了一拍，连带落点也变了，见下面「离线验证」里的第二处回归。）
  - **右栏的落位**。读库挪到后台之后，时序流出现的时候内容可能已经到齐、`onChange` 不为初值响，所以它的 `onAppear` 里补：带着定位请求新开窗口时（停靠栏图标 / 速览浮层点进来；真实的 App 里 `openAgentMailWindow(focus:)` 就是先建窗口、紧接着发定位请求）滚到要高亮的那一封、不带动画，只管这个窗口里头一回出现（`revealsOnAppear`；以后从看板切回来重建时和原来一样停在顶上）；一打开就在 Raw Logs 上的窗口（只有 harness 这么建）头一回出现跟到最下面（`followsToBottomOnAppear`），和原来一样。
  - **整条主题换了（点开另一条、换了项目）时直接落到最新一封，不带动画**；只是来了新邮件照旧带动画。时序流监听的是头一封和最后一封的编号，头一封变了就直接落过去。原因是量出来的：修完下面的回归之后右栏不再拆掉重建，切项目也照常跟到最下面了，可「Raw Logs 切项目」的 CPU 从 122 变成 237 ms——带动画滚过去的话，懒加载的时序流会把路上经过的卡片一张张实例化、排版（探针计数：消息卡片 1.5 张 → 3.25 张）。同一个二进制、只差这一处的对照（慢的时段，快速版 + 交互段，交替各两轮）：切项目 222 / 233 → 124 / 126 ms（最长一次被占住 89–94 → 80 ms），切协作单 147 → 89 ms，来了一封、切屏、看板换项目都不变。**观感上和原来有一点不同**：原来点开另一条协作单是内容换完再带动画滚到最下面，现在直接就在最下面。
  - **有一处行为变化，不是工单要求的，复核时可以否**：主题视图下点「查看收件箱」，现在一律落到那条主题的最新一封；原来停在最上面（离屏探针里三种触发方式改动前都是最上面：请求先于窗口、窗口先建再发请求、窗口停在 Raw Logs 上再点）。起因是修完下面的回归之后这三种里有的变成了最新一封、有的还是最上面（看默认那条主题的邮件和收件箱列表谁先读回来），不一致；统一到最新一封的依据是 `finishPendingInbox` 的注释里本来就写着「落到最新的一封」（单封视图下它落到的是那一封，主题视图下原来却停在最早的一封）。实现是窗口的两笔记账：时序流在屏幕上、正显示着这条主题（内容不会再换）就把 `followNow` 加一，它马上滚；它这会儿不在屏幕上、或者显示着别的主题，就记 `followWhenTimelineAppears`，等它出现时补，或者等新内容到了自己跟。要否的话只去掉这两笔，别的落位不受影响。
  - 时序流懒加载之后，短协作单里落点靠第二次校正（0.18 秒后）；离屏验了「新邮件跟到最下面」，真机上的滚动观感没看。
  - 数字都是离屏、`-O`、这台机器上的相对值，同一批里头一个跑的偏高（前后对比因此交替着跑）；滚动（J6 / J7）在离屏窗口里滚不出真实的内容变化，量不了；真机 Retina / ProMotion 下的观感、滚动、中文输入法下的打字（harness 是直接往输入框里塞字，不过输入法的组字过程）要真机验收。
  - 探针 `CollabPerf` 留在产品里，`sample` 里看不到它。
- **离线验证怎么做的**（测试都在 `/tmp`、不进仓库，隔离的 HOME / TMPDIR）：构建——`./build_app.sh` 0 错误 0 警告，`StageBar Dev Signer` 签名，严格校验通过，配色扫描只命中 `Theme.swift`。离屏功能——快速版 78 / 0、完整版 372 / 0，都是最终代码上跑的。性能 harness（`-O`）——优化后的二进制快速检查 37 / 0（带断言）；完整版 39 过 / 2 败，败的两条是 G9「打开的长协作单里来了新邮件」的检查：完整版里 G3 的看板写入会给 glm 生成更新的通知邮件、收件箱落到通知类协作单上，这两条检查的前提不成立（同一个二进制的快速版里是过的）；优化前的二进制 34 过 / 7 败（多出来败的 5 条断言的就是优化本身：主线程上同步读库、窗口关着时心跳还在重算、看板换项目读了不止一次）。断言管着：采样心跳时协作台没有重算、没有重画；界面里没有在主线程上同步读库；看板换项目只去后台读一次、读回来的那一份正好用上一次、右栏只重算一次；时序流懒加载的行为（来了一封跟到最下面、选中的那一封不动）；每个交互之后界面确实换过去了（文字识别）。
  **这轮改动自己带出来过三处回归，都是同一类：视图出现的时候内容已经到齐，靠 `onChange` 触发的动作不响。** 第一处是功能完整版抓到的：读库挪到后台之后，带着定位请求新开窗口时右栏头一回画出来就同时有了邮件和要滚去的那一封，`onChange(of: scrollTargetMessageID)` 不会为初值响，右栏停在最上面（370 / 2，败的是 D10 的浅色、深色两条）；快速版那 78 条不覆盖这条路，所以做完五个小时之后才发现。另写了一个专门的探针，在改动前后的两份代码上对照：改动前 8 种组合（请求先于窗口 / 窗口先于请求 × 放大 1 倍 / 1.5 倍 × 同一个项目 / 换了项目）全部落到要高亮的那一封，改动后「请求先于窗口」的 4 种全停在最上面；修完 8 种全过。后两处功能完整版 372 条也没查到，是专门的探针抓到的：先是「跟到最下面」探针（没有选中单封时连来 20 封，逐封读右栏结尾；新来的 20 封两个版本都是 20 / 20）的头一项没过——窗口直接开在 Raw Logs 时右栏停在最上面（这条路只有 harness 走）；顺着写了「停在哪」探针（`section-landing.swift`，11 条路在改动前后各读一遍右栏的第一张 / 最后一张卡片在不在），抓到真实 App 走得到的一条：**Raw Logs 切项目落到最上面**（改动前落到最新一封；三次切项目都复现）。原因是读库那几毫秒里上一个主题不在新项目的已加载列表里，`displayedThread` 成了 nil，右栏先空一拍、读完再重建，重建时内容已经到齐——和「取舍」里写的「旧内容先多留一小会儿」并不一致。修法：右栏留一份正在显示的概要（`shownThreadSummary`），读回来之前不拆，标题和邮件一拍换完，时序流一直在、新内容一到照常跟到最下面；头一回出现就带着内容的，由 `onAppear` 补。修完 11 条路里 8 条和改动前逐条一致（切项目 ×3、切协作单 ×2、直接开在 Raw Logs、看板切到 Raw Logs、看板 → Raw Logs → 看板 → 再切回来），另外 3 条是上面说的那个有意的变化。
  量性能的那几轮里有一轮（优化后完整版）被同时跑的功能回归污染了，作废重跑；其余各轮之间没有别的重活。旧的后端套件（Phase 1.5 的 p15、邮局 regress、派发 dispatch、桌面感知 desktop、Phase 1 的 collab）在当前 worktree 编不过：Phase 2 让 `AgentMCPServer*.swift` 依赖 `TaskDispatchStore.swift` / `ACPClient.swift` 里的类型（`TaskDispatchRouting`、`PreparedTaskDispatch`、`ACPJSONRPCID`），套件的文件清单没带——这轮没有重跑它们。它们编译的文件里没有这轮改动的任何一个（逐个看过构建脚本），所以也测不到这轮的改动；变异、回滚脚本同样不含这轮的文件。**没验证的**：滚动（J6 / J7）在离屏窗口里滚不出真实的内容变化；带动画的第一次 `scrollTo` 在离屏窗口里不推进，看落点只能看 0.18 秒后的校正之后；`Intervene` 菜单；真机 Retina / ProMotion 下的观感、中文输入法下的打字；按钮动作里的同步写库在争用时的表现。最终代码（08:18 的构建）上的整套确认：构建 0 / 0、签名与严格校验通过、配色扫描只命中 `Theme.swift`；三个专门的探针——「带定位请求新开窗口」8 种组合全过（13 / 0）、「跟到最下面」点开就在最下面 + 连来 20 封 20 / 20（16 / 0）、「停在哪」11 条路（见上）；离屏功能快速版 78 / 0、完整版 372 / 0；性能快速检查 37 / 0；性能完整版优化后 39 过 / 2 败（同两条已知）、优化前 34 过 / 7 败；慢的时段完整版前后各一轮就是上面那张表（08:39 / 08:44）。中间有一组的数不能用：右栏改成不拆掉重建之后切项目又照常跟到最下面了，可那是带动画滚过去的，「Raw Logs 切项目」从 122 变成 237 ms（07:43 / 07:48 那一组）——对照实验找到原因（见「取舍」里「整条主题换了时直接落到最新一封」），改成直接落过去之后才是上表的 122。
  **工单之外记一笔（没动它，建议单开一张单）**：正在跑的 `/Applications/StageBar.app` 是 12-10 21:29 的构建（不含这轮改动），开了 12 小时，footprint 5.9 GB（`footprint`：全是 `MALLOC_SMALL`）、常驻约 1 GB，系统交换区用了 2.8 GB；平均占四分之一个核（3 秒的采样里主线程基本闲着，活着的栈都是 SwiftUI / Observation 的）。离屏在改动前 / 后的代码上各打了 600 拍心跳（窗口开着 300 拍、关掉之后 300 拍），footprint 每拍只动几 KB（噪声之内）——每拍重算不是这个漏的原因；来源没查。

### 2.24 Phase 2 / 3 统一任务调度、协作台一键重置、P0 / P1 安全加固与 Agent 协议抽象（`AgentProtocol.swift` + `AgentImplementations.swift` + `TaskDispatchStore.swift` + `HeadlessACPRunner.swift` + `GUIDispatcher.swift` + `AgentMCPServer+Collaboration.swift`）

- **数据库版本 `PRAGMA user_version = 4`**：
  - `2 → 3` 事务迁移新增 `task_dispatches` 表（记录每次派发的 `dispatch_id`、`project_id`、`task_id`、`role`、`agent_id`、`channel_type`、`cwd`、`acp_session_id`、`permission_policy`、`reused_session`、`status`、`base_task_version`、`timeout_seconds`、`child_pid`、`last_tool_call`、`error_message`）。
  - `3 → 4` 事务迁移为 `agents` 表新增 `verified_at` 与 `verification_summary` 两列，并做一次幂等 `role_bindings → project_roles` 回填；自 v4 起 `project_roles` 成为角色绑定的唯一真相源（彻底移除 `role_bindings` 双写及基于 `agent_name` / `sessions.bundle_id` 的隐式假绑定），每次升级前均通过 `VACUUM INTO` 生成 `0600` 快照。
- **13 个本地 MCP 工具（`/mcp`）**：在原 6 个邮局工具 + Phase 1 的 4 个协作工具基础上新增 `dispatch_task`、`cancel_dispatch` 与 `verify_agent`：
  - **统一 `Agent` 协议抽象与 `AgentRegistry`（`AgentProtocol.swift` + `AgentImplementations.swift`）**：抽象顶层 `Agent`（`verifyConnectivity` / `dispatch` / `cancel` / `shutdown`）及 `ACPAgent`（`ACPDefaultImplementation`）、`GUIAgent`（`GUIDefaultImplementation`）子协议；`TaskDispatchRouter` 改为基于 `AgentRegistry` 多态分流，消除 `.gui` / `.acp` 硬编码分支。
  - **连通性自检与 `verify_agent`（第 13 个工具）**：ACP 执行真实 `initialize` 握手，GUI 执行只读自检（安装状态、辅助功能权限、窗口树可读、聊天输入框定位、Hook / MCP 接入，默认绝不抢前台焦点），输出分项 `checks` 清单并将 `verified:*` / `cap:*` 能力标签持久化回 `agents.capabilities_json`（保留用户自定义无前缀标签，一次验证、跨项目复用）。StageBar 启动发现完成后自动对已运行且已授 AX 权限的 GUI App 静默跑一次只读自检。
  - **ACP 无头通道与 `ACPWorkspaceView` 统一会话池（`HeadlessACPRunner.swift` + `ACPClient.swift` + `Views/ACPWorkspaceView.swift`）**：全流程运行在独立串行 `runnerQueue`，不占主线程、不抢焦点；按 `(project_id, role, agent_id)` + 规范化 `cwd` 维护会话池并自动注入 `stagebar-mail` MCP；后台派发的 ACP 会话实时挂载至 `ACPWorkspaceView` 标签栏（带「任务 · 角色名」徽标），流式展示思考过程、文本输出、工具调用、工作目录与 RAM/CPU 占用，支持手动停止、补发后续指令，并直接复用 `permissionCard`（允许一次 / 拒绝）承接权限审批闭环；支持握手期（`connecting`）即时取消与空闲会话 TTL 定期回收（默认 300 秒）。
  - **GUI 独占租约调度通道（Phase 3，`GUIDispatcher.swift` + `AgentMailDispatchService.dispatchAutomated`）**：多个 `GUIDefaultImplementation` 共享全局串行 FIFO 独占租约队列与 `MailDispatchFocusLease`；在持有租约期间按适配器能力执行按需打开项目目录（`auto_open_project`，默认 `false`）、新建对话快捷键（`new_session`）、输入框守卫与单行指令粘贴校验，投递并还原剪贴板后立即落为 `completed` 并释放租约。
  - **统一 Agent Pool 角色选型 UI（`Views/AgentPoolPickerView.swift` + `TaskBoardColumns.swift` + `AgentMailWindowView.swift` + `AgentCollaborationOverviewView.swift`）**：彻底收口早期「未绑定应用 · 关联…」壳子，统一通过 `AgentPoolRoleControl` / `AgentPoolMenuItems` 从全局 `agents` 池选择 ACP 或 GUI 物理 Agent；任务看板左栏提供项目角色配置弹窗与 Agent Pool 行内自检详情弹窗。
  - **异步 `/mcp` 路由**：`deferredCollaborationMCPWork(for:)` 同时覆盖单条与 **JSON-RPC Batch** 中包含 `dispatch_task` / `cancel_dispatch` / `verify_agent` 的请求，通过 `AsyncBatchRunner` 全程脱离 `serverQueue` 执行且不使用 `DispatchSemaphore`，避免子进程反连 `/mcp` 死锁。
- **协作台一键重置（`AgentCollaborationStore.resetCollaborationData` + `StageStore.resetCollaborationData`）**：
  - 异步在后台队列先调用 `headlessACPRunner.shutdownAll()` 与 `guiDispatcher.shutdownAll()` 终止全部活跃子进程与排队派发，不阻塞主线程；
  - 对非空库**强制**先生成 `VACUUM INTO` 快照（`0600` 权限），若快照生成失败直接抛出 `reset_backup_failed` 并中止重置，绝不裸删数据；
  - `NSAlert` 默认按钮为「取消」（回车不会误触发重置），「确认重置」为破坏性次按钮，并说明后续会话调用 `register_session` 会自动重建项目；重置成功 Toast 展示快照保存路径。
- **P0 本地免鉴权护栏（保持 `127.0.0.1` 零配置免 Bearer Token）**：
  - **禁止终端类自动派发**：`.terminal` 画像（Terminal / iTerm2 / Warp / Ghostty）关闭 `supportsOpenProjectDirectory`，并在 `GUIDispatcher.dispatch`（`unsupported_channel`）与 `AgentMailDispatchService.dispatchAutomated`（`.terminalAutoDispatchBlocked`）双层拦截，防止向终端窗口自动粘贴并模拟回车；`dispatch_task` 的 `auto_open_project` 默认值收紧为 `false`。
  - **禁止静默 `auto_all`**：`dispatch_task`（MCP 入口与 `prepareTaskDispatch` 存储层双层校验）拒绝 `permission_policy: "auto_all"` 并返回 `permission_policy_forbidden`，仅允许 `auto_safe` 与 `ask_human`。
  - **`command_path` 校验（`AgentCommandPathGuard`）**：在 `configure_project` 写入与 `HeadlessCommandResolver.resolve` 拉起前双重校验，要求绝对路径、无 `..`/控制字符，并拒绝直接或经符号链接指向通用 Shell / 解释器 / 高危系统工具（`sh`、`bash`、`zsh`、`python3`、`osascript`、`env`、`sudo` 等），违规返回 `invalid_command_path`。
  - **HTTP DNS 重绑定与浏览器跨站防护**：`AgentMCPServer.rejection(for:)` 在原有 `Origin`、严格回环 `Host`（`127.0.0.1[:port]` / `localhost[:port]`）与 `application/json` 校验基础上，进一步拒绝携带浏览器 Fetch Metadata（`Sec-Fetch-Site`）及非回环 `Referer` 的请求。

### 2.25 纯 ACP 执行池、多 Owner 端口溯源、角色模板、单 Agent 权限策略与三合一协作台（`PRAGMA user_version = 5 ~ 9`）

在 Phase 2 / 3 实战验证后，StageBar 将执行端架构全面收敛为**「桌面指挥端（Owner App） + 100% 纯 ACP 无头执行池（Worker Pool）」**，彻底移除了早期依赖无障碍模拟粘贴与外部 Hook 的脆弱 GUI Worker 调度代码（`GUIDispatcher.swift`、`AgentMailDispatchService.swift`、`AgentHookInstaller.swift`、`AgentSignalMonitor.swift` 等），并完成了 `user_version 5 → 9` 的五轮平滑增量升级：

- **SQLite `PRAGMA user_version` `5 → 9` 迁移链路**（均在单事务内执行，升级前自动 `VACUUM INTO` 生成 `0600` 备份快照）：
  - **`v5`**：`agents` 表新增 `command_args_json` 列，支持持久化自定义 / 桥接 ACP CLI 的完整启动参数数组。
  - **`v6`**：新增全局角色分工模板表 `role_templates`（预置默认「反重力开发 `developer` + Claude Code 审查测试 `reviewer`」模板），支持跨项目一键套用与默认模板切换。
  - **`v7`**：`projects` 表新增 `owner_bundle_id` 列，自动归档旧 `gui:*` 执行端记录并清理历史终态任务僵尸未读，将 `Agent Pool` 100% 收敛为纯 ACP CLI。
  - **`v8`**：`task_dispatches` 表新增 `execution_log` 与 `stderr_tail` 两列，按时间戳持久化无头 ACP 工具调用轨迹（含 `toolMetaByCallID` 增量标题缓存）与标准错误尾部，并在任务看板顶部渲染可展开的常驻执行诊断横幅 `TaskBoardDispatchBanner`。
  - **`v9`**：`agents` 表新增 `permission_policy` 列（空串表示跟随全局默认策略），支持在设置页或 Agent Pool 中为单个 ACP Agent 独立指定 `ask_human` / `auto_safe` / `auto_all`（`⚡ 免审批`），切换后对运行中与新建会话零重启即时生效。
- **基于 `libproc` 端口溯源的多项目多 Owner App 自动识别（`OwnerAppResolver.swift`）**：
  - 当外部桌面 AI 客户端（如 Antigravity、ZCode、Gemini、MiniMax Code）向 `127.0.0.1:18421/mcp` 发起请求时，服务端读取客户端回环源端口，通过 Darwin `proc_pidfdinfo(..., PROC_PIDFDSOCKETINFO, ...)` 与 `proc_pidpath` 确定性溯源到最外层宿主 `.app` Bundle ID（自动过滤 StageBar 自身派生的无头 ACP 子进程，辅以 MCP `clientInfo.name` 兜底），自动绑定至 `projects.owner_bundle_id`。
  - 支持多项目由不同 Owner App 并行指挥：后台 ACP 角色发回 `owner` 的邮件精准汇总到对应项目的 Owner App 图标右上角红点（并触发 `Glass` 系统提示音）；Owner 调用 `check_inbox` 拉取收件箱时自动将 `unread → read` 消除红点，彻底告别前台高频轮询定时器。
- **17 个 `/mcp` 工具与一句话编排启动**：
  - 在既有 13 个工具之上新增 4 个编排工具：`start_project_roles`（按项目配置拉起/复用 ACP 角色会话，支持指定模型与首轮提示词）、`list_agent_models`（实时探测 ACP Agent 支持的模型清单与默认模型）、`manage_role_templates`（全局角色分工模板增删改查与默认设置）、`start_stagebar_mode`（配合 MCP Prompt `stagebar_owner_mode`，一句话返回 Owner 编排规范、当前项目态势与默认角色模板）。
  - `dispatch_task` 默认 `timeout_seconds = 0`（不设固定墙钟硬杀，依靠流式心跳与滑动无活性看门狗守护）；无头会话空闲保活延长至 30 分钟（`1800s`），并在单轮结束且任务已流转至下一个依赖齐备的 ACP 角色时由 `nextAutoHandoffRole` 在后台自动接力唤醒下一棒。
- **精细化 `auto_safe` 权限护栏（`HeadlessPermissionEvaluator`）**：
  - 在严格校验工作区 symlink 边界的基础上，放行 `/tmp` 与 `$TMPDIR` 安全临时目录读写及标准 `.app/Contents/MacOS/` 二进制调用（支撑无头 Chrome CDP 自动化回归测试）；
  - `stripCatFileHeredocPayloads` 对闭合、无管道的 `cat > <target> <<'EOF' ... EOF` 写文件命令仅校验头部目标路径与 `EOF` 之后的拼接命令，剥离脚本字面量正文，避免 JS/Python 注释中的 `//` 被误判为越界根路径。
- **统一三合一协作台窗口与运行态精简侧边栏**：
  - 原独立 ACP 窗口合并进统一的「AI 协作台」单窗口（`任务看板` / `ACP 会话` / `协作信箱` 三胶囊居中毛玻璃顶栏），窗口自动贴合 `remainingWorkspaceRect()` 并随停靠栏伸缩；遇到待审批会话（`Ping` 提示音 + 橙色徽章）点击即可自动跳转定位。
  - 停靠栏 `ACP 工作台` 子项仅展示运行中、待审批或异常的活跃会话（空闲自动隐藏）：`232px` 列表态展示项目名 + 角色胶囊 + 状态与内存；`58px` 精简态采用非惰性 `VStack` 与独立模式视图 ID 渲染紧凑卡片与角色短角标（`DEV` / `REV` / `QA` / `!`）。

---

## 3. 构建、打包与 CI/CD 流水线

- **`build_app.sh`**：直接使用 `swiftc -O -parse-as-library -target arm64-apple-macosx14.0` 编译（显式指定 `CLANG_MODULE_CACHE_PATH=/tmp/stagebar-module-cache` 绕开沙盒缓存问题），复制 `assets/AppIcon.icns` 和 `assets/MenuBarIcon.png`，生成 `Info.plist`，最后签名并 `codesign --verify --deep --strict` 校验。源文件只从 `Sources/StageBar/*.swift` 与 `Sources/StageBar/Views/*.swift` 两层目录通配收集；v0.8.0 起额外链接 `ServiceManagement`（开机自启），切换过场动画另需 `ScreenCaptureKit`，应用内更新另需 `CryptoKit`（三者在 `Package.swift` 的 `linkerSettings` 中同步声明）。
- **签名身份选择**（`build_app.sh`）：优先级 `STAGEBAR_SIGN_IDENTITY` 环境变量 > 钥匙串里可用的「StageBar Dev Signer」> Ad-hoc（`-`）。自动探测用 `security find-identity -v -p codesigning`，只认「已信任且可用于代码签名」的身份；显式指定的身份不可用时**直接失败**，不会悄悄退回 Ad-hoc（否则 Release 的签名身份会悄悄变化，用户更新后权限全部丢失）；走 Ad-hoc 时打印提示。
- **固定自签名证书**（`scripts/setup_signing_cert.sh`）：`openssl` 生成 10 年期 RSA-2048 自签名证书（`CN=StageBar Dev Signer`，`extendedKeyUsage = codeSigning`），导出临时 `.p12` 导入登录钥匙串，`security add-trusted-cert -p codeSign` 信任用于代码签名（未成功时打印「钥匙串访问 → 始终信任」的手动步骤），退出时删除临时目录。本地实测的要点：macOS 自带 bash 3.2 会把紧跟在 `$VAR` 后面的中文字符首字节吞进变量名，脚本里一律写 `${VAR}`；`.p12` 必须用传统算法 `PBE-SHA1-3DES` + `sha1` 摘要导出，OpenSSL 3 的默认参数和 AES 变体都会被 `security import` 报 `MAC verification failed`；未信任的自签名证书在 `find-identity -v` 里不可见、`codesign` 报 `no identity found`，所以「信任」这一步不能省。证书已存在时不改动任何东西，`--force` 才重新生成（旧证书签名的安装需重新授权一次）。设置 `SIGN_P12_OUT` 时，`.p12` 的密码同时写入 `<该路径>.password`（权限 600）并在全部输出的**最末尾**单独成块打印——`.p12` 生成后无法改密码，密码丢失只能 `--force` 重新生成证书（所有已安装用户都要重新授权），所以必须保存。私钥只存在于钥匙串和可选的 `SIGN_P12_OUT` / `.password` 文件里，`*.p12 / *.pfx / *.pem / *.key / *.keychain-db / *.password` 已被 `.gitignore` 忽略，**严禁提交**。CI 侧的配置、发版步骤与排障见 `AGENTS.md` 第 2 节（`v0.8.0` 的发布即按该流程实测走通：CI 在 `macos-15` Runner 上导入 `.p12`、写入系统级信任、以 `StageBar Dev Signer` 签名，产物经本地下载核对）。
- **`package_release.sh`**：使用 `ditto` 生成 `.zip`、使用 `hdiutil create -format UDZO` 生成带 `/Applications` 快捷方式的 `.dmg`，并输出 `SHA256SUMS.txt`（`shasum -a 256` 格式，DMG 在前 ZIP 在后）。应用内更新按 `StageBar-<tag>-macos-arm64.zip` 这个资产名取包并核对同一 Release 里的 `SHA256SUMS.txt`，产物命名不可更改。
- **`install.sh`**：面向终端用户的一键安装脚本，拉取最新 GitHub Release、核验 SHA-256、复制到 `/Applications/StageBar.app`、清理 `com.apple.quarantine` 隔离属性并启动。
- **`.github/workflows/release.yml`**：推送 `v*` tag 或手动 `workflow_dispatch` 时在 `macos-15` Runner 上自动执行编译、签名校验、打包并发布到 GitHub Releases。「Prepare code-signing identity」步骤读取 Secrets：配置了 `SIGN_CERT_BASE64`（`base64 -i <.p12> | pbcopy`）与 `SIGN_CERT_PASSWORD` 时，解码 `.p12` 导入 `RUNNER_TEMP` 下的临时钥匙串，`set-key-partition-list` 允许 `codesign` 取用私钥，`security find-certificate -p` 导出证书后 `sudo security add-trusted-cert -d -p codeSign` 写入系统级信任（随 Runner 虚拟机销毁），再把身份名（Secret `SIGN_IDENTITY`，默认 `StageBar Dev Signer`）经 `STAGEBAR_SIGN_IDENTITY` 交给 `build_app.sh`；**未配置这些 Secret 时直接跳过并退回 Ad-hoc 签名，工作流不会失败**。清理步骤带 `if: always()`，在签名准备中途失败时也会删除临时钥匙串、恢复钥匙串搜索列表并清掉 `.p12`（所以 `keychain=` 输出在一创建钥匙串时就写入）。
