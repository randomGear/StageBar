# StageBar 开发路线图与任务清单（v0.8.0+）

> **当前基线**：`v0.10.0`（Build `18`，SQLite `PRAGMA user_version = 9`：在 `v0.9.0` 的 GUI 切换与糯米小人交互基础上，完整落地了**多 Agent 协作工作台与本地 17 工具 MCP 总线**、**执行驱动 DAG 任务看板**、**纯 ACP 无头多会话执行池与后台自动接力**、**多项目多 Owner App 端口溯源未读红点与提示音**、**全局角色分工模板与 `start_stagebar_mode`**、**单 Agent 独立权限策略**、**方向键松开即切**、**通用页五幕微缩动画导览剧场**，以及 **`/desktop-mcp` 只读桌面感知底座**）  
> **当前策略**：**先开源打磨口碑**，持续打磨多 Agent 研发闭环与高频 GUI 窗口切换手感，视社区反馈推进后续 P1/P2 与公证分发。

---

## Milestone 1：v0.8.0 — 开源公测就绪版（P0 必做）

本里程碑目标：修补 Apple PM 代码审计中暴露的全部 3 项 P0 体验硬伤，让 StageBar 在浅色/深色 macOS、MacBook 电池续航与日常开机常驻场景下都达到“原生大厂级”体验。

> **发版状态（2026-12-05）**：`v0.8.0`（Build 15）打包发布。除下列 P0-1 ~ P0-3 外，还一并包含原属 Milestone 2 的 **P1-0「全桌面运行中」抽屉**（提前实现），以及路线图之外新增的 **受管应用拖拽排序**、**应用切换过场动画**、**固定自签名证书 + 应用内自动更新**（见 `docs/ARCHITECTURE.md` §2.12–2.14）。Release 默认经 CI 用固定证书签名（未配置 Secret 时退回 ad-hoc）。**这些项目的真机验收尚未完成**，清单见 `AGENTS.md` 第 5 节。

### P0-1：浅色 / 深色模式与系统强调色完整适配

> **状态（2026-12-05）：已完成（代码就绪，已随 `v0.8.0` 发布）**
> - `SidebarView.swift` + `ACPWorkspaceView.swift` 中的 58 处硬编码 `Color.white` / `Color.black` 已全部清零；新增 `Views/Theme.swift` 收口语义色（`accentFill` / `onAccent` / `status*` / `contrastInk` / `shadowInk`），规则见 `docs/ARCHITECTURE.md` §2.3。
> - 仍保留的固定色：`StageBarBrandMark` 的品牌蓝（按要求不改）；ACP 状态圆点（`thinking` 蓝、`connecting` 黄）与「未验证」徽标（蓝）属于类别状态色，不跟随强调色；未运行应用的灰色（`Color.gray.opacity(0.45)`）在浅 / 深色下均可读。
> - 超出原计划的改动：停靠栏材质在浅色外观下由 `.hudWindow` 改为 `.menu`（原材质浅色变体是中灰，对比度不足）；悬浮气泡改用 `.popover` 材质。
> - **验证方式**：离屏渲染对比 + WCAG 对比度测量（浅色状态文字由 ~1.2:1 提升到可读）。**真机上的半透明效果尚未由人工目视确认。**

- **问题现状**：`SidebarView.swift`、`ACPWorkspaceView.swift` 及 `FloatingTooltipBubbleView` 中存在约 **58 处硬编码的 `Color.white` / `Color.black` 及硬编码 `Color.blue`**。在 macOS 浅色模式（Light Mode）下卡片、边框、悬浮气泡和文字对比度会失效。
- **涉及文件**：
  - `Sources/StageBar/Models.swift`
  - `Sources/StageBar/StageStore.swift`
  - `Sources/StageBar/StageBarApp.swift`
  - `Sources/StageBar/Views/SidebarView.swift`
  - `Sources/StageBar/Views/ACPWorkspaceView.swift`
