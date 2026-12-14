# StageBar 桌面感知与模拟点击 MCP 架构设计（v1.0 定稿）

> 状态：**P0-A（只读桌面感知底座：`/desktop-mcp` 异步隔离路由 + `0600` Bearer Token + `DesktopSurfaceBackend.swift` + `MacOSDesktopSurface.swift` + `DesktopMCPService.swift`）已在 `main` 分支落地**；P0-B（云端视觉定位与准星预览）与 P0-C（模拟点击执行闭环与急停护栏）作为后续可选扩展保留本规范。

---

## 1. 背景、目标与工程约束

### 1.1 目标
为 StageBar 增加一层**桌面感知与模拟点击适配**，并抽象出**虚拟桌面（Surface）**接口，使外部或内置 Agent（如 Gemini、ACP 会话）能作为统一入口，配合 StageBar MCP 完成端到端操作流水线：
- **短期（P0）**：面向本机 macOS 窗口，走「`AXUIElement` 静默操作优先 + `ScreenCaptureKit` 窗口级后台截屏 + 云端轻量视觉定位 API + `CGEvent` 兜底点击」。
- **中期（P1）**：同一套 MCP 与云端 Grounding 逻辑零改动无缝对接轻量 Linux 虚拟桌面容器（OrbStack/Docker + Xvfb/noVNC）或云端沙盒，实现完全不抢宿主机鼠标键盘的后台长流水线。

### 1.2 硬性工程约束（与 `AGENTS.md` 一致）
1. **零第三方依赖**：纯原生 Swift（`AppKit`、`SwiftUI`、`ApplicationServices`、`ScreenCaptureKit`、`Network`、`Security`、`Carbon`、`ImageIO`）。
2. **仅用公开系统 API**：严禁引入 `CGVirtualDisplay`、SkyLight/CGS 私有 API 或要求关闭 SIP。
3. **本地低内存友好**：不在本机常驻大体积视觉模型；视觉定位（GUI Grounding）交由低成本云端小模型 API（阿里云百炼 `qwen3-vl-flash/plus` 或火山方舟 `Doubao-Seed` 纯 Grounding）。
4. **目录与构建兼容**：新增 `.swift` 文件统一置于 `Sources/StageBar/` 顶层（与 `build_app.sh` 两层通配规则一致）；`./build_app.sh` 必须保持 0 错误、0 警告。

---

## 2. MCP 承载方式与安全隔离

**不将 `desktop_*` 混入现有 `/mcp`（`stagebar-mail`）**，而是采用**同端口 + 独立 Path + 异步执行器 + 独立开关与 Token 鉴权**：

- **复用监听与基础防护**：继续复用 `AgentMCPServer.swift` 在 `127.0.0.1:18421` 的 `NWListener` 与既有的 `Origin` / `Host` / `Content-Type` 防跨站注入筛查。
- **独立端点 `/desktop-mcp`**：默认关闭，需用户在设置页显式开启（开启时明确告知“视觉定位会将目标窗口截图发往你配置的云端模型 API”）。
- **异步化与队列隔离**：
  - 将 `AgentMCPServer.ConnectionHandler.drainFramedRequests()` 升级为支持异步请求回调；
  - `/mcp`（邮局）继续走原有快速路径（1–5ms）；
  - `/desktop-mcp` 派发至独立的串行队列 `desktopActionQueue`（同一时刻仅允许一个桌面动作在途），避免 1–5 秒的云端 Grounding 请求阻塞邮局服务。
- **本地 Bearer Token 鉴权**：
  - 首次启用 `/desktop-mcp` 时生成 32 字节随机 Hex Token，写入 `~/.stagebar/desktop-mcp.token`（权限严格 `0600`）；
  - `/desktop-mcp` 所有请求必须携带 `Authorization: Bearer <token>`，缺失或错误直接返回 `401 Unauthorized`，防止本机任意无权限进程通过回环端口操控键鼠。

---

## 3. 核心抽象：`DesktopSurfaceBackend.swift`

上层 MCP 工具与 `CloudGroundingClient` 只面向 `DesktopSurfaceBackend` 编程，不写 `if kind == .macOSWindow` 分支，确保 P1 接入 Linux 虚拟桌面容器或云端沙盒时无需改动上层逻辑。

