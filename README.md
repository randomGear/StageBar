<p align="center">
  <img src="assets/icon.png" width="96" height="96" alt="StageBar Icon" />
</p>

<h1 align="center">StageBar</h1>

<p align="center">
  <strong>专为「订阅了多家 AI」的个人玩家打造的 macOS 原生多 Agent 协作中枢 & 四向停靠舞台</strong><br/>
  纯原生 Swift / AppKit / SwiftUI 打造 · <strong>零第三方依赖</strong> · MIT 开源
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-v0.10.0-5856D6?style=flat-square" alt="Version v0.10.0" />
  <img src="https://img.shields.io/badge/macOS-14.0%2B%20(Apple%20Silicon)-007AFF?style=flat-square&logo=apple" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-5.10%20%2F%206-F05138?style=flat-square&logo=swift" alt="Swift" />
  <img src="https://img.shields.io/badge/MCP%20%2B%20ACP%20v1-JSON--RPC%202.0-10A37F?style=flat-square" alt="MCP + ACP v1" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License MIT" /></a>
</p>

<p align="center">
  <img src="assets/stagebar-demo.gif" width="100%" alt="StageBar v0.10.0 原生应用多 AI 组队协作实录" />
</p>

<p align="center">
  🎬 <a href="assets/stagebar-v0.10.0-demo.mp4"><strong>观看 / 下载 1080p 原生应用实景演示视频 (MP4)</strong></a>
</p>

---

## 应用主题：当你同时订阅了好几家 AI，StageBar 帮你做什么？

如果你是同时订阅了好几家 AI 会员或 API 的个人重度玩家 / 独立开发者——比如手头同时有 **Claude（Claude Code）**、**ChatGPT / Codex**、**Gemini / Antigravity**、**Cursor / ZCode / MiniMax / Kimi**——你在 Mac 上一定遇到过这三个真实困境：

1. **订了好几家，平时却只能单开一家（其他额度吃灰，协同全靠「人肉复制粘贴」）**：
   你习惯在最顺手的一个桌面端聊需求，但想让一家擅长编码的写初版、另一家严谨的做交叉 Code Review、第三家补边界测试时，只能开一堆终端和客户端自己来回切窗口、粘 Diff、拷报错；
2. **各家 AI 客户端形态割裂，桌面窗口满天飞**：
   既有桌面 GUI 软件（Antigravity、Cursor、ZCode、Claude Desktop），又有终端 CLI Agent（`claude-agent-acp`、`codex-acp`、`agy`、`gemini`、`opencode`、`kimi`），散落在多个桌面（Spaces）来回滑屏打断思路；
3. **多开几家 AI 工具后，Electron 与后台子进程把 Mac 内存吃爆**：
   成串 Helper 进程静默挂在后台，很难一眼看清哪家工具占了多少真实物理内存并一键礼貌重启减负。

### 从实际应用体验出发：StageBar 如何把你的多家 AI 变成一支自动接力战队？

StageBar 是一个常驻在 Mac 屏幕边缘的纯原生轻量中枢，整个使用流程只分三步：

1. **第一步｜在「偏好设置 → AI 协作」盘点兵力、组队入池**：
   - **选定你的主控桌面（指挥端 Owner App）**：对你习惯聊需求的桌面软件（Antigravity / Gemini、ZCode、MiniMax Code 等）点一下「一键接入」，自动合并写入本地 MCP 配置；
   - **把你订阅的其他家 AI 收进 `ACP Agent Pool`**：自动扫描本机已装的各家 CLI（Claude Code、Antigravity CLI、Codex、Gemini CLI、OpenCode、Kimi、Goose），各自选最擅长的默认模型、单独设权限策略（如主力开发设 `⚡ 免审批`，审查设 `安全放行`），并套用**异构角色模板**（强制「禁止同一家 Agent / 同模型自己审自己」，真正发挥多家订阅交叉把关的价值）。