- **实现要求**：
  1. 在 `Models.swift` 新增 `enum AppAppearanceMode: String, CaseIterable, Codable`（`system` 跟随系统 / `light` 浅色 / `dark` 深色），默认 `.system`，持久化键 `StageBar.appearanceMode.v1`。
  2. 在 `StageBarApp.swift` 中根据 `appearanceMode` 同步设置 `HUDPanel`、`popoverPanel`、`acpWorkspaceWindow`、`FloatingTooltipController.panel` 以及 `SettingsWindow` 的 `appearance`（`.system` 设为 `nil`，`.light` 设为 `NSAppearance(named: .aqua)`，`.dark` 设为 `NSAppearance(named: .darkAqua)`）。
  3. 系统排查并替换硬编码颜色：
     - 卡片/容器填充：`Color.white.opacity(...)` → `Color.primary.opacity(...)` 或 `Color(nsColor: .controlBackgroundColor).opacity(...)`
     - 分割线/描边：`Color.white.opacity(0.08~0.16)` → `Color(nsColor: .separatorColor)` 或 `Color.primary.opacity(0.10~0.14)`
     - 选中/主交互高亮：硬编码 `Color.blue` → `Color.accentColor`（保留明确的状态语义色：绿=运行中、橙=待审批/异屏、红=错误/危险操作）
     - `FloatingTooltipBubbleView`：改用自适应系统材质（`NSVisualEffectView(.popover)` 或 `.regularMaterial`）+ `Color.primary` / `Color.secondary` 文字，不再写死黑底白字。
     - 保留 `StageBarBrandMark` 里的品牌蓝底白字小人图标本身配色不变。
- **验收标准**：
  - 在 macOS 系统设置切换「浅色 / 深色 / 自动」及不同系统强调色（蓝/紫/粉/石墨）时，四向停靠栏（紧凑 & 展开）、菜单栏弹窗、悬浮气泡、ACP 工作台（含权限审批卡、工具卡片）均清晰可读、无隐身边框或白底白字。
  - `grep -n "Color\.white\|Color\.black" Sources/StageBar/Views/*.swift` 除明确需要高对比前景（如纯色主按钮上的白色文字）外全部清零。

---

### P0-2：标准偏好设置窗口（`⌘,`）+ 开机自启 + 快捷键自定义 + 刘海屏菜单栏档位

> **状态（2026-12-05）：已完成（代码就绪，已随 `v0.8.0` 发布）**
> - 新增 `Views/SettingsView.swift`（通用 / 快捷键 / 工作区 / ACP 代理 4 个 Tab）、`LoginItemController`（`SMAppService.mainApp`）、`MenuBarDisplayMode`（含旧键 `StageBar.showMenuBarStats.v1` 迁移）、`HotKeyModifierScheme`；`build_app.sh` 与 `Package.swift` 已链接 `ServiceManagement`。架构说明见 `docs/ARCHITECTURE.md` §2.4–2.5。
> - 为让 `⌘,` / `⌘Q` 与文本框的 ⌘C ⌘V ⌘X ⌘A 撤销重做生效，`AppDelegate` 额外补了一份最小主菜单（`LSUIElement` 应用默认没有主菜单），并新增停靠栏齿轮按钮作为设置入口。
> - **已知局限**：macOS 允许不同进程注册相同的全局快捷键且不报错，因此与其它应用撞车**无法检测**；设置页「冲突说明」如实告知，仅系统真正拒绝注册时才列出失败项。
> - **未由人工在真机确认**：`SMAppService` 在 ad-hoc 签名构建上的登记结果（代码已对拒绝情形准备了回滚与文案）、`⌘,` / `⌘W` 与编辑快捷键的实际按键行为。

- **问题现状**：缺少 `⌘,` 设置页；没有开机自启；`⌥1`~`⌥9` 与 `⌥\`` 写死在 `HotKeyManager.swift` 中易与终端/IDE 冲突；MacBook 刘海屏下菜单栏文字易被遮挡。
- **涉及文件**：
  - 新增 `Sources/StageBar/Views/SettingsView.swift`
  - `Sources/StageBar/Models.swift`
  - `Sources/StageBar/HotKeyManager.swift`
  - `Sources/StageBar/StageStore.swift`
  - `Sources/StageBar/StageBarApp.swift`
  - `build_app.sh` & `Package.swift`（需链接 `-framework ServiceManagement`）
