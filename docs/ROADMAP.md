# StageBar 开发路线图与任务清单（v0.8.0+）

> **当前基线**：`v0.7.6`（核心功能、图标视觉、GitHub Releases 自动发布链路已完备）  
> **当前策略**：**先开源打磨口碑**，把「苹果原生基本功」补齐达到 `v0.8.0` 开源公测标准，再视社区反馈推进 P1/P2 与后续商业化/公证。

---

## Milestone 1：v0.8.0 — 开源公测就绪版（P0 必做）

本里程碑目标：修补 Apple PM 代码审计中暴露的全部 3 项 P0 体验硬伤，让 StageBar 在浅色/深色 macOS、MacBook 电池续航与日常开机常驻场景下都达到“原生大厂级”体验。

### P0-1：浅色 / 深色模式与系统强调色完整适配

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

## Milestone 2：v0.9.0 — 社区口碑与 ACP 体验深化（P1）

完成 v0.8.0 后，重点提升陌生用户的 30 秒上手率与 ACP 工作台的日常可用性：

- **P1-1：首次启动 2 步极简引导（Onboarding）**
  - 第 1 步：勾选想托管的常用 App（默认高亮已探测到的本机 ACP Agent）。
  - 第 2 步：白话透明说明「辅助功能」仅用于自动贴合窗口、不读取键盘也不上传数据，提供「立即开启」与「暂不需要，跳过」。
- **P1-2：ACP 工作台体验升级**
  - 消息区支持基础 Markdown 渲染（标题、粗体、行内代码、代码块高亮样式 + 一键复制按钮）。
  - 设置页「ACP 代理」Tab 支持用户手动添加自定义 ACP CLI（名称、可执行路径、启动参数），持久化至 `UserDefaults`。
  - 支持会话切换快捷键与清空当前会话记录。
- **P1-3：系统无障碍偏好尊重**
  - 监听 `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency`（降透明时改实色背景）与 `accessibilityDisplayShouldReduceMotion`（减弱动效时关闭位移动画）。
- **P1-4：多显示器策略**
  - 支持选择停靠栏「始终在主显示器」或「跟随当前活跃/鼠标所在屏幕」，并在 `NSApplication.didChangeScreenParametersNotification` 时优雅重排。
- **P1-5：Homebrew Tap 分发**
  - 建立 `randomGear/homebrew-tap` 仓库并提供 `Casks/stagebar.rb`，支持 `brew install --cask randomGear/tap/stagebar`（配合 `postflight` 处理未公证属性或待公证后移除）。

---

## Milestone 3：v1.0.0 — 国际化、守护提醒与生态成熟（P2）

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
