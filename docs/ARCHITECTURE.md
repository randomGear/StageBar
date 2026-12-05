# StageBar 技术架构文档

> 对应基线版本：`v0.8.0`（`arm64-apple-macosx14.0`，零第三方依赖）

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
- **`remainingWorkspaceRect(on:)`**：基于当前屏幕 `visibleFrame` 减去 StageBar 停靠条占据的边缘与安全边距，产出外部 App 与内置 `acpWorkspaceWindow` 应该贴合的目标矩形（AppKit 左下角坐标系，传给 AX 时再转换为左上角主屏坐标系）。
- **零裁切悬浮气泡**：`FloatingTooltipController` 使用独立 `.popUpMenu` 层级、无边框、`ignoresMouseEvents = true` 的 `NSPanel`，按 `NSEvent.mouseLocation` 与屏幕边界自动夹紧定位，解决 `.nonactivatingPanel` 下 SwiftUI `.help()` 失效及窄栏内文字被裁切的问题。
- **「全桌面运行中」抽屉**：独立的 `RunningAppsDrawerPanel`（见 §2.11），按停靠方向贴着停靠栏展开并夹紧在 `visibleFrame` 内。

### 2.2 应用切换、窗口贴合与 Space 探测（`WindowController.swift`）

- **可靠切换策略**：
  1. 在 `NSRunningApplication.runningApplications(withBundleIdentifier:)` 中优先选择 `activationPolicy == .regular` 的主进程（避免误激活 Helper 进程）。
  2. 无论应用是否已在运行，均通过 `NSWorkspace.shared.openApplication(at:configuration:)`（`activates = true`）唤起，兼容 macOS 14+ Cooperative Activation 并能自动重建被关闭主窗口的应用（微信、Finder、Chrome、备忘录等）。
  3. 同步通过 `AXUIElement` 取消最小化（`AXMinimized = false`）并 `AXRaise`。
  4. 可选回调 `onActivated: (() -> Void)?`：目标应用激活后**至多调用一次**，供切换过场遮罩退场（§2.12）。开启「自动避让」且已授权辅助功能时排在首次窗口贴合之后，否则在 `openApplication` 回调里立即调用；原有的调用点不传该参数，行为不变。
- **同桌面窗口贴合（需辅助功能权限）**：
  - 若目标窗口处于原生全屏（`AXFullScreen == true`），先设 `AXFullScreen = false` 并稍作等待后再调整尺寸。
  - 严格按 **`AXSize → AXPosition → AXSize → AXPosition`** 顺序设置，防止 WindowServer 先夹紧满屏宽窗口的位置导致左侧被遮挡。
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

- **`⌘,` 偏好设置窗口**（`Views/SettingsView.swift`）：独立的 `NSWindow`（`.titled, .closable`，`isReleasedWhenClosed = false`，居中打开，`collectionBehavior = [.moveToActiveSpace]`，与添加应用窗口一致，在其它桌面被呼出时会移到当前桌面），分为 4 个 Tab，均使用原生 `Form` + `.formStyle(.grouped)`：
  - **通用**：开机自动启动、外观模式、菜单栏显示样式、当前版本与检查更新；
  - **快捷键**：全局切换修饰键、呼出 / 隐藏快捷键开关、冲突说明；
  - **工作区**：停靠位置、自动避让剩余工作区、单页专注模式、辅助功能权限实时状态；「全桌面运行中」分组的入口显示开关与「清空已忽略应用」；「切换过场动画」分组（§2.12）。窗口高度固定为 520pt，内容超出时 `Form` 自行滚动；
  - **ACP 代理**：已扫描到的 CLI 与协议版本、重新扫描、默认项目目录。