- **实现要求**：
  1. **开机自启**：使用 `ServiceManagement.SMAppService.mainApp` 封装读写状态（`status == .enabled`，调用 `register()` / `unregister()`），异常时优雅提示（例如未放入 `/Applications` 或 ad-hoc 签名被系统拒绝时展示清晰文案）。
  2. **菜单栏显示档位**：在 `Models.swift` 新增 `MenuBarDisplayMode`（`iconAndFullStats` 图标+内存CPU、`iconAndMemory` 图标+内存、`iconOnly` 仅小人图标），兼容旧 `showMenuBarStats` 持久化键平滑迁移。
  3. **全局快捷键自定义**：
     - 在 `HotKeyManager.swift` 支持可配置修饰键方案：`option`（默认 `⌥`）、`control`（`⌃`）、`commandShift`（`⌘⇧`）、`disabled`（关闭全局快捷键），并在变更时动态注销并重新注册 Carbon HotKeys；
     - 侧边栏上的快捷键徽标（`⌥1` / `⌃1` / `⌘⇧1` / 隐藏）随设置动态渲染。
  4. **标准 `⌘,` 设置窗口（`SettingsView.swift`）**：
     - 独立 `NSWindow`（居中打开、关闭不退出应用、支持 `⌘,` 快捷键与菜单栏右键菜单「偏好设置…」入口，以及停靠栏底部/菜单入口）。
     - 分 3~4 个简洁 Tab（遵循 macOS 原生 `Form` + `.formStyle(.grouped)` 风格）：
       - **通用**：开机自动启动、外观模式（跟随系统/浅色/深色）、菜单栏显示样式、当前版本号与检查更新按钮；
       - **快捷键**：全局切换修饰键选择、呼出/隐藏面板快捷键开关、冲突说明；
       - **工作区**：默认停靠位置、自动避让剩余工作区、单页专注模式、辅助功能权限实时状态与一键跳转系统设置；
       - **ACP 代理**：展示已扫描到的 ACP CLI 路径与协议版本、重新扫描按钮、默认项目目录配置。
- **验收标准**：
  - 按 `⌘,` 或从菜单栏右键点击「偏好设置…」可正常弹出并切换全部设置，重启应用后所有设置持久化生效。
  - 切换快捷键修饰键（如改为 `⌃` 或关闭）后，旧快捷键立即失效、新快捷键立即生效且侧边栏徽标同步更新。
  - `build_app.sh` 正常链接 `ServiceManagement`，编译 0 警告。

---

### P0-3：锁屏 / 休眠节能降频 & 轻量版本更新检查

> **状态（2026-12-05）：已完成（代码就绪，已随 `v0.8.0` 发布）**
> - 轮询节拍收口为 `StageStore.MonitorCadence`：`active` 2s（tolerance 0.4）→ `reduced` 10s（tolerance 2.0，停靠栏隐藏且菜单栏为「仅图标」）→ `paused`（熄屏或锁屏）；暂停前落盘今日时长，恢复时重置计时起点并立即刷新。详见 `docs/ARCHITECTURE.md` §2.6。
> - 新增 `UpdateChecker.swift`：启动 5 秒后静默检查 GitHub `releases/latest`，24 小时节流，semver 比较，失败时自动检查静默 / 手动检查给出可读原因；入口在菜单栏右键菜单与「偏好设置 › 通用 › 版本」。详见 `docs/ARCHITECTURE.md` §2.9。
> - **验证方式**：离屏 harness（节拍切换、semver 11 条断言、桩 HTTP 的四种状态、真实 GitHub API 返回「已是最新」）。**真实的熄屏 / 锁屏分布式通知尚未在真机触发验证**；代码里留有兜底（应用激活时清除残留的锁屏标记）。

- **问题现状**：`StageStore.swift` 的 2 秒定时器在锁屏/熄屏/隐藏时仍持续调用 `proc_listallpids` 和 `CGWindowListCopyWindowInfo`，影响 MacBook 电池续航；且无应用内新版提醒。
- **涉及文件**：
  - `Sources/StageBar/StageStore.swift`
  - `Sources/StageBar/StageBarApp.swift`
  - 新增（可选）`Sources/StageBar/UpdateChecker.swift`