2. **第二步｜留在主控桌面说一句「启动 StageBar 模式」，后台各家 AI 自动接力**：
   - 你无需离开主控桌面 App，主控 AI 通过本地 `127.0.0.1:18421/mcp`（17 个标准工具 + SQLite `v9` 台账）自动拆单派发；
   - 打开 StageBar 原生 **「AI 协作台」单窗口**（`任务看板 DAG` / `ACP 会话` / `协作信箱` 三合一）：直观看到多家 AI 并发编码、异构审查抓 Bug 打回（琥珀色 `retry #1` 回环）、StageBar 后台自动唤醒下一家 AI 返工复审，全程零人工传话；随时可切到 `ACP 会话` 透视任意一家 AI 的思考流、工具调用或在线热切模型。
3. **第三步｜停靠栏红点召唤验收 + 四向零滑屏舞台管好你的所有窗口与内存**：
   - 平时 `58px` 超窄贴边栏极度克制，仅动态浮现正在干活的 AI 实例；后台多家 AI 达成共识或需人工拍板时，StageBar 按回环端口自动溯源，精准点亮你**主控桌面 App 图标右上角的未读红点**并响提示音（收件即自动消点）；
   - 同时把所有桌面 AI、浏览器、终端纳入**单页专注模式**、`58px ↔ 232px` 双向丝滑窗口伸缩、`⇧ + 点击` 双窗对照分屏与**高内存糯米小人提醒减负**。

```mermaid
flowchart LR
    Owner["你日常顺手的主控桌面 (Owner App)<br/>Antigravity / ZCode / Gemini / Cursor"]
    MCP["StageBar 本地协作中枢<br/>127.0.0.1:18421/mcp (17 工具)<br/>角色异构互斥 · SQLite v9 台账"]
    Pool["你订阅的多家 AI 执行池 (Pure ACP)<br/>Antigravity 编码 ⇄ Codex 单测 ⇄ Claude 审查<br/>后台多会话热复用 · 跨角色自动接力"]
    Stage["原生四向停靠舞台 & 三合一协作台<br/>主控 App 红点提醒 · DAG 看板 · 进程树减负"]

    Owner -- "一句「启动 StageBar 模式」<br/>拆单派活 / check_inbox 收件" --> MCP
    MCP -- "dispatch_task / 打回与自动接力" --> Pool
    Pool -- "异构交叉审查 / send_mail 回执" --> MCP
    MCP -- "libproc 端口溯源<br/>点亮主控 App 红点 + 提示音" --> Stage
    Stage -. "⌥2 – ⌥9 零滑屏瞬切 / ⇧ 双窗分屏" .-> Owner
```

---

## `v0.10.0` 重磅新增亮点

> 完整版本演进历史请参阅 [CHANGELOG.md](CHANGELOG.md)。

- **多 Agent 协作中枢 & 17 工具本地 MCP 总线**：内置零依赖 HTTP MCP 服务与 SQLite `v9` 台账；支持对 Antigravity / Gemini、ZCode、MiniMax Code **一键安全合并接入 MCP**，一句「启动 StageBar 模式」即可按**全局角色分工模板**（含读写独占与「禁止同 Agent / 同模型自己审自己」互斥护栏）开启多角色协作。
- **多项目多 Owner App 端口自动溯源 + 未读红点 / 提示音**：基于 `Darwin/libproc` 回环源端口确定性识别调用 MCP 的宿主 `.app`，多项目并行时精准点亮对应桌面 Owner App 右上角红点，收件后自动消点。
- **100% 纯 ACP 无头执行池 & 跨角色后台自动接力**：分层扫描本机 ACP CLI 并支持自定义接入、连通性握手自检、在线模型探测与热切、30 分钟热会话保活、执行轨迹与 `stderr` 落盘；上游角色流转后后台自动唤醒下一棒，并支持**全局 + 单 Agent 独立权限策略**（`人工审批` / `安全放行` / `⚡ 免审批`）。
- **三合一统一「AI 协作台」窗口 & 心跳隔离性能优化**：将 **DAG 任务看板（运行时执行拓扑图 + 琥珀色 `retry #N` 返工回环 + `Intervene` 人工介入）**、**项目树 ACP 会话**、**协作信箱** 合一并自动贴合剩余工作区；通过 `AgentMailFeed` 心跳隔离与后台世代快照读库实现丝滑响应。
- **五幕微缩动画导览剧场、方向键「松开即切」与双向丝滑伸缩**：偏好设置「通用」页新增 5 幕实时微缩动画剧场；新增 `⌥⇧ + 方向键` 松开即切与图标左下角 `1 – 9` 槽位号；升级方向感知 AX 缩放引擎，切换 `58px ↔ 232px` 时 Electron 与原生窗口双向丝滑跟随。
- **实验性只读桌面感知底座（`/desktop-mcp` P0-A）**：独立 `0600` Bearer Token 鉴权与硬编码隐私黑名单，提供窗口列表、无障碍可交互控件摘要与 `ScreenCaptureKit` 无阴影后台单窗截屏元信息。