- **入口**：主菜单「偏好设置… ⌘,」、菜单栏右键菜单「偏好设置…」、停靠栏的齿轮按钮（弹出面板为底部的「偏好设置…」）。
- **主菜单**：`LSUIElement` 应用没有默认主菜单，`AppDelegate.setupMainMenu()` 补了一份最小菜单（应用菜单 / 编辑 / 窗口）。它同时提供「偏好设置… ⌘,」「退出 ⌘Q」，并让文本输入框获得标准的 ⌘C / ⌘V / ⌘X / ⌘A / 撤销重做（AppKit 的编辑快捷键经由主菜单派发）。
- **开机自启**：`LoginItemController`（`Models.swift`）封装 `SMAppService.mainApp`：
  - `status` 映射为 `enabled / disabled / requiresApproval / unavailable`；
  - `setEnabled(_:)` 调用 `register()` / `unregister()`，在后台队列执行，并把系统拒绝的原因翻译成可读文案（例如未放入 `/Applications`：`isInstalledInApplications` 为 false 时直接给出明确提示）；
  - `requiresApproval` 状态提供 `SMAppService.openSystemSettingsLoginItems()` 跳转。

### 2.5 全局快捷键方案（`HotKeyManager.swift`）

- `HotKeyModifierScheme`（`option` / `control` / `commandShift` / `disabled`）持久化于 `StageBar.hotKeyScheme.v1`；数字键 `1~9` 与 `` ` `` 固定不变，只换修饰键。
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
- **内置探测表**：`claude-code-acp`、`opencode acp`、`gemini --acp`、`codex-acp`、`goose acp`、`kimi acp`。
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
- **自动检查节流**：启动 5 秒后静默检查，时间戳写入 `StageBar.lastUpdateCheck.v1`，24 小时内不重复；无论成败都记时间戳，离线时不会每次启动都重试。
- **失败策略**：自动检查失败回到 `.idle`（静默）；手动检查失败进入 `.failed` 并展示可读原因（含 GitHub 未鉴权接口限流的 403 / 429）。
- **产物解析**：`UpdateInfo` 除版本与发布页外，还带 `zipDownloadURL`（资产名 `StageBar-<tag>-macos-arm64.zip`，与 `package_release.sh` 约定一致）、`checksumsURL`（`SHA256SUMS.txt`）与 `releaseNotes`（Release 正文）；`canAutoUpdate` 即 `zipDownloadURL != nil`，Release 没有 ZIP 时界面退回「前往下载」手动安装。
- **状态机**：`UpdateCheckState = idle / checking / upToDate / available / downloading(info:, progress:) / verifying / installing / failed`。`onStateChanged` **只在「阶段」变化时回调**（`UpdateCheckPhase`），下载进度每 100ms 一变但不触发，所以菜单栏 `NSMenu` 不会被高频重建。更新进行中 `check()` 直接返回，不会被新的检查打断。
- **入口**：`onStateChanged` 回调刷新菜单栏右键菜单，条目由 `UpdateChecker.updateMenuItems(for:failedUpdate:actions:)` 统一生成——有 ZIP 时是「立即更新到 vX…」（唤出偏好设置并开始下载）+「前往下载」+「复制一键升级命令」，更新进行中是可点击的状态项（点开偏好设置看进度），应用内更新失败后是「更新未完成… 查看详情…」；仅仅手动检查失败不打扰菜单。偏好设置「通用 › 版本」的主按钮、进度条、「取消」「重试」见 `Views/UpdateControls.swift`。

### 2.10 状态持久化（`Models.swift` 中的 `AppStorage`）

所有本地配置均存储在 `UserDefaults.standard`（域 `com.stagebar.app`），当前使用的键名如下：

| Key | 类型 / 默认值 | 说明 |
| :--- | :--- | :--- |
| `StageBar.managedApps.v1` | JSON `[ManagedApp]` | 受管原生应用列表（首次为空时默认取最多 6 个当前运行中的 `.regular` 应用） |
| `StageBar.focusMode.v2` | `Bool`（默认 `false`） | 单页专注模式（切应用时自动隐藏其它受管应用） |
| `StageBar.sameSpaceMode.v1` | `Bool`（默认 `true`） | 自动避让贴合剩余工作区 & 退出原生全屏 |
| `StageBar.sortMode.v1` | `String`（默认 `默认`） | 排序方式：`默认` / `内存` / `CPU` / `时长` |
| `StageBar.menuBarDisplayMode.v1` | `String`（默认 `iconAndFullStats`） | 菜单栏显示档位：`iconAndFullStats` / `iconAndMemory` / `iconOnly`。**首次读取时迁移旧键 `StageBar.showMenuBarStats.v1`**（旧值 `false` → `iconOnly`），迁移后旧键不再使用 |
| `StageBar.appearanceMode.v1` | `String`（默认 `system`） | 外观模式：`system` / `light` / `dark` |
| `StageBar.hotKeyScheme.v1` | `String`（默认 `option`） | 全局快捷键修饰键方案：`option` / `control` / `commandShift` / `disabled` |
| `StageBar.toggleHotKeyEnabled.v1` | `Bool`（默认 `true`） | 是否启用「呼出 / 隐藏停靠栏」快捷键（数字键 + `` ` ``） |
| `StageBar.acpDefaultDirectory.v1` | `String`（默认空） | 新建 ACP 会话的默认工作目录；为空时回落到 `StageStore.resolvedACPWorkingDirectory` |
| `StageBar.dockPosition.v1` | `String`（默认 `左侧`） | 停靠形态：`左侧` / `右侧` / `顶部` / `底部` / `弹出` |
| `StageBar.compactEdge.v2` | `Bool`（默认 `true`） | 边缘停靠栏是否处于精简纯图标模式 |
| `StageBar.acpExpanded.v1` | `Bool`（默认 `false`） | 侧边栏 ACP Hub 是否展开子 Agent 列表 |
| `StageBar.dailyUsage.v1` | JSON `DailyUsageRecord` | 当日各 App 前台活跃秒数（按 `yyyy-MM-dd` 跨天自动清零） |
| `StageBar.lastUpdateCheck.v1` | `Date` | 上次自动更新检查的时间戳（非用户设置，仅用于 24 小时节流） |
| `StageBar.ignoredRunningApps.v1` | JSON `[String]`（默认空） | 「全桌面运行中」里被忽略的 bundleID（按字典序保存），这些应用不再出现在抽屉与入口角标中 |
| `StageBar.showRunningDrawerEntry.v1` | `Bool`（默认 `true`） | 是否在边缘停靠栏上显示「全桌面运行中」折叠入口（关闭时同时收起已展开的抽屉） |
| `StageBar.switchTransitionStyle.v1` | `String`（默认 `frostedPulse`） | 切换应用的过场动画：`none` / `frostedPulse` / `snapshotCrossfade` |
| `StageBar.transitionShowAppIcon.v1` | `Bool`（默认 `true`） | 轻量毛玻璃过场是否居中显示目标应用图标 |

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