- **实现要求**：
  1. **节能调度**：
     - 监听 `NSWorkspace.screensDidSleepNotification`、`NSWorkspace.screensDidWakeNotification`，以及分布式通知 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`；熄屏或锁屏时立即暂停监控定时器，唤醒/解锁时立即刷新一次并恢复。
     - 当停靠栏处于隐藏状态（或 `popover` 未展开）且菜单栏模式为 `iconOnly` 时，将轮询间隔降频至 `10s`（或暂停，待面板打开时立即触发 `refreshMetrics()`）。
     - 所有轮询 `Timer` 统一设置 `timer.tolerance = 0.4`（降频态设为 `2.0`），配合 macOS Timer Coalescing 省电。
  2. **轻量 GitHub Release 检查（零依赖 `URLSession`）**：
     - 启动延迟 5 秒后静默请求 `https://api.github.com/repos/randomGear/StageBar/releases/latest`（遵守节流，如 24 小时最多自动检查一次，设置页支持手动点击立即检查）。
     - 按语义化版本（semver）对比 `Bundle.main.infoDictionary["CFBundleShortVersionString"]` 与远程 `tag_name`；发现新版时在菜单栏右键菜单与设置页显示「发现新版本 vX.Y.Z（前往下载 / 复制一键升级命令）」。
- **验收标准**：
  - 模拟休眠/隐藏后无多余高频采样；唤醒或打开面板立即刷新数据。
  - 设置页点击「检查更新」可正确返回“已是最新版本”或展示新版本入口，离线时不报错崩溃。

---

## Milestone 2：v0.9.0 — GUI 效率跃迁与小人交互打磨（已发布）

> **发版状态（2026-12-06）**：`v0.9.0`（Build 16）打包发布并经真机实测通过，涵盖：
> - **切换过场重构**：免权限零延迟「窗口聚焦微光（`focusGlow`）」+ 四向「小人拖入（`mascotPull`，6 帧小短腿狂蹬 + 抛物线蓝汗珠 + 0.5×~2.0× 速度调节 + 落位擦汗甩汗退场，完整支持左→右、右→左镜像、顶→下、底→上）」。
> - **停靠栏交互打磨**：`matchedGeometryEffect` 弹簧高亮滑块 + 轻柔按压手感；「设置 › ACP 代理」新增隐藏停靠栏 ACP 入口开关（关闭后 `⌥1` 自动归还给第一个 GUI 应用）。
> - **一键双窗并排分屏**：按住 `⇧ + 点击`（或右键）将当前应用与目标应用并排贴合在剩余工作区内（支持 50/50、60/40、40/60），双窗互点保持半屏边界。
> - **多舞台场景分组（Stage Presets）**：将常用应用按「默认 / 工作 / 创作 / 日常」等分组管理，整组秒切应用列表与 1~9 快捷键槽位，老用户列表自动迁移零丢失。
> - **高内存小人贴边提醒 & 一键减负**：全新定制双帧「扛珊瑚红 RAM 砖块」小人精灵图，持续超阈值（可配 1~16 GB）时弹出不抢焦点的贴边提醒卡，支持一键礼貌重启减负、30 分钟暂缓与设置页实时预览。

### P1-0（头号需求）：折叠式「全桌面运行中」横向抽屉与一键接管

> **状态（2026-12-05）：已完成（代码就绪，已随 `v0.8.0` 发布）**
> - 新增 `Views/RunningDrawerView.swift`（抽屉、卡片、三种停靠布局各 1 格的折叠入口）与 `StageBarApp.swift` 中的 `RunningAppsDrawerPanel`；列表计算、合并采样、Space 状态与贴边定位规则见 `docs/ARCHITECTURE.md` §2.11，新增的 2 个存储键见 §2.10。
> - 与原计划的差异：筛选项实现为单一分段控件「全部 / 仅异屏 / 按内存排序」（名称排序是列表默认顺序）；「异屏」把其它桌面与原生全屏都算在内。
> - 超出原计划的改动：未接管应用的 RAM / CPU 并入同一次 `ProcessMonitor.sample()`（`sample()` 以上一次调用为 CPU 基线，同一节拍调用两次会互相污染）；Space 基础分类只看窗口列表，需要辅助功能的细节（原生全屏 / 标准窗口全部最小化）只在抽屉展开期间于后台队列探测并带超时；`NSWorkspace` 里进程已不存在的残留记录会被过滤；`WindowController.detectSpaceStatuses` 新增 `axDetail` 参数（默认值保持受管应用的原有行为）。
> - **验证方式**：离屏 harness 71 条断言（列表计算、采样拆分、忽略 / 清空 / 接管的持久化与槽位、三种筛选、四个停靠方向及窄 / 矮屏幕的定位、入口点击区域、开关持久化）+ 浅色 / 深色渲染逐张目检。**以下只能在真机确认、尚未验证**：抽屉的半透明材质与滑出动画、点击抽屉外部收起（全局鼠标监听）、`Esc` 收起（抽屉是不激活应用的 key 面板，展开期间按键会送往抽屉）、辅助功能可信时的后台 AX 细节探测、在桌面 2/3 用 Spotlight 打开应用后角标实时 +1 的完整链路。