---

## 核心功能详解

### 一、多 Agent 协作台与本地 MCP 总线（`127.0.0.1:18421`）

- **一句话启动协作模式（`start_stagebar_mode`）**：
  - 偏好设置「AI 协作」Tab 支持对 ZCode、Antigravity / Gemini、MiniMax Code **一键安全合并写入本地 MCP 配置**（自动 `.stagebar.bak` 备份，支持一键无痕移除）；
  - 在任意接入 MCP 的主控 AI 对话中说**「启动 StageBar 模式」**，即可自动加载编排规范、初始化当前目录项目并套用默认角色分工模板（如 `developer → Antigravity CLI`、`reviewer → Claude Code`）。
- **纯 ACP 无头多会话调度与后台自动接力**：
  - `dispatch_task` 在后台按 `(project, role, agent_id)` 拉起或热复用长驻 ACP 会话（30 分钟空闲自动回收内存，默认无固定墙钟误杀，内置滑动无活性看门狗与实时心跳落盘）；
  - 当前角色调用 `update_task` 把任务推进或打回给下一个已绑定 ACP 的角色（且前置 `depends_on` 依赖已满足）时，StageBar **后台自动接力唤醒下一棒**；遇到打回次数超限自动熔断为 `needs_human` 并发信通知 `owner`。
- **多 Owner App 确定性溯源与未读红点**：
  - 基于 Darwin `libproc`（`PROC_PIDFDSOCKETINFO`）根据本地 MCP 客户端回环端口自动溯源到最外层 `.app` Bundle ID（自动排除 StageBar 自身派生的无头子进程）；
  - 支持多个项目绑定不同 Owner App 并行推进：后台回执到达时在停靠栏对应 Owner App 图标右上角亮起**未读数字红点**并播放系统提示音；Owner 调用 `check_inbox` 后红点自动消除。
- **三合一统一「AI 协作台」窗口**（自动贴合剩余工作区，与停靠栏联动伸缩、绝不自遮挡）：
  1. **任务看板（执行驱动 DAG 拓扑图）**：无硬编码死流程，按实际事件实时绘制**父子任务分叉并发（`spawn`）**、**前置依赖汇合（`depends_on`）**、**阶段推进与打回返工琥珀色回环（`retry #N`）**；支持点击节点筛选活动时间线、查看无头 ACP 实时执行轨迹与 `stderr` 诊断横幅，以及对熔断任务一键人工介入恢复（`Intervene`）。
  2. **ACP 会话工作台**：按「项目 → 角色实例」层级树组织会话，支持流式回复、折叠思考过程、工具调用卡片、在线探测并热切换模型、手动补发指令，以及**全局 + 单 Agent 独立权限策略**（`人工审批` / `安全放行` / `⚡ 免审批`）。
  3. **协作信箱（动态 / 协作单双视图）**：完整保留多角色时序上下文、按角色与方向筛选、代码安全型行内 Markdown 渲染，以及面向 `owner`（切到对应桌面 App 并复制单行收件指令）或面向 ACP 角色（直达内置会话）的「去收件 / 去处理」按钮。
- **停靠栏「AI 协作」速览浮层 & 低噪活跃态 ACP 侧边栏**：
  - 左键点击停靠栏协作按钮弹出无焦点抢占的速览浮层，置顶展示当前项目 `owner` 待收件数与各 ACP 角色的实时四态（`空闲` / `运行中` / `待审批` / `异常`）；
  - 停靠栏顶部的 `ACP 工作台 (⌥1)` 子列表**仅动态展示运行中、待审批或异常的实例**（空闲自动隐藏不刷屏）：`232px` 展开态展示「项目名 + 角色胶囊 + Agent · 状态 · 内存」，`58px` 精简态展示角色短角标（`DEV` / `REV` / `QA` / 橙色 `!`）与单行项目名。

