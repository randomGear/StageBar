# StageBar 专业产品评审 & 苹果 macOS 应用生态全景指南

> **评审视角**：Apple macOS 产品经理（PM）× 独立 Mac 应用架构师  
> **评审基线**：StageBar `v0.7.6`（`Sources/StageBar`）  
> **目标**：沉淀首次开发 Apple 应用的关键生态认知与代码审计结论，指导 StageBar 从“极客自用好工具”演进为真正有“苹果味（Mac-ass Mac App）”的成熟开源产品。

---

## 一、产品定位总评：做对了什么？要警惕什么？

### 做得非常出色的亮点
1. **顺应系统哲学，而不是对抗系统**：在验证并否决了“大框套壳（假 iframe）”方案后，果断转向「超窄边缘栏 + 剩余工作区避让 + 原生 ACP 内置工作台」，这是 macOS 上极少数既符合直觉又没有割裂感的产品解法。
2. **差异化切入点精准**：窗口管理工具（WindowShelf、AeroSpace）不做进程树监控和 ACP，系统监控工具（Stats、iStat Menus）不做应用调度和 AI 容器。StageBar 把 **AI 工作流（ACP `⌥1`）+ 高频原生切换 + 内存大户治理** 融进了原生 Swift 小体量应用里，切口清晰。
3. **品牌人格化到位**：「蓝白双色卖力拖拽小团子」与配套菜单栏矢量模板图标，具备类似 Ghostty、MiniMax、Raycast 的强视觉记忆点。

### 产品经理最需要警惕的风险
> **警惕“功能膨胀综合征”**：StageBar 的初心是轻量、直观、不打断思路。目前已同时拥有「边缘停靠」「跨桌面收拢」「进程监控」「ACP 对话容器」四条能力线，后续每新增一个特性都必须自问：**它有没有破坏“一眼看懂、零学习成本、不挡视线”的体验底线？**

---

## 二、基于真实代码的 Apple HIG 专业评审（7 项核心短板）

### 1. 深色 / 浅色外观与系统强调色适配（🔴 严重缺失 → 已排入 v0.8.0 P0-1）
- **实测发现**：`Views/SidebarView.swift` 与 `Views/ACPWorkspaceView.swift` 中存在 **58 处硬编码 `Color.white` / `Color.black`** 及大量硬编码 `Color.blue`。
- **后果**：macOS 切换至浅色模式（Light Mode）或自动日出日落切换外观时，`NSVisualEffectView(.hudWindow)` 会变成浅白毛玻璃，白色半透明卡片与边框会直接消失，黑底悬浮气泡也显得格格不入。
- **改进方向**：全面替换为语义色（`Color.primary`、`Color(nsColor: .controlBackgroundColor)`、`Color(nsColor: .separatorColor)`、`Color.accentColor`），并提供「跟随系统 / 始终深色 / 始终浅色」切换。

### 2. 能耗与后台礼仪（🟠 MacBook 隐形红线 → 已排入 v0.8.0 P0-3）
- **实测发现**：`StageStore.swift` 的 2 秒定时器在锁屏、熄屏或面板隐藏时仍全量调用 `proc_listallpids` + `proc_pidinfo` + `CGWindowListCopyWindowInfo`。
- **改进方向**：监听 `screensDidSleepNotification` / `screensDidWakeNotification` 与锁屏通知及时暂停轮询；面板隐藏且菜单栏不显示数值时降频/暂停；给 `Timer` 设置 `tolerance = 0.4` 配合系统合并唤醒。

### 3. 缺少标准「偏好设置窗口（`⌘,`）」与快捷键自定义（🟠 高频刚需 → 已排入 v0.8.0 P0-2）
- **实测发现**：`⌥1`~`⌥9` 和 `⌥\`` 硬编码在 `HotKeyManager.swift` 中，且无 `⌘,` 设置入口。
- **改进方向**：提供标准 macOS 分组 `Settings` 窗口（支持 `⌘,`），涵盖通用、快捷键、工作区、ACP 代理 4 个简洁 Tab；支持切换修饰键（`⌥` / `⌃` / `⌘⇧` / 关闭）。