- **核心场景**：用户从 Spotlight / Dock / 任意桌面打开的软件，平时不必堆进侧边栏破坏极简感；侧边栏底部仅保留 **1 个折叠入口（带未接管运行中数量角标）**，点击后从停靠栏外侧**横向展开**轻量抽屉，一键浏览并选择「接管」进 StageBar 主列表（或直接切换 / 收拢 / 退出 / 忽略）。
- **涉及文件**：
  - `Sources/StageBar/Models.swift`（新增忽略列表持久化键 `StageBar.ignoredRunningApps.v1` 与开关 `StageBar.showRunningDrawerEntry.v1`，默认开启）
  - `Sources/StageBar/StageStore.swift`（基于 `NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }` 计算 `unmanagedRunningApps`，剔除 `managedApps`、StageBar 自身与忽略列表；采样其进程树 RAM/CPU 与 `AppSpaceStatus`；提供 `adoptRunningApp(_:)` 一键接管与 `ignoreRunningApp(_:)`）
  - `Sources/StageBar/StageBarApp.swift`（新增独立无边框、自适应浅/深色外观的 `RunningAppsDrawerPanel`，紧贴 `hudPanel` 外侧按停靠方向展开：左停靠→向右展，右停靠→向左展，顶停靠→向下展，底停靠→向上展；点击面板外或按 `Esc` 自动收起；`hudPanel` 隐藏时联动收起）
  - 新增 `Sources/StageBar/Views/RunningDrawerView.swift`（双列紧凑卡片列表，支持「全部 / 仅异屏」与「按内存 / 名称」切换；点击卡片直接切换过去，右侧按钮一键「+ 接管」并平滑移出抽屉，右键菜单支持「收拢到当前桌面 / 忽略 / 退出 / 强制退出」）
  - `Sources/StageBar/Views/SidebarView.swift`（在精简侧边栏、展开侧边栏与横向条末端新增 1 格折叠入口，展示未接管运行中数量角标；若含异屏应用，角标高亮橙色提示）
  - `Sources/StageBar/Views/SettingsView.swift`（「工作区」Tab 新增开关及「清空已忽略应用」入口）
- **设计约束**：
  - **绝不默认平铺**所有运行中软件进主侧边栏，主列表仅保留用户固定/接管的应用，确保 `⌥2`~`⌥9` 槽位稳定不乱。
  - **纯公开 API**：仅用 `NSWorkspace.runningApplications` + 现有 `ProcessMonitor` + `CGWindowListCopyWindowInfo`，不新增权限要求。
  - **遵循 `Theme.swift` 语义色**：抽屉面板严格适配浅色/深色与系统强调色。
- **验收标准**：
  - 在桌面 2/3 用 Spotlight 打开任意未托管应用（如预览、系统设置），侧边栏折叠入口角标实时 +1，点击后横向抽屉准确显示其图标、RAM/CPU 与「异屏」标记。
  - 点击「+ 接管」后，该应用立即加入主侧边栏列表并从抽屉移除，同时纳入快捷键与窗口避让管理。
  - 点击抽屉外部或按 `Esc` 立即收起，不抢占或意外触发桌面切换。

- **P1-1：首次启动 2 步极简引导（Onboarding）**
  - **已部分由「通用页五幕原生微缩动画剧场」（`FeatureGuideView.swift`）覆盖**；后续可按需补充首次启动弹窗向导（勾选常用托管 App + 辅助功能透明授权说明）。
- **P1-2：ACP 工作台体验升级（大部分已在 `v0.10.0` 落地）**
  - ✅ 分层 ACP Agent Pool 支持手动添加自定义 ACP CLI（名称、可执行路径、启动参数），持久化至 SQLite `agents` 表（`v5`）。
  - ✅ 支持按项目层级树组织会话、在线探测并热切换模型、全局与单 Agent 独立免审批策略。
  - 待深化：消息区代码块语法高亮与一键复制按钮。