#### 分层扫描与可配置 ACP Agent Pool

第 1 层只读扫描本机环境（兼容 Homebrew、`nvm`、`bun`、`cargo`、`~/.local/bin` 等路径），第 2 层由用户按需加入全局 `Agent Pool`，支持**一键连通性握手自检**、**默认模型选择**、**单 Agent 独立权限策略**及**手动添加自定义 ACP CLI**：

| 内置支持 Agent | 探测命令 / 桥接方式 | 默认启动参数 |
| :--- | :--- | :--- |
| **Antigravity CLI** | `agy` | `acp` |
| **Claude Code** | `claude-agent-acp` / `claude-code-acp`（或检测到 `claude` 时自动桥接） | *(按可执行项自动匹配)* |
| **OpenCode** | `opencode` | `acp` |
| **Gemini CLI** | `gemini` | `--acp` |
| **Codex CLI** | `codex-acp` | *(无)* |
| **Goose** | `goose` | `acp` |
| **Kimi CLI** | `kimi` | `acp` |

#### 本地 `/mcp` 暴露的 17 个标准 MCP 工具速查

| 分类 | 工具名 | 核心职责 |
| :--- | :--- | :--- |
| **编排入口与模板** | `start_stagebar_mode` | 一键获取 Owner 编排规范、当前项目态势与全局默认角色模板 |
| | `manage_role_templates` | 查询、创建 / 更新、删除全局角色分工模板，或指定默认模板 |
| | `configure_project` | 建项目、绑定目录、按角色映射物理 Agent、配置读写权限与互斥规则（支持热切换） |
| | `start_project_roles` | 按项目配置一键拉起或复用指定 / 全部 ACP 角色会话实例（支持指定模型与首轮指令） |
| **Agent 池与模型** | `list_agents` | 查询全局物理 Agent Pool（通道、在线 / 忙碌状态、默认模型、已验证能力标签） |
| | `verify_agent` | 对指定 ACP Agent 执行真实 JSON-RPC `initialize` 连通性握手自检并持久化能力标签 |
| | `list_agent_models` | 探测并返回指定 ACP Agent 支持的可选模型清单、当前默认模型与切换机制 |
| **任务台账与调度** | `update_task` | 创建任务（支持 `parent_task_id` 父子拆单与 `depends_on` 依赖）或推进 / 打回 / 改派 / 上报测试 / 结单（乐观锁 + 超限自动熔断 + 事务联动发信） |
| | `query_tasks` | 查看项目任务看板全局统计，或拉取单任务完整事件流与运行时 DAG 拓扑图（`include_graph`） |
| | `dispatch_task` | 将任务异步派发给目标角色的后台无头 ACP 执行器运行（支持续聊复用与自动接力） |
| | `cancel_dispatch` | 立即中断运行中或握手中的无头派发任务 |
| **角色信箱通信** | `register_session` | 注册 / 续期角色会话并自动完成 Owner App 端口溯源绑定 |
| | `send_mail` | 按 `(project, to_role)` 投递结构化协作邮件（自动创建或续接 `thread_id`） |
| | `check_inbox` | 拉取角色收件箱（`owner` 拉取时自动将未读转为已读并消除停靠栏图标红点） |
| | `read_thread` | 读取指定协作单的最新消息上下文 |
| | `ack_mail` | 收件角色确认接手（`read`）或办结（`done`）邮件 |
| | `list_project_status` | 查看所有或指定项目的角色概况、未读分布、活跃任务数与熔断计数 |

---

### 二、四向边缘停靠舞台与零滑屏专注工作区

![StageBar 左侧精简图标栏 + 内置 ACP 工作台](assets/shot-acp-workspace.png)

![StageBar 展开侧边栏与菜单栏弹出监控面板](assets/shot-sidebar-popover.png)

![StageBar 顶部与底部横向切换条](assets/shot-horizontal-bars.png)