- **三档**：`SwitchTransitionStyle`（`none` 极速瞬切 / `frostedPulse` 轻量毛玻璃 / `snapshotCrossfade` 截屏交叉淡出），持久化于 `StageBar.switchTransitionStyle.v1`，默认 `frostedPulse`；「过渡时显示目标应用图标」是独立开关。
- **衔接**：`StageStore.selectApp(_:)` 把 `SwitchTransitionRequest`（目标应用、Space 状态、是否前台、风格、图标开关）交给 `onSwitchTransition`，`AppDelegate` 转给常驻的 `transitionController.perform(_:switching:)`。`switching` 闭包负责真正调用 `WindowController.switchTo(…, onActivated:)`，控制器保证它**恰好执行一次**（跳过时立即执行，否则在遮罩就位后执行）。
- **跳过规则**：风格为 `none`；目标已是前台应用且不在原生全屏（画面本来不会变化）；目标在其它桌面（系统会播放滑屏动画，遮罩只会碍事）。
- **遮罩面板**：常驻复用的无边框 `NSPanel`（`.nonactivatingPanel`、`isOpaque = false`、`backgroundColor = .clear`、`hasShadow = false`、`ignoresMouseEvents = true`、`.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle`），每次都重新贴合 `remainingWorkspaceRect()`，外观跟随 `applyAppearance()`。显示时 `level = .floating`；`hudPanel` 可见则 `order(.below, relativeTo: hudPanel.windowNumber)`，**绝不盖住停靠栏**。
- **毛玻璃 `frostedPulse`**：`NSVisualEffectView`（深色 `.hudWindow` / 浅色 `.menu`，随 `effectiveAppearance` 切换，圆角 12pt）+ 可选的 52×52 目标图标；0.05s 淡入到 `alphaValue = 0.55`，`switchTo` 的 `onActivated` 到达（或最晚 0.09s）后 0.14s easeOut 淡出并 `orderOut`。
- **截屏交叉淡出 `snapshotCrossfade`**：两种情况自动降级为 `frostedPulse`，不弹系统授权框——未授权屏幕录制；或工作区上露着本应用自己的普通层级窗口（典型是从 ACP 工作台切到原生应用：这些窗口会被从截图里排除，快照里只剩背后的桌面，画面会跳变）。判定是纯函数 `canUseSnapshot(style:isGranted:isWorkspaceCoveredByOwnWindow:)`，「露着」由 `AppDelegate` 提供：StageBar 处于激活状态且存在低于 `.floating` 层级的可见窗口——切走后 StageBar 失活、窗口被目标应用盖住，之后的切换照常可以截屏。已授权时用 ScreenCaptureKit 截取当前显示器上工作区矩形内的画面——`SCContentFilter(display:excludingApplications:exceptingWindows:)` 排除 StageBar 自己的全部窗口（按应用排除，之后新建的窗口也不会被截进来），`SCScreenshotManager.captureImage`，`showsCursor = false`——全铺显示在 `NSImageView` 上（`alphaValue = 1`，此时画面与屏幕一致），再执行切换；`onActivated` 到达后 0.18s 淡出至 0（可叠加朝远离停靠栏方向 10pt 的位移），结束即 `orderOut` 并清空 `image`。截屏超过 80ms 或失败则直接放行切换。不使用已废弃的 `CGWindowListCreateImage`。
- **截屏坐标**：`SCStreamConfiguration.sourceRect` 是显示器左上角原点、单位为点：`x = rect.minX − screen.frame.minX`，`y = screen.frame.maxY − rect.maxY`；输出宽高 = 矩形宽高 × `backingScaleFactor`，`captureResolution = .best`。
- **`SCShareableContent` 缓存**：它比截图本身慢得多，首次获取常超出 80ms 预算，所以缓存复用、超过 5 秒在后台换新；以下三种情况在后台预热——启动 2 秒后（仅当风格为 `snapshotCrossfade`）、用户切到该风格、`hasScreenCapturePermission` 由 false 变为 true 且当前风格为 `snapshotCrossfade`（刚在系统设置里授权）。预热与截图都只在 `CGPreflightScreenCaptureAccess()` 为真时进行。`CGRequestScreenCaptureAccess()` 与打开系统设置只由设置页按钮触发（`StageStore.requestScreenCapturePermission()`），**严禁在应用启动时调用**。
- **防抖与保底**：每次 `perform` 递增 `generation`，新的切换立即中断上一次（取消挂起的 `DispatchWorkItem`、撤掉遮罩）；所有延迟回调都先核对 `generation`。无论卡在哪一步（截屏不返回、`openApplication` 回调不来、动画被打断），0.45s 的保底 `DispatchWorkItem` 都会把切换发出去并 `orderOut`、释放图像，绝不卡屏。
- **减弱动态效果**：`NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` 为真时取消位移与淡入，淡出缩短为 0.08s 纯透明度。
- **内置 ACP 工作台**：`openACPWorkspaceWindow()` / `hideACPWorkspaceWindow()` 用 `NSAnimationContext` 做 0.14s 淡入 / 淡出（减弱动态效果时不做），用递增的代次作废过期的完成回调，淡出途中重新打开不会把窗口藏掉。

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

