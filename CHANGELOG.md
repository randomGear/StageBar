# Changelog

StageBar 所有重要版本的演进记录与发版说明均维护于本文件。  
项目遵循语义化版本规范，采用 **100% 纯原生 Swift（零第三方依赖、零私有 API）** 构建并以 [MIT License](LICENSE) 开源。

---

## [v0.10.0] — 2026-12-14（Build 18）

> **里程碑主题：专为「订阅了多家 AI」的个人玩家打造的 macOS 原生多 Agent 协作中枢 & 四向停靠舞台**  
> 🎬 **原生应用实景演示**：[1080p 高清视频 (MP4)](assets/stagebar-v0.10.0-demo.mp4) · [动态预览图 (GIF)](assets/stagebar-demo.gif)

在 `v0.10.0` 中，StageBar 围绕一个极其明确的个人玩家场景完成了全面重构（新增与升级逾 3 万行纯原生 Swift 代码，SQLite 协作账本演进至 `PRAGMA user_version = 9`）：**当你同时订阅了多家 AI（Claude、ChatGPT/Codex、Gemini/Antigravity、Cursor/ZCode、MiniMax/Kimi 等），如何不再当「人肉复制粘贴传话筒」，而是让多家 AI 在你的 Mac 上各展所长、异构交叉把关、后台自动接力？**

### 🌟 应用主题与产品视角

1. **面向「多家 AI 订阅玩家」的组队协同体验**：
   - **一步纳管手头所有 AI 订阅**：在 `偏好设置 ⌘, → AI 协作` 中，将日常最顺手的桌面软件一键设为**指挥端（Owner App）**，同时把本机已装的各家 AI CLI（`claude-agent-acp`、`agy`、`codex-acp`、`gemini`、`opencode`、`kimi`、`goose`）收进统一的 **ACP Agent Pool**，各自配置最擅长的模型与独立权限策略；
   - **异构分工与后台自动接力**：通过全局**角色分工模板**强制「禁止同 Agent / 同模型自己审自己」（例如让一家主力写代码、另一家补测试、让 Claude 独立做 Code Review），一句「启动 StageBar 模式」后全程后台自动流转接力，做完精准点亮主控桌面 App 右上角的**未读红点**并播放提示音。
2. **原生 macOS 舞台秩序与视觉主题**：
   - **四向零滑屏窗口舞台 + 进程树内存治理**：多开几家桌面 AI 与浏览器也不乱——`58px ↔ 232px` 双向丝滑窗口伸缩、单页专注自动清场、`⇧ + 点击` 双窗并排分屏，配合 `libproc` 进程树监控与高内存糯米小人一键礼貌重启减负；
   - **自适应毛玻璃外观与星标蓝帽糯米小人（`Theme.swift`）**：完整支持跟随系统 / 浅色 / 深色与 8 种系统强调色动态反算，三合一「AI 协作台」与新版偏好设置统一无边框毛玻璃顶栏，内置 5 幕原生微缩动画导览剧场。

### ✨ 新增内容（What's New）

#### 1. 多 Agent 协作中枢与本地 17 工具 MCP 总线（`127.0.0.1:18421/mcp`）
- **零依赖本地 HTTP MCP 服务**：基于 `Network.NWListener` 实现仅绑定 `127.0.0.1` 的高性能 HTTP/1.1 Streamable MCP Server，内置严格的 `Origin`、`Host`、`Sec-Fetch-Site`、`Referer` 与 `Content-Type` 校验，阻断浏览器跨站盲写与 DNS 重绑定攻击。
- **17 个标准 MCP 工具闭环**：
  - **一句话编排与角色模板（4 个）**：`start_stagebar_mode`（配合 `stagebar_owner_mode` Prompt 一键下发 Owner 编排规范、当前项目态势与默认角色分工）、`manage_role_templates`（全局角色分工模板增删改查与默认设置）、`configure_project`（建项目、绑定角色与读写权限、强制「禁止同 Agent / 同模型自己审自己」双向互斥规则）、`start_project_roles`（一键预热拉起/复用项目全部或指定 ACP 角色会话）；
  - **Agent 池与模型探测（3 个）**：`list_agents`、`verify_agent`（真实 JSON-RPC `initialize` 握手自检并持久化能力标签）、`list_agent_models`（在线探测可选模型清单与默认模型）；
  - **DAG 任务台账与无头调度（4 个）**：`update_task`（支持父子任务拆单 `parent_task_id`、前置依赖 `depends_on`、乐观锁版本控制、打回上限自动熔断 `needs_human` 及同事务联动发信）、`query_tasks`（看板统计与 `include_graph` 运行时 DAG 拓扑输出）、`dispatch_task`、`cancel_dispatch`；
  - **结构化角色信箱（6 个）**：`register_session`、`send_mail`、`check_inbox`、`read_thread`、`ack_mail`、`list_project_status`。