- **五种停靠形态 + 精简 / 详情双模式**：
  - 单一动态方向按钮一键切换 **左侧 / 右侧 / 顶部 / 底部 / 菜单栏弹出**；
  - 左 / 右边缘：`58px` 精简纯图标条 ↔ `232px` 详情列表栏；顶 / 底边缘：`48px` 精简条 ↔ `58px` 详情条。
- **单页专注模式（默认开启） + 自动铺满与方向感知双向伸缩**：
  - 切换受管应用时自动隐藏其它受管后台窗口，自动退出系统原生全屏并铺满除 StageBar 以外的剩余屏幕区域；
  - 方向感知 AX 缩放引擎（向左 / 上扩展先移位后放大，向右 / 下收缩先缩小后移位 + 非阻塞双拍校准）：在 `58px` 精简模式与 `232px` 列表模式间切换时，Electron 与原生窗口均丝滑跟随伸缩、零边界夹紧；
  - 停靠栏顶部的铺满开关采用**实心带框（`rectangle.inset.filled`） / 空心虚线（`rectangle.dashed`）**双态图标，开闭状态一目了然。
- **`⇧ + 点击` 一键双窗并排分屏**：
  - 按住 `⇧ Shift` 点击（或右键菜单选择）另一个应用，即可将当前应用与目标应用按 `50/50`、`60/40` 或 `40/60` 并排贴合在剩余工作区内对照操作。
- **多舞台场景分组（Stage Presets）与拖拽排序**：
  - 按「工作 / 创作 / 日常」自定义多套舞台，一键整组切换应用列表与 `⌥1 ~ ⌥9` 快捷键槽位；支持直接在停靠栏拖拽应用图标实时让位排序。
- **修饰键 + 方向键「松开即切」与三角槽位角标**：
  - 按住修饰键（默认 `⌥⇧`，可在设置页改为 `⌃⌥` / `⌘⇧` 或关闭）配合方向键快速移动高亮预览，松开修饰键瞬间切到目标应用（按 `Esc` 取消）；应用图标统一采用「右上未读红点 + 右下低噪运行点 + 左下 `1 – 9` 槽位号」的不打架三角布局。
- **跨桌面（Space）探测、一键收拢与「全桌面运行中」横向抽屉**：
  - 自动探测落在其它桌面或系统独立全屏空间的应用，支持一键礼貌重启收拢回当前桌面；
  - 停靠栏末端保留 **1 格「全桌面运行中」折叠入口**（含异屏橙色角标提示），点击横向滑出双列抽屉，随时将 Spotlight / Dock 打开的未托管软件「`+ 接管`」进主列表、收拢或忽略。
- **双风格过场动画 & 五幕微缩动画导览剧场**：
  - 默认提供免权限、零延迟的**「窗口聚焦微光」**；授权屏幕录制后可开启**「四向小人拖入」**（6 帧星标蓝帽糯米小人狂蹬冒汗把新窗口顺着停靠方向拖入，落位后擦汗退场，支持 `0.5× ~ 2.0×` 速度调节）；
  - 偏好设置「通用」页顶部内置 **5 幕原生 SwiftUI 实时微缩动画剧场**，直观演示并联动核心功能。

---

### 三、进程树级资源监控与高内存小人减负

- **进程树级物理内存与 CPU 聚合**：基于 `libproc`（`ri_phys_footprint`）遍历子进程树并按 `.app/` Bundle 路径前缀聚合全部 Helper 进程，内存读数与 macOS「活动监视器」一致；基于 `mach_timebase_info` 精确换算 Apple Silicon CPU 占用，并统计当日活跃使用时长。
- **高内存扛 RAM 砖块小人贴边提醒**：当受管或未托管应用持续超过内存警戒线（默认 `4.0 GB`，`1.0 ~ 16.0 GB` 可调）时，贴边弹出不抢焦点的双帧扛珊瑚红 RAM 砖块小人求救卡，支持一键礼貌重启释放内存或暂缓 30 分钟（设置页支持随时点击预览）。
- **锁屏 / 熄屏智能节能节拍（`MonitorCadence`）**：正常可见时 `2s` 采样；停靠栏隐藏且菜单栏设为「仅图标」时自动降频至 `10s`；熄屏或锁屏时**完全暂停轮询**并落盘今日时长，唤醒即刻恢复，严守 MacBook 续航礼仪。

