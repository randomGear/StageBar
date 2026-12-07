<p align="center">
  <img src="assets/icon.png" width="96" height="96" alt="StageBar Icon" />
</p>

<h1 align="center">StageBar</h1>

> 极简 macOS **混合 AI 工作台 & 原生应用四向停靠切换栏**  
> 纯原生 Swift / AppKit / SwiftUI 打造，零第三方依赖，支持 **ACP（Agent Client Protocol）** 原生内置对话容器与进程树级资源监控。

![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-007AFF?style=flat-square&logo=apple)
![Swift](https://img.shields.io/badge/Swift-5.10%2F6-F05138?style=flat-square&logo=swift)
![Protocol](https://img.shields.io/badge/ACP-v1%20JSON--RPC%202.0-10A37F?style=flat-square)
![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)

![StageBar 左侧精简图标栏 + 内置 ACP 工作台](assets/shot-acp-workspace.png)

> 左侧 `58px` 精简图标栏 + 右侧内置原生 ACP 工作台（支持多 Agent 标签、工具调用、交互式权限审批与子进程 RAM/CPU 监控）

---

## 为什么做 StageBar？

在 macOS 上同时使用多个 AI 工具（Claude Code、OpenCode、Gemini CLI、Cursor 等）与常用原生软件（VS Code、Chrome、Figma、微信等）时，常见三个痛点：

1. **窗口满天飞、切应用触发桌面左右滑屏动画**，打断思路；
2. **Electron / AI 工具后台挂着一堆 Helper 子进程**，吃满内存却很难一眼察觉并一键重启；
3. **多个本地 AI CLI Agent 分散在不同终端标签里**，缺少统一的对话、审批与运行状态视图。

**StageBar** 采用更贴合 macOS 底层特性的混合架构：
- **对支持 ACP 协议的本地 AI Agent**：内置原生 ACP 客户端容器，像标签页一样在同一个窗口内统一对话、查看工具调用、审批命令执行；
- **对所有原生桌面 App**：通过超窄四向边缘停靠栏（左/右 `58px`、顶/底 `48px`）+ 自动避让剩余工作区 + 进程树实时监控，做到零滑屏瞬切、不遮挡、不割裂。

---

## 核心特性

### 1. 原生 ACP（Agent Client Protocol）工作台
- **自动扫描与真实握手验证**：启动时自动探测本机 `PATH`（兼容 Homebrew、nvm、bun、cargo、local 等常见路径）中的 ACP Agent CLI，并发送标准 JSON-RPC 2.0 `initialize` 握手包确认协议版本（`ACP v1`）与版本号。
- **内置统一对话与审批面板**：完整支持 ACP v1 核心生命周期：
  - `initialize` → `session/new` → `session/prompt`
  - 流式 `session/update`（回复流、折叠思考过程、工具调用状态）
  - 交互式权限审批 `session/request_permission`（`Allow Once` / `Allow Always` / `Deny`）
  - `session/cancel` 中断当前回合、以及客户端 `fs/read_text_file` / `fs/write_text_file` 回调
- **多 Agent 并行状态指示**：在边缘栏顶部独立 `ACP` 分组中用状态点实时展示各 Agent 状态（运行中 / 待审批 / 就绪 / 未连接），并同步监控每个 Agent 子进程树的内存与 CPU。
- **原生 AI 应用识别**：自动为常用原生软件识别并标注 `ACP 宿主`（如 Zed / JetBrains）与 `AI 应用` 标签。

目前内置自动探测的 ACP CLI：

| Agent | 探测命令 | 启动参数 |
| :--- | :--- | :--- |
| **Claude Code** | `claude-code-acp` | *(无)* |
| **OpenCode** | `opencode` | `acp` |
| **Gemini CLI** | `gemini` | `--acp` |
| **Codex CLI** | `codex-acp` | *(无)* |
| **Goose** | `goose` | `acp` |
| **Kimi CLI** | `kimi` | `acp` |

### 2. 四向边缘停靠 + 自动避让剩余工作区

![StageBar 展开侧边栏与菜单栏弹出监控面板](assets/shot-sidebar-popover.png)

![StageBar 顶部与底部横向切换条](assets/shot-horizontal-bars.png)

- **单图标动态方向菜单**：一个按钮自动展示当前停靠方向，点击弹出菜单在 **左侧 / 右侧 / 顶部 / 底部 / 菜单栏弹出** 五种形态间一键切换。
- **精简纯图标 / 展开详情双模式**：
  - 左侧 / 右侧：`58px` 纯图标精简栏 ↔ `232px` 详情侧边栏；
  - 顶部 / 底部：`48px` 纯图标横向条 ↔ `58px` 详情横向条。
- **自动占满剩余工作区 & `⇧+点击` 一键双窗分屏**：普通点击切换应用时自动退出系统原生全屏并贴合剩余屏幕区域；**按住 `⇧ Shift` + 点击**（或右键）另一个应用，即可把两个应用直接按 `50/50`、`60/40` 或 `40/60` 并排贴合在工作区内对照使用。
- **多舞台场景分组（Stage Presets）**：按「默认 / 工作 / 创作 / 日常」等场景把常用软件分组管理，在停靠栏一键切换整组应用与 `⌥1`~`⌥9` 快捷键槽位。
- **灵动过场动画（窗口聚焦微光 & 四向小人拖入）**：默认提供免权限、零延迟的「窗口聚焦微光」；授权屏幕录制后还可开启「小人拖入」——戴着星标蓝帽的 StageBar 小人顺着左/右/顶/底停靠方向抡起小短腿冒汗把新窗口拖/推进来，落位后擦汗退场，并支持 `0.5×`~`2.0×` 速度调节。
- **跨桌面检测 & 一键收拢**：自动识别落在其它桌面（Space）或系统独立全屏空间里的受管应用，标记 `在其它桌面` / `原生全屏` 并提供一键礼貌重启收拢到当前桌面（或直接退出原生全屏）。

### 3. 进程树级资源监控、高内存小人提醒与快捷治理
- **精准物理内存聚合**：使用 macOS 原生 `libproc`（`proc_pidinfo` + `proc_pid_rusage` `ri_phys_footprint`）遍历进程树并结合 `.app` Bundle 路径前缀聚合所有 Helper 子进程，与系统「活动监视器」内存读数对齐。
- **高内存小人贴边提醒**：当某个应用持续占用超过警戒阈值（默认 `4.0 GB`，可在设置页调节）时，扛着重型 `RAM` 芯片砖块的小人会在停靠栏旁冒汗求救，支持一键礼貌重启给 Mac 减负或 30 分钟后再说。
- **Apple Silicon 精准 CPU 计算**：通过 `mach_timebase_info` 正确换算 Mach ticks，实时展示 CPU 占用率。
- **今日活跃使用时长**：自动统计每个受管软件当日的前台活跃时长（跨天自动重置）。
- **菜单栏摘要与一键治理**：顶部系统菜单栏实时显示总内存与 CPU（如 `4.2G · 12%`），卡片支持按「默认 / 内存 / CPU / 时长」排序，悬浮或右键一键重启 / 退出 / 强制退出卡死进程。

---

## 快捷键与快捷操作一览

| 快捷键 / 操作 | 作用 |
| :--- | :--- |
| `⌥1` | 全局秒切内置 **ACP AI 工作台**（支持在侧边栏一键展开/折叠各 Agent 子项；未探测到 ACP 或在设置页关闭停靠栏 ACP 入口时自动分配给第 1 个原生应用） |
| `⌥2` ~ `⌥9` | 全局任意界面秒切后续受管原生应用 |
| `⇧ + 点击应用` | **一键双窗并排分屏**：保留当前应用在左半区，把目标应用贴合到右半区（支持 `50/50`、`60/40`、`40/60`；右键也可指定比例或退出分屏） |
| `拖拽应用图标` | 在停靠栏内直接拖拽调整应用排序与快捷键槽位 |
| `⌥\`` | 全局隐藏 / 呼出 StageBar 停靠栏或弹窗 |
| `↑` / `↓` + `Enter` | 弹出面板模式下上下选择并切换应用 |
| `1` ~ `9` | 弹出面板模式下快速切换列表对应项 |
| `Esc` | 弹出面板模式或「全桌面运行中」抽屉展开时一键收起 |
| `⌘,` | 打开偏好设置窗口 |

> `⌥` 只是默认修饰键：可在「偏好设置 › 快捷键」中改为 `⌃` Control 或 `⌘⇧` Command + Shift，或整体关闭全局快捷键（侧边栏徽标会同步更新）。

---

## 安装与部署

### 环境要求
- macOS 14.0+（Apple Silicon `arm64`）

### 方式一：一行命令一键安装（推荐）

自动下载最新 Release、校验 SHA-256、安装到 `/Applications/StageBar.app` 并自动清理未公证隔离属性：

```bash
curl -fsSL https://raw.githubusercontent.com/randomGear/StageBar/main/install.sh | bash
```

### 方式二：直接下载 `.dmg` / `.zip` 安装包

前往 [GitHub Releases](https://github.com/randomGear/StageBar/releases/latest) 下载：
- **`StageBar-vX.Y.Z-macos-arm64.dmg`**：双击打开后将 `StageBar.app` 拖入 `Applications` 文件夹；
- **`StageBar-vX.Y.Z-macos-arm64.zip`**：解压后移入 `/Applications`。

> **首次打开若提示「无法验证开发者 / 已损坏」**（本项目采用自签名（Ad-hoc 或自签名证书），未经过付费 Apple 公证），请在终端执行一次放行命令后即可正常双击打开：
> ```bash
> xattr -cr /Applications/StageBar.app
> ```

### 应用内更新

把 `StageBar.app` 放进「应用程序」后，StageBar 会在启动 5 秒后以及常驻期间**每 1 小时**（含休眠唤醒补查）静默检查 GitHub Releases。发现新版本时，菜单栏右键菜单出现「立即更新到 vX.Y.Z…」，偏好设置「通用 › 版本」里也有同样的主按钮：后台下载 → 核对 `SHA256SUMS.txt` → 校验 Bundle ID 与代码签名 → 自动替换并重启，全程不依赖任何第三方工具。

- 下载途中可以在偏好设置里「取消」；任何一步校验不过都会中止并清理临时文件，**当前运行的版本不受影响**。
- 只有新版与当前版本由**同一张证书**签发时才静默替换；新版是 Ad-hoc 签名（每次编译的签名都不同，哪怕当前版本也是 Ad-hoc）或换了证书时，会先弹窗确认，因为重启后需要重新授予一次辅助功能 / 屏幕录制权限。
- 不能直接在挂载的 DMG 或「下载」的隔离位置里更新，StageBar 会提示先把 `StageBar.app` 拖进「应用程序」。

### 方式三：从源码本地编译打包

需安装 Xcode Command Line Tools（内置 `swiftc` 与 `codesign`）：

```bash
git clone https://github.com/randomGear/StageBar.git
cd StageBar
./build_app.sh
open dist/StageBar.app
```

如需本地打包 `.dmg` 与 `.zip` 发布产物：

```bash
./package_release.sh
```

#### 固定自签名证书（推荐开发者配置）

默认的 Ad-hoc 签名每次重新编译后签名身份都会变，macOS 会随之重置辅助功能 / 屏幕录制授权。生成一张固定的自签名代码签名证书后，`build_app.sh` 会自动检测并使用它，重新编译或应用内更新都不再丢权限：

```bash
SIGN_P12_OUT=~/.stagebar-signing.p12 scripts/setup_signing_cert.sh   # 生成「StageBar Dev Signer」并导入登录钥匙串
./build_app.sh                                                        # 自动检测到该证书；首次签名若弹钥匙串授权请点「始终允许」
```

脚本会把 `.p12` 的密码保存在 `~/.stagebar-signing.p12.password`，并在输出的**最末尾**单独打印一次。**请立即保存**：`.p12` 生成后无法改密码，密码丢了只能 `--force` 重新生成证书，所有已安装的用户都要重新授权。

同一张证书也给 GitHub Actions 发布签名版使用。在仓库 Settings → Secrets and variables → Actions 配置三个 Secret（用 `gh` 可以一次配好，密码不需要经手）：

```bash
printf '%s' "$(base64 -i ~/.stagebar-signing.p12)" | gh secret set SIGN_CERT_BASE64 --repo randomGear/StageBar
gh secret set SIGN_CERT_PASSWORD --repo randomGear/StageBar < ~/.stagebar-signing.p12.password
gh secret set SIGN_IDENTITY --repo randomGear/StageBar --body "StageBar Dev Signer"
```

未配置这些 Secret 时 Release 工作流自动退回 Ad-hoc 签名，不会失败。**`.p12` 和 `.password` 含私钥，已被 `.gitignore` 忽略，切勿提交。** 完整的发版步骤与排障见 [AGENTS.md](AGENTS.md) 第 2 节。

---

## 权限说明

- **切换应用 / 窗口聚焦微光过场 / 进程监控 / 高内存提醒 / 多舞台分组 / ACP 工作台**：**无需任何额外系统权限**，打开即用。
- **自动避让剩余工作区、`⇧+点击` 双窗分屏 & 自动退出系统全屏**：需要授予一次 **系统设置 → 隐私与安全性 → 辅助功能** 权限。
- **「四向小人拖入」切换过场动画（可选）**：需要在「偏好设置 › 工作区 › 切换过场动画」中手动点击授权 **系统设置 → 隐私与安全性 → 屏幕录制** 权限；未授权时自动使用免权限的「窗口聚焦微光」，绝不在启动时主动弹窗。截图仅在本机内存中即时渲染并释放，不落盘、不上传。
- **关于重新编译与升级后的权限保留**：官方 Release 均采用固定签名证书（`StageBar Dev Signer`），应用内更新后辅助功能与屏幕录制权限保持有效；若你自己本地重新编译且未配置固定证书（默认 Ad-hoc 签名），需在系统设置中重勾一次权限。

---

## 项目结构

```text
StageBar/
├── AGENTS.md                            # AI Agent / 贡献者协作规范与避坑指南
├── Package.swift                        # SwiftPM 清单
├── build_app.sh                         # release 编译、.app 打包与签名脚本（STAGEBAR_SIGN_IDENTITY > StageBar Dev Signer > Ad-hoc）
├── package_release.sh                   # .dmg / .zip / SHA256SUMS 打包脚本
├── install.sh                           # 一键安装脚本
├── scripts/
│   └── setup_signing_cert.sh            # 生成固定自签名代码签名证书（保留 macOS 权限；可导出 .p12 供 CI）
├── docs/
│   ├── ARCHITECTURE.md                  # 技术架构、协议与状态存储说明
│   ├── ROADMAP.md                       # v0.8.0 ~ v1.0.0 迭代路线图与验收标准
│   └── APPLE_PRODUCT_REVIEW.md          # Apple HIG 产品评审与 macOS 生态指南
├── assets/
│   ├── AppIcon.icns                     # 应用图标（Apple HIG squircle）
│   ├── MenuBarIcon.png                  # 菜单栏矢量模板图标
│   ├── Mascot*.png                      # 星标蓝帽小人精灵图（四向狂蹬拖入 / 擦汗 / 扛 RAM 砖块高内存提醒）
│   ├── shot-acp-workspace.png           # 左侧精简栏 + 内置 ACP 工作台实图
│   ├── shot-sidebar-popover.png         # 展开侧边栏 + 菜单栏弹出监控面板实图
│   └── shot-horizontal-bars.png         # 顶部/底部横向切换条实图
└── Sources/StageBar/
    ├── StageBarApp.swift                # 应用入口、主菜单、四向停靠面板、高内存贴边浮窗、ACP 工作台 / 偏好设置窗口与悬浮气泡
    ├── StageStore.swift                 # 全局状态管理、分档轮询调度、多舞台分组、分屏会话、高内存告警与 ACP 会话编排
    ├── Models.swift                     # 数据模型、分屏比例、多舞台分组、高内存提醒、外观 / 快捷键枚举与 UserDefaults 持久化
    ├── WindowController.swift           # LaunchServices 强力唤起、AX 窗口贴合、双窗并排分屏与 Space 探测
    ├── ProcessMonitor.swift             # libproc 进程树聚合（RAM / CPU）
    ├── HotKeyManager.swift              # Carbon 全局快捷键（修饰键方案可配置）
    ├── TransitionOverlayController.swift # 应用切换过场动画（窗口聚焦微光 / 四向小人拖入与汗珠烟尘粒子）
    ├── UpdateChecker.swift              # GitHub Releases 每小时静默检查 + 唤醒补查 + 应用内更新状态编排
    ├── AppUpdater.swift                 # 应用内自动更新：下载 / SHA-256 · Bundle ID · 签名校验 / 脱离式替换并重启
    ├── ACPDiscovery.swift               # 本机 ACP Agent CLI 扫描、实时握手探测与 AI App 分类
    ├── ACPClient.swift                  # 原生 Swift ACP v1 JSON-RPC 2.0 引擎
    └── Views/
        ├── SidebarView.swift            # 四向停靠条、弹簧高亮滑块、弹出监控面板与零延迟悬浮提示
        ├── StagePresetViews.swift       # 多舞台场景分组切换菜单、水平胶囊栏与设置页管理区块
        ├── MemoryAlertView.swift        # 高内存扛 RAM 砖块小人贴边提醒卡与四向定位计算
        ├── ACPWorkspaceView.swift       # 内置原生 ACP 多标签对话与权限审批容器
        ├── RunningDrawerView.swift       # 「全桌面运行中」横向抽屉与贴边定位
        ├── AppReorderSupport.swift       # 受管应用拖拽排序（载荷 / 落点代理 / 会话结束监测）
        ├── SettingsView.swift           # 偏好设置窗口（通用 / 快捷键 / 工作区 / ACP 代理）
        ├── UpdateControls.swift         # 偏好设置「版本」区块的应用内更新控件（主按钮 / 进度 / 失败重试）
        ├── Theme.swift                  # 浅色 / 深色 / 强调色自适应语义色
        └── AddAppSheet.swift            # 运行中 / 已安装应用选择器
```

---

## 开发与规划文档

欢迎贡献代码或使用 AI Coding Agent 协作开发，推荐按以下顺序阅读：
- [AGENTS.md](AGENTS.md) — 构建命令、工程约束、macOS 避坑记录与已否决方案
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 核心模块、ACP v1 协议与 `UserDefaults` 存储规范
- [docs/ROADMAP.md](docs/ROADMAP.md) — `v0.8.0+` 详细任务清单与验收标准
- [docs/APPLE_PRODUCT_REVIEW.md](docs/APPLE_PRODUCT_REVIEW.md) — Apple HIG 评审报告与 macOS 分发生态指南

---

## License

[MIT](LICENSE)