- **指挥端桌面工具一键接入（`AgentMCPConfigInstaller`）**：偏好设置「AI 协作」页支持对 **Antigravity / Gemini**、**ZCode**、**MiniMax Code** 一键安全合并写入本地 MCP 配置（自动 `.stagebar.bak` 备份、改端口自动同步、一键无痕移除），并提供通用 JSON 配置与 Stdio 桥接片段。

#### 2. 多 Owner App 端口自动溯源 + 100% 纯 ACP 无头执行池
- **确定性多 Owner App 识别与红点/提示音（`OwnerAppResolver`）**：
  - 基于 Darwin `libproc`（`PROC_PIDFDSOCKETINFO` + `proc_pidpath`）由调用本地 MCP 的客户端回环源端口自动溯源到最外层宿主 `.app` Bundle ID（自动排除 StageBar 自身派生的无头子进程）；
  - 支持多个项目由不同桌面 Owner App 并行指挥：后台回执精准点亮对应项目的 Owner App 图标右上角红点并播放提示音；Owner 调用 `check_inbox` 拉取后自动消红点。
- **分层 ACP Agent Pool（`ACPDiscovery` + `AgentPoolManagerView`）**：
  - 自动只读扫描本机 `agy`（Antigravity CLI）、`claude-agent-acp` / `claude-code-acp`、`opencode`、`gemini`、`codex-acp`、`goose`、`kimi`，按需加入全局 `Agent Pool`，并支持手动添加自定义 ACP CLI（名称、绝对可执行路径与参数校验守卫 `AgentCommandPathGuard`）。
- **热保活无头调度与跨角色后台自动接力（`HeadlessACPRunner` + `TaskDispatchStore`）**：
  - 按 `(project, role, agent_id)` 维护后台 ACP 会话池（30 分钟空闲自动回收、默认无硬墙钟误杀、内置滑动无活性看门狗、实时持久化工具调用轨迹 `execution_log` 与 `stderr_tail`）；
  - 当前角色调 `update_task` 将任务流转给下一棒 ACP 角色且依赖齐备时，StageBar **后台自动接力唤醒下一角色**；熔断、异常或需确认时自动转交 `owner`。
- **全局 + 单 Agent 独立权限策略（`HeadlessPermissionEvaluator`）**：
  - 支持全局默认与单 Agent 独立覆盖三档权限：`人工审批`、`安全放行`（严格校验工作区 symlink 边界，安全放行 `/tmp` 读写与闭合 Heredoc 写文件语法）与 `⚡ 免审批`（热切换即时生效）。

#### 3. 三合一统一「AI 协作台」窗口与性能优化
- **单窗口三视图合一（自动贴合 `remainingWorkspaceRect()`，与停靠栏联动伸缩不自遮挡）**：
  1. **任务看板（运行时 DAG 执行图）**：基于 `Canvas` 贝塞尔曲线与确定性分层布局算法（`TaskGraphLayout`）动态绘制父子并发分叉、依赖汇合等待环、正向流转与琥珀色 `retry #N` 打回回环；支持点击节点筛选事件流、展开顶部无头执行诊断横幅与 `Intervene` 人工介入恢复；
  2. **ACP 会话工作台**：按「项目 → 角色会话」层级树管理，支持流式思考/回复、工具调用卡片、在线热切模型、手动补发指令、交互式权限审批卡与子进程树 RAM/CPU 胶囊；
  3. **协作信箱（动态 / 协作单双视图）**：支持按角色与方向（交给它 / 它发起 / 全部）筛选、代码友好的安全行内 Markdown 渲染（`MailMarkdown`，保护 `__init__.py`、路径与泛型不被误改写），以及一键「去收件 / 去处理」。
- **心跳隔离与零主线程阻塞读库**：新增 `AgentMailFeed` 阻断 `2s` 资源监控心跳冲刷协作台视图树；所有看板与信箱 SQLite 读取全面迁入后台世代队列（`TaskBoardSnapshot`），协作数据重置强制先执行 `VACUUM INTO` 生成 `0600` 安全备份快照。