---

### 四、实验性桌面感知 MCP（`/desktop-mcp`）与固定签名热更新

- **只读桌面感知端点 `/desktop-mcp`（P0-A 已内置，默认关闭）**：与 `/mcp` 同端口物理隔离异步路由，强制 `0600` 本地 Bearer Token（`~/.stagebar/desktop-mcp.token`）鉴权与硬编码隐私黑名单（自动屏蔽钥匙串、系统设置、密码管理器与 `AXSecureTextField` 密码内容），提供 `desktop_list_surfaces` 与 `desktop_observe`（窗口无障碍可交互控件摘要 + `ScreenCaptureKit` 去阴影后台窗口截屏元信息）。详见 [docs/AGENT_DESKTOP_MCP.md](docs/AGENT_DESKTOP_MCP.md)。
- **三道校验应用内自动更新 + 固定证书保权限**：每小时（含唤醒补查）静默检查 GitHub Releases；一键后台下载并严格核验 `SHA256SUMS.txt`、Bundle ID 与 `codesign` 签名身份；官方 Release 与本地推荐配置均使用固定证书 `StageBar Dev Signer`，**升级与重编译后无需在系统设置里重复勾选辅助功能与屏幕录制权限**。

---

## 快捷键与高频操作一览

| 快捷键 / 操作 | 作用 |
| :--- | :--- |
| `⌥1` | 打开协作台 **ACP 会话工作台**（优先自动定位到待审批会话；隐藏 ACP 入口时自动归还给第 1 个原生应用） |
| `⌥2` ~ `⌥9` | 全局秒切对应槽位的受管原生应用（并自动铺满剩余工作区） |
| `⌥⇧ + ↑↓ / ←→` | **方向键快速预览切换**：按住修饰键连按方向键选应用，松开修饰键即刻切换（`Esc` 取消） |
| `⇧ + 点击应用` | **一键双窗并排分屏**（支持 `50/50`、`60/40`、`40/60`） |
| `拖拽应用图标` | 在停靠栏内直接拖拽实时让位，调整应用排序与快捷键槽位 |
| `右键应用图标` | 切换到前台并铺满剩余区域、查看待处理协作、指定比例分屏、同步到其它舞台、收拢 / 重启 / 退出 |
| `⌥\`` | 全局隐藏 / 呼出 StageBar 停靠栏或菜单栏弹窗 |
| `⌘,` | 打开偏好设置窗口（通用 / 快捷键 / 工作区 / AI 协作） |

> `⌥` 与 `⌥⇧` 均可在「偏好设置 › 快捷键」中按习惯切换为其它修饰键方案或单独关闭，停靠栏角标会实时同步。

---

## 安装与部署

### 环境要求
- macOS 14.0+（Apple Silicon `arm64`）

### 方式一：一行命令一键安装（推荐）

自动下载最新 Release、校验 SHA-256、安装到 `/Applications/StageBar.app` 并清理隔离属性：

```bash
curl -fsSL https://raw.githubusercontent.com/randomGear/StageBar/main/install.sh | bash
```

### 方式二：下载 `.dmg` / `.zip` 安装包