```swift
import CoreGraphics
import Foundation

enum SurfaceKind: String, Codable, Sendable {
    case macOSWindow        // 本机原生窗口（P0 默认）
    case virtualContainer   // 预留：OrbStack/Docker Linux 虚拟桌面或云端沙盒（P1）
}

struct SurfaceCapabilities: Codable, Sendable {
    let supportsSemanticAX: Bool            // 是否支持无障碍树静默读取/触发
    let supportsBackgroundCapture: Bool     // 是否支持被遮挡时后台抓图
    let requiresForegroundActivation: Bool  // 像素点击前是否需要切前台
    let supportsClipboardSync: Bool         // 是否支持剪贴板快照粘贴
}

struct DesktopSurfaceInfo: Codable, Sendable, Identifiable {
    let id: String              // 如 "macos:win:12345" 或 "container:linux-01"
    let kind: SurfaceKind
    let title: String
    let ownerApp: String
    let bundleIdentifier: String?
    let logicalBounds: CGRect   // Quartz 顶左逻辑坐标（容器为 0,0,W,H）
    let isOnCurrentSpace: Bool
    let capabilities: SurfaceCapabilities
}

struct CapturedFrame: Sendable {
    let surfaceID: String
    let jpegData: Data          // 已缩放到长边 <= 1280px，JPEG 0.8
    let logicalBounds: CGRect   // 抓图瞬间的窗口逻辑矩形（用于防漂移校验与坐标映射）
    let pixelSize: CGSize       // 实际输出图像像素尺寸
    let capturedAt: Date
}

enum LogicalModifier: String, Codable, Sendable {
    case primary    // macOS -> Command, Linux 容器 -> Control
    case control
    case alt        // macOS -> Option, Linux -> Alt
    case shift
}

enum DesktopAction: Sendable {
    case click(normalizedX: Double, normalizedY: Double, doubleClick: Bool = false) // [0, 1000]
    case typeText(String)
    case hotkey(key: String, modifiers: [LogicalModifier])
    case scroll(deltaY: Int32)
}

protocol DesktopSurfaceBackend: Sendable {
    var kind: SurfaceKind { get }
    func listSurfaces() async throws -> [DesktopSurfaceInfo]
    func capture(surfaceID: String, maxLongEdge: CGFloat) async throws -> CapturedFrame
    func observeSemanticElements(surfaceID: String, limit: Int) async throws -> [[String: String]]
    func trySemanticAction(surfaceID: String, intent: String) async throws -> Bool
    func mapNormalizedPoint(nx: Double, ny: Double, frame: CapturedFrame) throws -> CGPoint
    func perform(surfaceID: String, action: DesktopAction) async throws
    func abortAll() async
}
```

---

## 4. 本机实现：`MacOSDesktopSurface.swift` 与现有底座复用

1. **窗口级后台截屏（ScreenCaptureKit）**：
   - 使用 `SCContentFilter(desktopIndependentWindow: scWindow)` 抓取指定 `CGWindowID`，被其他窗口遮挡时仍可后台抓图；
   - **必须设置 `SCStreamConfiguration.ignoresShadows = true`**，消除窗口外阴影导致的 10–30pt 系统性坐标偏移；
   - `showsCursor = false`，按比例将长边压缩至 ≤ `1280px`，通过 `ImageIO` 编码为 `JPEG (0.8)`；
   - 与 `TransitionOverlayController` 共享 `SCShareableContent` 缓存及休眠唤醒失效刷新逻辑。
2. **复用 `agent-mail` 既有轮子（不重复造轮子）**：
   - 无障碍树读取与窗口提升：直接复用 `AgentAXReader`（自带后台串行队列、单次超时与 `AXManualAccessibility`）；
   - 切前台激活：**严禁走 `StageStore.selectApp` 或 `WindowController.switchTo`**（前者会触发小人/微光过场遮罩，后者会触发 `0.06s/0.30s` 延迟贴合挪动窗口）。直接复用 `MailDispatchActivation.bringToFront` + `AgentAXReader.raiseWindow`，且在点击前若过场动画正在播放先取消或等待结束；
   - 中文与 Electron 文本输入：复用 `SystemMailDispatchClipboard`（`changeCount` 守卫剪贴板快照 → `⌘V` → 还原），不用 `CGEventKeyboardSetUnicodeString` 逐字输入；
   - 全局互斥协调：新增极薄的 `DesktopActionCoordinator`，让 `AgentMailDispatchService`（「一键去处理」）与 `/desktop-mcp` 动作互斥，避免并发抢前台与剪贴板。
3. **坐标映射与防漂移**：
   - `SCWindow.frame` 与 `CGEvent` 同属 Quartz 顶左原点逻辑坐标（Points），在 `MacOSDesktopSurface.mapNormalizedPoint` 内按 `origin + (n / 1000.0) * size` 换算；
   - 多屏副屏存在负坐标，严禁 `max(0, x)` 截断，必须校验落点在 `windowFrame` 且命中有效 `CGDisplayBounds`；
   - 点击前二次查询该 `CGWindowID` 的当前 `frame`，若位移超过 `4pt` 直接中止并返回 `windowMoved` 错误；
   - 若窗口原本在其它 Space，激活后轮询等待其出现在 `kCGWindowListOptionOnScreenOnly`（留足 0.6–0.9s 切屏动画窗口）再执行点击。