#### 4. 四向工作区交互、快捷键与引导体验升级
- **五幕原生微缩动画导览剧场（`FeatureGuideView`）**：偏好设置「通用」页顶部内置 5 幕纯 SwiftUI 实时动画（`专注舞台` 实时联动专注开关、`⇧ 双窗分屏`、`跨桌面收拢`、`快切与 6 帧糯米小人拖窗过场`、`多 Owner 红点收件与纯 ACP 后台接力`），自动适配系统「减弱动态效果」。
- **修饰键 + 方向键「松开即切」（`ArrowQuickSwitch`）**：按住 `⌥⇧`（可切换为 `⌃⌥` / `⌘⇧` 或关闭）配合方向键快速移动高亮预览，松开修饰键瞬间切入目标应用（`Esc` 取消）；应用图标支持三角角标布局（右上未读红点 + 右下运行状态点 + 左下透明 `1 – 9` 槽位号）。
- **方向感知 AX 窗口双向丝滑伸缩**：切换停靠栏精简（`58px`）与展开（`232px`）模式或切换停靠方向时，按窗口位移方向自动切换 `AXSize ↔ AXPosition` 双拍校准顺序，消除 Electron / Chromium 窗口贴边夹死问题。
- **低噪活跃态侧边栏 ACP 列表 &「AI 协作」速览浮层**：侧边栏顶部 `ACP 工作台` 子列表仅动态展示运行中、待审批或异常的角色实例（空闲自动隐藏）；点击停靠栏协作按钮弹出无焦点抢占的速览浮层。

#### 5. 实验性只读桌面感知底座（`/desktop-mcp` P0-A）
- 同端口独立异步串行端点 `/desktop-mcp`（默认关闭），强制 `~/.stagebar/desktop-mcp.token`（`0600` 权限，常量时间比对）Bearer 鉴权与硬编码隐私黑名单（自动过滤钥匙串、系统设置、密码管理器及 `AXSecureTextField` 密码值），提供 `desktop_list_surfaces` 与 `desktop_observe`（无障碍控件摘要 + `ScreenCaptureKit` 去阴影后台单窗截屏元信息）。

---

## [v0.9.0] — 2026-12-06（Build 16）

- **双风格应用切换过场动画**：新增免权限零延迟「窗口聚焦微光（`focusGlow`）」与 `ScreenCaptureKit` 四向「小人拖入（`mascotPull`，6 帧狂蹬冒汗 + `0.5× ~ 2.0×` 速度滑块 + 落位擦汗退场）」。
- **`⇧ + 点击` 一键双窗并排分屏**：将当前应用与目标应用按 `50/50`、`60/40` 或 `40/60` 并排贴合在剩余工作区内，双窗互点保持半屏边界。
- **多舞台场景分组（Stage Presets）**：按「默认 / 工作 / 创作 / 日常」自定义多套应用列表与 `⌥1 ~ ⌥9` 快捷键槽位，支持一键整组秒切。
- **高内存扛 RAM 砖块小人提醒**：应用持续超内存阈值（`1 ~ 16 GB` 可调）时贴边弹出不抢焦点的双帧小人提醒卡，支持一键礼貌重启减负与 30 分钟暂缓。
- **停靠栏弹簧滑块与细节打磨**：新增 `matchedGeometryEffect` 弹簧高亮滑块与轻柔按压反馈；支持隐藏侧边栏 ACP 入口并将 `⌥1` 自动归还给首个原生应用。

---

## [v0.8.0] — 2026-12-05（Build 15）

- **浅色 / 深色模式与系统强调色完整适配**：清零硬编码黑白配色，建立 `Views/Theme.swift` 动态语义调色板。
- **标准 `⌘,` 偏好设置窗口**：支持 `SMAppService` 开机自启、全局快捷键修饰键自定义（`⌥` / `⌃` / `⌘⇧` / 关闭）与刘海屏三档菜单栏显示模式。
- **「全桌面运行中」横向抽屉**：停靠栏末端保留 1 格折叠入口（带异屏橙色角标），横向滑出双列抽屉一键接管、切换、收拢或忽略未托管应用。
- **停靠栏拖拽排序**：支持直接拖拽受管应用图标实时让位调整顺序与快捷键槽位。
- **锁屏 / 熄屏智能节能节拍（`MonitorCadence`）**：实现 `2s → 10s → 完全暂停` 三档自适应轮询。
- **固定自签名证书与应用内三道校验热更新**：提供 `StageBar Dev Signer` 证书脚本保留辅助功能/屏幕录制 TCC 授权，内置 GitHub Releases 自动下载、SHA-256 / Bundle ID / 签名核验与脱离式替换重启。

---

## [v0.7.x] — 2026-12-04

- 初版四向边缘停靠栏（左 / 右 / 顶 / 底 / 菜单栏弹窗）、`AXUIElement` 剩余工作区自动避让、跨桌面（Space）探测与礼貌重启收拢、`libproc` 进程树物理内存与 CPU 监控、内置原生 ACP v1 客户端工作台、萌系小人品牌图标与 `install.sh` 一键安装脚本。