前往 [GitHub Releases](https://github.com/randomGear/StageBar/releases/latest) 下载 `StageBar-vX.Y.Z-macos-arm64.dmg` 或 `.zip`，拖入 `/Applications`。

> 首次打开若遇到 macOS 未公证提示，在终端执行一次放行即可：
> ```bash
> xattr -cr /Applications/StageBar.app
> ```

### 方式三：从源码本地编译打包

需安装 Xcode Command Line Tools（内置 `swiftc` 与 `codesign`）：

```bash
git clone https://github.com/randomGear/StageBar.git
cd StageBar

# （可选，推荐做一次）生成固定自签名证书 StageBar Dev Signer，此后重编译不丢辅助功能 / 屏幕录制权限
SIGN_P12_OUT=~/.stagebar-signing.p12 scripts/setup_signing_cert.sh

# 编译 arm64 release、打包 .app 并校验签名（约 10 秒，零第三方依赖）
./build_app.sh
open dist/StageBar.app
```

---

## 权限说明

- **应用切换 / 聚焦微光过场 / 进程树监控 / 高内存提醒 / 多舞台分组 / AI 协作台与本地 MCP / ACP 无头调度**：**零额外系统权限**，开箱即用。
- **自动铺满剩余工作区、随栏双向伸缩、`⇧ + 点击` 双窗分屏 & 退出原生全屏**：需授予一次 **系统设置 → 隐私与安全性 → 辅助功能**。
- **「四向小人拖入」过场动画 & `/desktop-mcp` 后台单窗截屏（均可选）**：需手动点击授权 **系统设置 → 隐私与安全性 → 屏幕录制**；未授权时过场自动降级为「窗口聚焦微光」，启动绝不主动弹窗。

---

## 项目结构

```text
StageBar/
├── CHANGELOG.md                           # 版本演进记录与发版说明（v0.7.x ~ v0.10.0）
├── AGENTS.md                              # AI Agent / 贡献者开发规范、发版流程与 macOS 避坑红线
├── Package.swift                          # SwiftPM 清单（仅供 IDE 索引，构建统一走 build_app.sh）
├── build_app.sh                           # arm64 release 编译、打包与签名校验唯一权威入口
├── package_release.sh                     # .dmg / .zip / SHA256SUMS.txt 发布产物打包脚本
├── install.sh                             # 终端一键安装脚本
├── scripts/
│   └── setup_signing_cert.sh              # 生成 10 年期固定自签名代码签名证书「StageBar Dev Signer」
├── docs/
│   ├── ARCHITECTURE.md                    # 全模块架构、SQLite v1~v9 演进、性能探针与状态持久化详解
│   ├── AGENT_DESKTOP_MCP.md               # 桌面感知与模拟点击 MCP（/desktop-mcp）分期架构规范
│   ├── ROADMAP.md                         # v0.8.0 ~ v1.0.0 版本演进记录与路线图
│   └── APPLE_PRODUCT_REVIEW.md            # Apple HIG 产品评审与 macOS 分发策略说明
├── assets/                                # 应用图标、菜单栏模板图标、星标蓝帽小人精灵图与界面实图
└── Sources/StageBar/
    ├── StageBarApp.swift                  # 应用入口、非激活停靠面板、抽屉/速览/高内存浮窗、协作台与设置窗口管理
    ├── StageStore.swift                   # @MainActor 全局状态中心、节能轮询、多舞台、分屏与 AI 协作编排
    ├── Models.swift                       # 核心领域模型、外观枚举、开机自启与 AppStorage（UserDefaults 持久化）
    ├── WindowController.swift             # 强力应用切换、方向感知 AX 窗口伸缩、双窗分屏与跨 Space 探测收拢
    ├── ProcessMonitor.swift               # Darwin/libproc 进程树物理内存与 Apple Silicon CPU 聚合
    ├── HotKeyManager.swift                # Carbon 全局槽位热键与修饰键动态重注册
    ├── ArrowQuickSwitch.swift             # 修饰键 + 方向键「松开即切」快速预览切换逻辑与按键释放监听
    ├── TransitionOverlayController.swift  # 窗口聚焦微光 + ScreenCaptureKit 四向糯米小人拖入过场引擎
    ├── UpdateChecker.swift & AppUpdater.swift # GitHub Releases 静默检查、三道校验与脱离式应用内热更新
    ├── ACPDiscovery.swift & ACPClient.swift   # 本机 ACP CLI 扫描、模型探测与原生 ACP v1 JSON-RPC 2.0 客户端
    ├── AgentMailModels.swift & AgentMailStore.swift # 协作信箱数据模型与 SQLite（WAL）高性能存储底座
    ├── AgentCollaborationModels.swift & AgentCollaborationStore.swift # 协作框架模型、DAG 规则、角色模板与 SQLite v1~v9 迁移
    ├── AgentProtocol.swift & AgentImplementations.swift # 纯 ACP 执行池协议抽象与 AgentRegistry
    ├── TaskDispatchStore.swift & HeadlessACPRunner.swift # 无头 ACP 多会话池调度、权限评估护栏、心跳轨迹与后台自动接力
    ├── AgentMCPServer.swift & AgentMCPServer+Collaboration.swift # 本地 HTTP MCP 服务（17 个 /mcp 工具 + Owner 编排 Prompt）
    ├── AgentMCPConfigInstaller.swift      # 指挥端桌面 AI 工具 MCP 配置安全合并与无痕卸载器
    ├── OwnerAppResolver.swift             # 基于 libproc 端口溯源的多项目多 Owner App 自动识别器
    ├── TaskExecutionGraph.swift & TaskBoardSnapshot.swift # 运行时 DAG 执行图分层布局算法与后台快照加载
    ├── CollabPerfProbe.swift              # 协作台主线程 / 数据库零开销性能打点探针
    ├── DesktopSurfaceBackend.swift & MacOSDesktopSurface.swift & DesktopMCPService.swift # /desktop-mcp 只读桌面感知底座
    └── Views/
        ├── SidebarView.swift              # 四向停靠栏（精简/展开）、菜单栏弹窗、运行态项目 ACP 子项与悬浮气泡
        ├── FeatureGuideView.swift         # 偏好设置「通用」页顶部的五幕原生 SwiftUI 微缩动画导览剧场
        ├── SettingsView.swift & AICollaborationSettingsView.swift # 4-Tab 偏好设置与统一 AI 协作配置中心
        ├── AgentPoolManagerView.swift & AgentPoolPickerView.swift # 分层 ACP Agent Pool 管理、连通性测试、默认模型与权限策略选择器
        ├── AgentMailWindowView.swift & AgentMailWindowState.swift # 三合一协作台单窗口容器与心跳隔离订阅源 AgentMailFeed
        ├── TaskBoardView.swift & TaskBoardColumns.swift & TaskBoardDetail.swift & TaskExecutionGraphView.swift # DAG 任务看板与执行图画布
        ├── ACPWorkspaceView.swift         # 按项目分层的原生 ACP 会话树、工具卡片、模型热切与交互审批面板
        ├── AgentCollaborationOverviewView.swift # 停靠栏「AI 协作」无焦点速览浮层
        ├── AgentMailListViews.swift & MailDispatchViews.swift # 协作信箱双视图列表、筛选胶囊与「去收件 / 去处理」控件
        ├── RunningDrawerView.swift        # 「全桌面运行中」横向抽屉与四向贴边定位
        ├── StagePresetViews.swift         # 多舞台场景分组切换菜单与管理视图
        ├── MemoryAlertView.swift          # 高内存扛 RAM 砖块小人提醒卡片
        ├── StageAppIconBadge.swift & IconBadges.swift # 应用图标三角布局（右上未读红点 + 右下状态点 + 左下槽位号）
        ├── AppReorderSupport.swift        # 停靠栏拖拽排序支持
        ├── UpdateControls.swift           # 应用内更新状态与进度控件
        ├── AddAppSheet.swift              # 运行中 / 已安装应用添加选择器
        └── Theme.swift                    # 浅色 / 深色 / 系统强调色自适应语义调色板
```

---

## 文档导航

- [CHANGELOG.md](CHANGELOG.md) — `v0.7.x ~ v0.10.0` 版本更新日志与完整发版说明
- [AGENTS.md](AGENTS.md) — 开发者与 AI Agent 协作指南、构建 / 签名 / 发版命令与 macOS 实战避坑红线
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 核心子系统架构、SQLite `user_version 1~9` 演进、性能优化实测与协议细节
- [docs/AGENT_DESKTOP_MCP.md](docs/AGENT_DESKTOP_MCP.md) — `/desktop-mcp` 桌面感知与模拟点击分期设计规范
- [docs/ROADMAP.md](docs/ROADMAP.md) — `v0.8.0 ~ v1.0.0` 迭代里程碑与完成状态
- [docs/APPLE_PRODUCT_REVIEW.md](docs/APPLE_PRODUCT_REVIEW.md) — Apple HIG 产品评审与开源分发策略

---

## License

[MIT](LICENSE)