---

## 3. 构建、打包与 CI/CD 流水线

- **`build_app.sh`**：直接使用 `swiftc -O -parse-as-library -target arm64-apple-macosx14.0` 编译（显式指定 `CLANG_MODULE_CACHE_PATH=/tmp/stagebar-module-cache` 绕开沙盒缓存问题），复制 `assets/AppIcon.icns` 和 `assets/MenuBarIcon.png`，生成 `Info.plist`，最后签名并 `codesign --verify --deep --strict` 校验。源文件只从 `Sources/StageBar/*.swift` 与 `Sources/StageBar/Views/*.swift` 两层目录通配收集；v0.8.0 起额外链接 `ServiceManagement`（开机自启），切换过场动画另需 `ScreenCaptureKit`，应用内更新另需 `CryptoKit`（三者在 `Package.swift` 的 `linkerSettings` 中同步声明）。
- **签名身份选择**（`build_app.sh`）：优先级 `STAGEBAR_SIGN_IDENTITY` 环境变量 > 钥匙串里可用的「StageBar Dev Signer」> Ad-hoc（`-`）。自动探测用 `security find-identity -v -p codesigning`，只认「已信任且可用于代码签名」的身份；显式指定的身份不可用时**直接失败**，不会悄悄退回 Ad-hoc（否则 Release 的签名身份会悄悄变化，用户更新后权限全部丢失）；走 Ad-hoc 时打印提示。
- **固定自签名证书**（`scripts/setup_signing_cert.sh`）：`openssl` 生成 10 年期 RSA-2048 自签名证书（`CN=StageBar Dev Signer`，`extendedKeyUsage = codeSigning`），导出临时 `.p12` 导入登录钥匙串，`security add-trusted-cert -p codeSign` 信任用于代码签名（未成功时打印「钥匙串访问 → 始终信任」的手动步骤），退出时删除临时目录。本地实测的要点：macOS 自带 bash 3.2 会把紧跟在 `$VAR` 后面的中文字符首字节吞进变量名，脚本里一律写 `${VAR}`；`.p12` 必须用传统算法 `PBE-SHA1-3DES` + `sha1` 摘要导出，OpenSSL 3 的默认参数和 AES 变体都会被 `security import` 报 `MAC verification failed`；未信任的自签名证书在 `find-identity -v` 里不可见、`codesign` 报 `no identity found`，所以「信任」这一步不能省。证书已存在时不改动任何东西，`--force` 才重新生成（旧证书签名的安装需重新授权一次）。设置 `SIGN_P12_OUT` 时，`.p12` 的密码同时写入 `<该路径>.password`（权限 600）并在全部输出的**最末尾**单独成块打印——`.p12` 生成后无法改密码，密码丢失只能 `--force` 重新生成证书（所有已安装用户都要重新授权），所以必须保存。私钥只存在于钥匙串和可选的 `SIGN_P12_OUT` / `.password` 文件里，`*.p12 / *.pfx / *.pem / *.key / *.keychain-db / *.password` 已被 `.gitignore` 忽略，**严禁提交**。CI 侧的配置、发版步骤与排障见 `AGENTS.md` 第 2 节（`v0.8.0` 的发布即按该流程实测走通：CI 在 `macos-15` Runner 上导入 `.p12`、写入系统级信任、以 `StageBar Dev Signer` 签名，产物经本地下载核对）。
- **`package_release.sh`**：使用 `ditto` 生成 `.zip`、使用 `hdiutil create -format UDZO` 生成带 `/Applications` 快捷方式的 `.dmg`，并输出 `SHA256SUMS.txt`（`shasum -a 256` 格式，DMG 在前 ZIP 在后）。应用内更新按 `StageBar-<tag>-macos-arm64.zip` 这个资产名取包并核对同一 Release 里的 `SHA256SUMS.txt`，产物命名不可更改。
- **`install.sh`**：面向终端用户的一键安装脚本，拉取最新 GitHub Release、核验 SHA-256、复制到 `/Applications/StageBar.app`、清理 `com.apple.quarantine` 隔离属性并启动。
- **`.github/workflows/release.yml`**：推送 `v*` tag 或手动 `workflow_dispatch` 时在 `macos-15` Runner 上自动执行编译、签名校验、打包并发布到 GitHub Releases。「Prepare code-signing identity」步骤读取 Secrets：配置了 `SIGN_CERT_BASE64`（`base64 -i <.p12> | pbcopy`）与 `SIGN_CERT_PASSWORD` 时，解码 `.p12` 导入 `RUNNER_TEMP` 下的临时钥匙串，`set-key-partition-list` 允许 `codesign` 取用私钥，`security find-certificate -p` 导出证书后 `sudo security add-trusted-cert -d -p codeSign` 写入系统级信任（随 Runner 虚拟机销毁），再把身份名（Secret `SIGN_IDENTITY`，默认 `StageBar Dev Signer`）经 `STAGEBAR_SIGN_IDENTITY` 交给 `build_app.sh`；**未配置这些 Secret 时直接跳过并退回 Ad-hoc 签名，工作流不会失败**。清理步骤带 `if: always()`，在签名准备中途失败时也会删除临时钥匙串、恢复钥匙串搜索列表并清掉 `.p12`（所以 `keychain=` 输出在一创建钥匙串时就写入）。