---

## 5. 云端视觉定位：`CloudGroundingClient.swift`

- 纯 `URLSession` 实现 OpenAI 兼容 `/chat/completions` 调用，支持两类内置预设与自定义端点：
  - **阿里云百炼**（`qwen3-vl-flash` / `qwen3-vl-plus`）：请求体显式传 `enable_thinking: false` 强制关闭思考模式，约束输出纯 JSON `{"x": 512, "y": 340}`；
  - **火山方舟**（`Doubao-Seed` 纯 Grounding 模式）：不传 `tools`，正则解析 `<point>x y</point>`。
- **API Key 安全存储**：统一使用原生 `Security.framework`（Keychain）存取，绝不以明文落盘 `UserDefaults` 或日志文件。

---

## 6. 对外暴露的 4 个最小 MCP 工具（`/desktop-mcp`）

1. `desktop_list_surfaces`：列出当前可操作的本机窗口（过滤幽灵窗口与隐私黑名单）及已注册虚拟桌面容器。
2. `desktop_observe(surface_id, include_ax_tree?, include_screenshot_meta?)`：返回窗口状态、精简 AX 可交互元素清单（默认限前 60 个，严格过滤 `AXSecureTextField`）及截屏尺寸/元信息。
3. `desktop_click_by_intent(surface_id, intent, double_click?, dry_run?)`：
   - 先尝试 `trySemanticAction`（AX 静默点击，不抢鼠标）；
   - 未命中时抓图 → 调 `CloudGroundingClient` 拿归一化坐标 → 映射校验；
   - `dry_run: true` 时仅在屏幕上绘制短暂准星预览并返回坐标，不发送真实点击；
   - 正常模式下切前台 + 显示接管 HUD + 发送 `CGEvent` 点击 + 延时 300ms 复查状态。
4. `desktop_input(surface_id, text?, hotkey?, scroll_y?)`：统一执行文本输入（剪贴板快照粘贴）、逻辑快捷键（`"primary"` 自动适配平台）与滚动。

---

## 7. 安全护栏、独立审批与急停

- **默认保护黑名单（不可绕过）**：StageBar 自身、钥匙串访问（Keychain Access）、系统设置隐私与安全页、常见密码管理器、以及所有 `AXSecureTextField`（永不读取值、禁止自动截屏上传云端）。
- **独立审批浮窗 `DesktopApprovalPanel`**：非抢焦点浮动面板（不依赖 StageBar 内置 ACP 窗口开启），用于外部 Gemini / Antigravity / ZCode 触发高危操作时的二次确认（支持「拒绝 / 仅本次允许 / 本次会话对该 App 免确认」，超时默认拒绝）。
- **三重急停机制**：
  1. 全局急停热键 **`⌃⌥Esc`**（避免 MacBook 上 `F12` 需按 `Fn`）；
  2. 接管期间在屏幕边缘显示的无焦点 HUD 胶囊上提供醒目可点「停止」按钮；
  3. **人类物理接管自动中止**：检测到物理鼠标大幅移动或按键时，立即触发 `abortAll()` 取消在途云端请求、中止延时点击并释放所有按住的修饰键。

---

## 8. P0 三阶段拆单路线

| 阶段 | 范围 | 核心交付与验收 |
| --- | --- | --- |
| **P0-A** | 底座 + 只读感知（零风险） | `AgentMCPServer` 异步化 + `/desktop-mcp` 独立路由与 `0600` Bearer Token + `DesktopSurfaceBackend.swift` + `MacOSDesktopSurface.swift` 只读实现（`desktop_list_surfaces`、`desktop_observe`、`SCContentFilter` 窗口截屏含 `ignoresShadows = true`）。验收：`./build_app.sh` 零警告；`/mcp` 不被耗时请求阻塞；`/desktop-mcp` 无 Token 返回 401、带 Token 可正常列窗/读 AX/截屏。 |
| **P0-B** | 云端 Grounding + Dry-Run 准星验证 | `CloudGroundingClient.swift`（百炼 + 火山方舟，Keychain 存 Key）+ `dry_run` 屏幕准星预览浮层。验收：单屏/多屏负坐标/Retina 2x 下准星命中目标无偏移。 |
| **P0-C** | 执行闭环 + 护栏 + 急停 + 设置页 | `desktop_click_by_intent` / `desktop_input` + `DesktopActionCoordinator` 互斥锁 + 接管 HUD & `⌃⌥Esc` / 人类抢占急停 + `DesktopApprovalPanel` 黑名单护栏 + 设置页「桌面控制（实验性）」配置区块与 `ACPClient.swift` 可选注入。 |