### 4. 开机自启与首次引导（Onboarding）（🟠 留存关键 → 分入 P0-2 / P1-1）
- **改进方向**：使用 macOS 13+ 原生 `ServiceManagement.SMAppService.mainApp` 实现一键开机自启；首次打开提供极简 2 步欢迎卡片，白话说明辅助功能权限仅用于窗口贴合。

### 5. 多显示器 & MacBook 刘海屏（Notch）适配（🟡 进阶细节 → 分入 P0-2 / P1-4）
- **刘海屏**：提供「图标 + 内存CPU」「图标 + 内存」「仅小人图标」三档菜单栏显示，避免窄菜单栏被刘海吞掉。
- **多显示器**：支持选择「始终停靠主屏」或「跟随当前活跃屏幕」。

### 6. 国际化（中/英双语）与无障碍偏好（🟡 开源加分项 → 分入 P1-3 / P2-1）
- **国际化**：抽取 `String(localized:)` + `.xcstrings`，扩大海外开源受众。
- **无障碍**：尊重 `accessibilityDisplayShouldReduceTransparency`（降透明）与 `accessibilityDisplayShouldReduceMotion`（减弱动效）。

### 7. 软件内版本检查与更新机制（🟡 长期维护关键 → 分入 P0-3 / P2-3）
- 开源初期：轻量 `URLSession` 请求 GitHub `releases/latest` 提示新版本与一键升级命令；
- 成熟期：可按需接入 Sparkle 2。

---

## 三、苹果 macOS 应用生态全景指南

### 1. 三条分发路线与「Mac App Store 沙盒陷阱」

```mermaid
flowchart LR
    A["macOS App"] --> B{"是否需要控制其他窗口 / 扫描进程 / 跑本地 CLI?"}
    B -- "是（如 StageBar / Raycast / AeroSpace）" --> C["独立分发（GitHub / 官网 / Homebrew）"]
    B -- "否（纯单应用工具）" --> D["可上架 Mac App Store"]
    C --> E["开源起步：ad-hoc 签名 + install.sh"]
    C --> F["大众分发：\$99/年 Developer ID 签名 + 公证"]
```

> **核心战略结论：不要试图将 StageBar 上架 Mac App Store。**  
> Mac App Store 强制要求 App Sandbox，会彻底禁止 `AXUIElement` 调整外部窗口、`libproc` 扫描其他进程内存/CPU 以及拉起用户本机 PATH 中的任意 CLI。Raycast、Rectangle、AltTab、AeroSpace、Stats、iStat Menus、Zed、Ghostty 等明星工具全部采用**独立分发路线**。

### 2. 签名、公证与 TCC 权限持久化

| 阶段 | 成本 | 用户体验 | 辅助功能权限（TCC） | 适用阶段 |
| :--- | :--- | :--- | :--- | :--- |
| **ad-hoc 本地临时签名**（当前） | \$0 | 浏览器下载需 `xattr -cr` 或走 `install.sh` | 每次重新编译二进制哈希变更，需重新勾选一次 | 个人自用、早期开源公测 |
| **Apple Developer ID + 公证（Notarization）** | \$99 / 年 | `.dmg` 双击零拦截丝滑打开 | 按 **Team ID + Bundle ID** 持久化，**发新版升级不掉权限** | 社区大规模推广、正式商业化 |

### 3. 开源冷启动与未来商业化路径

1. **Homebrew Cask**：维护 `randomGear/homebrew-tap`，支持 `brew install --cask randomGear/tap/stagebar` 与 `brew upgrade`。
2. **国内冷启动**：V2EX（`/go/macos`、`/go/create`）、少数派（产品复盘文章）、即刻、小红书。
3. **海外冷启动**：Reddit `r/macapps`、Hacker News（`Show HN`）、Product Hunt（配合中英双语）。
4. **未来商业化参考**：Mac 独立工具用户更偏好 **开源核心 + Pro 买断（\$9 ~ \$19）** 而非纯月订阅；海外收款标配 Merchant of Record 平台（Lemon Squeezy / Paddle）或接入 Setapp 分成。