- **P1-3：系统无障碍偏好尊重**
  - ✅ 过场动画、停靠栏切换与五幕功能动画均已适配 `accessibilityDisplayShouldReduceMotion`；待补充 `accessibilityDisplayShouldReduceTransparency` 实色背景兜底。
- **P1-4：多显示器策略**
  - 支持选择停靠栏「始终在主显示器」或「跟随当前活跃/鼠标所在屏幕」，并在 `NSApplication.didChangeScreenParametersNotification` 时优雅重排。
- **P1-5：Homebrew Tap 分发**
  - 建立 `randomGear/homebrew-tap` 仓库并提供 `Casks/stagebar.rb`，支持 `brew install --cask randomGear/tap/stagebar`。

---

## Milestone 3：v0.10.0 — 多 Agent 协作中枢、DAG 任务看板与纯 ACP 无头接力（已落地）

> **状态（2026-12-14）：已完成并在真机多项目实战打通（Build 18，SQLite `user_version = 9`）**
> - **本地 17 工具 MCP 总线（`127.0.0.1:18421/mcp`）**：涵盖信箱通信（`register_session` / `send_mail` / `check_inbox` / `read_thread` / `ack_mail` / `list_project_status`）、台账与 DAG（`update_task` / `query_tasks`）、Agent 池与模型（`list_agents` / `verify_agent` / `list_agent_models`）、无头调度（`dispatch_task` / `cancel_dispatch`）与一键编排（`configure_project` / `start_project_roles` / `manage_role_templates` / `start_stagebar_mode`）。
> - **指挥端（Owner App）+ 100% 纯 ACP 执行池**：移除脆弱的 GUI 模拟粘贴 Worker，通过 `OwnerAppResolver`（`libproc` 回环端口溯源）自动识别多项目多 Owner App 并点亮未读红点与系统提示音（`check_inbox` 自动消红点）；后台无头 ACP 会话支持 30 分钟热保活、跨角色自动接力、执行轨迹与 `stderr` 落盘，以及单 Agent 独立权限策略（如单独为 `Claude Code` 开启 `⚡ 免审批`）。
> - **三合一统一协作台与精简侧边栏精修**：合并 `任务看板（DAG 执行图）`、`ACP 会话` 与 `协作信箱` 为单一自适应窗口，自动贴合 `remainingWorkspaceRect()` 绝不与停靠栏自遮挡；侧边栏 `ACP 工作台` 仅展示活跃实例，并结合方向感知 AX 窗口缩放实现 `58px ↔ 232px` 双向丝滑自动伸缩。
> - **实验性桌面感知只读底座（`/desktop-mcp` P0-A）**：独立 `0600` Bearer Token 鉴权、隐私黑名单、`ScreenCaptureKit` 无阴影后台窗口截屏与无障碍可交互元素摘要。

---

## Milestone 4：v1.0.0 — 国际化、守护提醒与生态成熟（P2）

- **P2-1：中 / 英双语国际化（`.xcstrings`）**
  - 将硬编码中文抽取为 `String(localized:)`，面向海外社区（`r/macapps`、Hacker News、Product Hunt）。
- **P2-2：高内存预警系统通知**
  - 可配置单应用内存阈值（如 `4 GB`），超过后发送原生 `UNUserNotificationCenter` 提醒并支持快捷重启。
- **P2-3：正式签名公证与自动更新（商业化或用户规模起量后）**
  - 接入 Apple Developer Program（\$99/年）Developer ID Application 签名 + `xcrun notarytool` 云端公证（彻底消除 Gatekeeper 拦截与升级后辅助功能权限重置）。
  - 视需求评估接入 Sparkle 2 实现应用内一键热更新。

---

## 每个 PR / Commit 的通用完成定义（DoD）

1. `./build_app.sh` 编译通过且 **0 error / 0 warning**。
2. `codesign --verify --deep --strict dist/StageBar.app` 返回 0。
3. 未引入任何第三方依赖或私有 macOS API。
4. 涉及新设置项或新行为时，同步更新 `docs/ARCHITECTURE.md`（如有新增 UserDefaults key）与本文件的勾选/状态。
