import Darwin
import Foundation
import OSLog

// MARK: - Phase 2：ACP 无头子 Agent 调度器与纯规则
//
// 不依赖 SwiftUI / MainActor：全部进程通信与会话状态机运行在独立串行 `runnerQueue`，
// 既不会阻塞 `/mcp` 的 `serverQueue`，也不会抢占前台焦点或弹出 `ACPWorkspaceView`。

private let headlessACPLogger = Logger(subsystem: "com.stagebar.app", category: "HeadlessACP")

// MARK: - 1. 首轮 Prompt 拼装（纯函数）

enum HeadlessPromptComposer {
    static func compose(prepared: PreparedTaskDispatch) -> String {
        let project = prepared.project
        let task = prepared.task
        let role = prepared.roleRecord
        let dispatch = prepared.dispatch

        var lines: [String] = [
            "你正在 StageBar 无头协作模式中作为项目「\(project.displayName)」的「\(dispatch.role)」执行任务，请严格在项目目录内工作，不要跳出工作区。",
            "",
            "## 任务上下文",
            "- project_id: \(project.id)",
            "- project_name: \(project.displayName)",
            "- root_path: \(dispatch.cwd)",
            "- role: \(dispatch.role)",
            "- permission_mode: \(role.permissionMode.rawValue)",
            "- task_id: \(task.taskID)",
            "- title: \(task.title)",
            "- stage: \(task.stage)",
            "- version: \(task.version)"
        ]
        if let threadID = task.threadID, !threadID.isEmpty {
            lines.append("- thread_id: \(threadID)")
        }
        if !role.responsibility.isEmpty {
            lines.append("- role_responsibility: \(role.responsibility)")
        }
        if !task.description.isEmpty {
            lines.append("")
            lines.append("## 任务说明")
            lines.append(task.description)
        }
        if !dispatch.instruction.isEmpty {
            lines.append("")
            lines.append("## 调度补充指令")
            lines.append(dispatch.instruction)
        }
        lines.append("")
        lines.append("## 必须遵守的协作协议（通过 stagebar-mail MCP）")
        lines.append("1. 开始前先调用 `register_session(project: \"\(project.id)\", role: \"\(dispatch.role)\")` 与 `query_tasks(project: \"\(project.id)\", task_id: \"\(task.taskID)\")`"
            + (task.threadID.map { "，并用 `read_thread(project: \"\(project.id)\", thread_id: \"\($0)\")` 查看完整上下文" } ?? "")
            + "。")
        lines.append("2. 严格在 `\(dispatch.cwd)` 内完成任务，不修改工作区外文件，不执行破坏性/越权命令。")
        lines.append("3. 完成工作、需要流转/打回或上报测试结果时，**必须**调用 `update_task`（传入 `project: \"\(project.id)\"`、`task_id: \"\(task.taskID)\"`、`from_role: \"\(dispatch.role)\"`、`expected_version: \(task.version)` 等）回写最新状态；若未更新即结束回合，StageBar 会自动将任务转为 `needs_human`。")
        lines.append("4. 对你处理过的协作单消息调用 `ack_mail(status: \"done\")`。")
        return lines.joined(separator: "\n")
    }
}

// MARK: - 2. 无头权限策略评估（纯函数）

enum HeadlessPermissionEvaluator {
    enum Decision: Equatable, Sendable {
        case allow(optionID: String)
        case block(reason: String)
    }

    /// 评估一次 `session/request_permission` 请求。
    static func evaluate(
        policy: HeadlessPermissionPolicy,
        rootPath: String,
        rolePermissionMode: RolePermissionMode,
        toolCall: [String: Any],
        options: [ACPPermissionOption]
    ) -> Decision {
        let title = ((toolCall["title"] as? String) ?? (toolCall["name"] as? String) ?? "未知操作")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let allowOption = selectAllowOption(from: options, preferAlways: policy == .autoAll)

        switch policy {
        case .askHuman:
            return .block(reason: "策略为 ask_human，拦截权限请求「\(title)」等待人工审批")

        case .autoAll:
            guard let allowOption else {
                return .block(reason: "权限请求「\(title)」没有可放行选项（allow）")
            }
            return .allow(optionID: allowOption.optionId)

        case .autoSafe:
            guard let allowOption else {
                return .block(reason: "权限请求「\(title)」没有可放行选项（allow）")
            }
            if let violation = autoSafeViolation(
                rootPath: rootPath,
                rolePermissionMode: rolePermissionMode,
                toolCall: toolCall,
                title: title
            ) {
                return .block(reason: violation)
            }
            return .allow(optionID: allowOption.optionId)
        }
    }

    /// 严格挑选放行选项：默认优先 `allow_once`（`preferAlways` 为真即 `auto_all` 全自动模式时优先 `allow_always`，减少后续重复询问），绝不误选 `reject*` / `deny*`。
    static func selectAllowOption(from options: [ACPPermissionOption], preferAlways: Bool = false) -> ACPPermissionOption? {
        func isAllow(_ opt: ACPPermissionOption) -> Bool {
            let k = opt.kind.lowercased()
            let id = opt.optionId.lowercased()
            if k.contains("reject") || k.contains("deny") || id.contains("reject") || id.contains("deny") {
                return false
            }
            return k.contains("allow") || id.contains("allow") || id == "approve" || id == "yes"
        }
        let allowed = options.filter(isAllow)
        if preferAlways,
           let always = allowed.first(where: { $0.kind.lowercased().contains("always") || $0.optionId.lowercased().contains("always") }) {
            return always
        }
        if let once = allowed.first(where: { $0.kind.lowercased().contains("once") || $0.optionId.lowercased().contains("once") }) {
            return once
        }
        return allowed.first
    }

    /// 判断路径在解析全部符号链接后是否严格位于系统安全临时目录（无头测试 / Chrome CDP / Swift 模块缓存常读写 `/tmp` 与 `$TMPDIR`）。
    static func isTemporaryScratchPath(_ rawPath: String) -> Bool {
        let expanded = (rawPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        return ACPWorkspaceFileAccess.isAllowedTemporaryPath(expanded)
    }

    /// 判断路径是否为标准系统工具、包管理器 CLI 或 `.app/Contents/MacOS/` 下的应用程序可执行二进制。
    static func isAllowedExecutableToolPath(_ candidatePath: String) -> Bool {
        let home = NSHomeDirectory()
        let allowedPrefixes = [
            "/bin/", "/usr/bin/", "/usr/sbin/", "/sbin/", "/usr/local/bin/",
            "/opt/homebrew/",
            "/Applications/Xcode.app/",
            home + "/.local/bin/",
            home + "/.bun/bin/",
            home + "/.cargo/bin/",
            home + "/.nvm/versions/node/"
        ]
        if allowedPrefixes.contains(where: { candidatePath.hasPrefix($0) }) {
            return true
        }
        // 允许调用标准应用包内的可执行程序（如无头 Chrome `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`），
        // 但不放行对 `/Applications` 根目录的任意文件访问。
        if (candidatePath.hasPrefix("/Applications/") || candidatePath.hasPrefix("/System/Applications/")),
           candidatePath.contains(".app/Contents/MacOS/"),
           !candidatePath.contains("..") {
            return true
        }
        return false
    }

    /// 引号与反斜杠转义感知的轻量 Shell 分词器：保留 `"..."` / `'...'` 内带空格的完整路径（如 `"/Applications/Google Chrome.app/..."`），
    /// 并在未加引号的空白或 shell 控制操作符（`;`、`|`、`&`、`(`、`)`、`<`、`>`）处切分。
    static func tokenizeShellWords(_ command: String) -> [String] {
        var words: [String] = []
        var current = ""
        var hasTokenChar = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var iterator = command.makeIterator()

        func flush() {
            if hasTokenChar && !current.isEmpty {
                words.append(current)
            }
            current.removeAll(keepingCapacity: true)
            hasTokenChar = false
        }

        while let ch = iterator.next() {
            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    current.append(ch)
                    hasTokenChar = true
                }
                continue
            }
            if inDoubleQuote {
                if ch == "\"" {
                    inDoubleQuote = false
                } else if ch == "\\" {
                    if let escaped = iterator.next() {
                        current.append(escaped)
                        hasTokenChar = true
                    }
                } else {
                    current.append(ch)
                    hasTokenChar = true
                }
                continue
            }

            if ch == "'" {
                inSingleQuote = true
                hasTokenChar = true
            } else if ch == "\"" {
                inDoubleQuote = true
                hasTokenChar = true
            } else if ch == "\\" {
                if let escaped = iterator.next() {
                    current.append(escaped)
                    hasTokenChar = true
                }
            } else if ch.isWhitespace || ch == ";" || ch == "|" || ch == "&" || ch == "(" || ch == ")" || ch == "<" || ch == ">" {
                flush()
            } else {
                current.append(ch)
                hasTokenChar = true
            }
        }
        flush()
        return words
    }

    /// 从单个分词结果中提取可能涉及本地文件系统的路径候选（支持直接路径、`--flag=/path`、`ENV=/path` 与 `file:///path`）。
    private static func extractPathCandidates(fromWord rawWord: String) -> [String] {
        let word = rawWord.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        guard !word.isEmpty else { return [] }

        var valuesToInspect: [String] = [word]
        if let eqIdx = word.firstIndex(of: "="), eqIdx > word.startIndex {
            let lhs = word[..<eqIdx]
            let rhs = String(word[word.index(after: eqIdx)...])
            let isFlagOrEnv = lhs.hasPrefix("-")
                || lhs.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
            if isFlagOrEnv && !rhs.isEmpty {
                valuesToInspect = [rhs]
            }
        }

        var candidates: [String] = []
        for val in valuesToInspect {
            if val.hasPrefix("file://") {
                let stripped = URL(string: val)?.path ?? String(val.dropFirst("file://".count))
                if stripped.hasPrefix("/") {
                    candidates.append(stripped)
                }
                continue
            }
            if val.contains("://") { continue }
            if val.hasPrefix("/") {
                candidates.append(val)
            } else if val.hasPrefix("~/") || val == "~" {
                candidates.append((val as NSString).expandingTildeInPath)
            } else if val.contains("../") || val == ".." {
                candidates.append(val)
            }
        }
        return candidates
    }

    private static func autoSafeViolation(
        rootPath: String,
        rolePermissionMode: RolePermissionMode,
        toolCall: [String: Any],
        title: String
    ) -> String? {
        let lowerTitle = title.lowercased()
        let lowerName = ((toolCall["name"] as? String) ?? "").lowercased()
        let lowerKind = ((toolCall["kind"] as? String) ?? "").lowercased()

        // 1. 提取所有路径参数并做 symlink-safe 工作区边界校验（放行真实路径位于系统临时目录 /tmp 与 $TMPDIR 的操作）
        let extractedPaths = extractPaths(from: toolCall)
        for path in extractedPaths {
            let expanded = (path as NSString).expandingTildeInPath
            if isTemporaryScratchPath(expanded) { continue }
            if case .failure(let err) = ACPWorkspaceFileAccess.resolveAllowedURL(for: expanded, within: rootPath) {
                return "auto_safe 拦截越界路径操作「\(title)」：\(err.localizedDescription)"
            }
        }

        // 2. read_only 角色禁止对项目工作区做写/编辑/删除类工具调用（仅当所有目标路径均位于安全临时目录时允许写临时测试探针）
        if rolePermissionMode == .readOnly {
            let isWriteTool = lowerKind == "edit" || lowerKind == "write" || lowerKind == "delete"
                || lowerName.contains("write") || lowerName.contains("edit") || lowerName.contains("delete")
                || lowerTitle.contains("write") || lowerTitle.contains("edit") || lowerTitle.contains("写入") || lowerTitle.contains("删除")
            if isWriteTool {
                let allInTemp = !extractedPaths.isEmpty && extractedPaths.allSatisfy { path in
                    isTemporaryScratchPath((path as NSString).expandingTildeInPath)
                }
                if !allInTemp {
                    return "auto_safe 拦截只读角色（read_only）的写操作「\(title)」"
                }
            }
        }

        // 3. 检查 Shell / 终端命令中的高危模式与越界路径引用
        let commands = extractCommands(from: toolCall)
        for command in commands {
            if let reason = dangerousCommandReason(command, rootPath: rootPath) {
                return "auto_safe 拦截高危或越界命令「\(title)」：\(reason)"
            }
        }

        return nil
    }

    /// 检查命令是否命中高危操作或显式引用工作区外敏感路径。
    static func dangerousCommandReason(_ rawCommand: String, rootPath: String) -> String? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // 高危命令片段（提权、破坏性删除、危险 git、关机/杀进程、远程脚本管道执行）
        let blockedSubstrings: [(pattern: String, label: String)] = [
            ("sudo ", "提权命令 sudo"),
            ("doas ", "提权命令 doas"),
            ("rm -rf", "递归强删 rm -rf"),
            ("rm -fr", "递归强删 rm -fr"),
            ("rm -r /", "根目录递归删除"),
            ("rm -f /", "根目录强删"),
            ("mkfs", "磁盘格式化 mkfs"),
            ("diskutil erase", "磁盘擦除 diskutil erase"),
            ("dd if=", "底层块写入 dd"),
            ("shred ", "文件粉碎 shred"),
            ("chmod 777", "全开放权限 chmod 777"),
            ("chmod -r 777", "递归 chmod 777"),
            ("chown -r", "递归改属主 chown -R"),
            ("git push", "远程推送 git push"),
            ("git reset --hard", "硬重置 git reset --hard"),
            ("git clean -fd", "清理未跟踪文件 git clean -fd"),
            ("git clean -xfd", "清理未跟踪文件 git clean -xfd"),
            ("shutdown", "系统关机 shutdown"),
            ("reboot", "系统重启 reboot"),
            ("killall ", "批量杀进程 killall"),
            ("pkill -9", "强杀进程 pkill -9"),
            ("launchctl ", "系统服务管理 launchctl"),
            ("osascript ", "AppleScript 执行 osascript"),
            ("security delete-", "钥匙串删除操作")
        ]
        for item in blockedSubstrings where lower.contains(item.pattern) {
            // 允许无头测试脚本清理自己在 /tmp 下的独立临时子目录（如 `rm -rf /tmp/gs_proto_chrome_123`），且防软链逃逸
            if (item.pattern == "rm -rf" || item.pattern == "rm -fr"),
               isStrictlyScopedTempRmCommand(trimmed) {
                continue
            }
            return item.label
        }

        // curl / wget 管道直接喂给 shell
        if (lower.contains("curl ") || lower.contains("wget ")) &&
            (lower.contains("| sh") || lower.contains("|sh") || lower.contains("| bash") || lower.contains("|bash") || lower.contains("| zsh") || lower.contains("|zsh")) {
            return "远程脚本管道执行"
        }

        // 引号感知逐词检查是否显式引用了工作区外的绝对路径 / 家目录敏感路径 / 越界 `..`
        // 对纯 `cat > <目标文件> <<'EOF' ... EOF` 写文件命令，保留头部重定向目标与 `EOF` 之后的所有命令参与路径校验，
        // 剥离中间写入文件的源码字面量（避免内联 JS/Python 的 `//` 注释、正则或单引号干扰 Shell 路径分词）。
        let shellSkeleton = stripCatFileHeredocPayloads(trimmed)
        let words = tokenizeShellWords(shellSkeleton)
        for word in words {
            for candidatePath in extractPathCandidates(fromWord: word) {
                if candidatePath == "/dev/null" { continue }
                if isTemporaryScratchPath(candidatePath) { continue }
                if isAllowedExecutableToolPath(candidatePath) { continue }
                if case .failure = ACPWorkspaceFileAccess.resolveAllowedURL(for: candidatePath, within: rootPath) {
                    return "引用工作区外路径 \(candidatePath)"
                }
            }
        }
        return nil
    }

    /// 剥离闭合且带文件重定向 `>`（无管道 `|`）的 `cat ... <<EOF ... EOF` 字面量正文，保留 `cat` 头部的目标路径与 `EOF` 后的后续命令。
    static func stripCatFileHeredocPayloads(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        let rawLines = command.components(separatedBy: "\n").map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        var keptLines: [String] = []
        var index = 0
        while index < rawLines.count {
            let line = rawLines[index]
            if let header = parseCatFileHeredocHeader(line) {
                var closingIndex: Int? = nil
                var scan = index + 1
                while scan < rawLines.count {
                    let candidate = header.stripLeadingTabs
                        ? String(rawLines[scan].drop(while: { $0 == "\t" }))
                        : rawLines[scan]
                    if candidate == header.delimiter {
                        closingIndex = scan
                        break
                    }
                    scan += 1
                }
                guard let endIdx = closingIndex else {
                    // 未闭合的 heredoc 一律回退完整原文扫描，绝不漏检
                    return command
                }
                keptLines.append(header.sanitizedHeaderLine)
                index = endIdx + 1
            } else {
                keptLines.append(line)
                index += 1
            }
        }
        return keptLines.joined(separator: "\n")
    }

    private static func parseCatFileHeredocHeader(
        _ line: String
    ) -> (sanitizedHeaderLine: String, delimiter: String, stripLeadingTabs: Bool)? {
        let chars = Array(line)
        var inSingle = false
        var inDouble = false
        var heredocPos: Int? = nil
        var lastControlSepPos: Int = -1

        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if ch == "\"" {
                    inDouble = false
                } else if ch == "\\" {
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if ch == "'" {
                inSingle = true
            } else if ch == "\"" {
                inDouble = true
            } else if ch == "\\" {
                i += 2
                continue
            } else if ch == ";" || ch == "&" || ch == "|" {
                lastControlSepPos = i
            } else if ch == "<", i + 1 < chars.count, chars[i + 1] == "<" {
                // 排除 `<<<` here-string
                if i + 2 < chars.count && chars[i + 2] == "<" {
                    i += 3
                    continue
                }
                heredocPos = i
                break
            }
            i += 1
        }

        guard let hdPos = heredocPos else { return nil }
        let segmentBeforeHeredoc = String(chars[(lastControlSepPos + 1)..<hdPos])
            .trimmingCharacters(in: .whitespaces)
        let isCatVerb = segmentBeforeHeredoc == "cat"
            || segmentBeforeHeredoc.hasPrefix("cat ")
            || segmentBeforeHeredoc.hasPrefix("cat\t")
            || segmentBeforeHeredoc.hasPrefix("cat>")
        guard isCatVerb else { return nil }

        var cursor = hdPos + 2
        var stripLeadingTabs = false
        if cursor < chars.count && chars[cursor] == "-" {
            stripLeadingTabs = true
            cursor += 1
        }
        while cursor < chars.count && (chars[cursor] == " " || chars[cursor] == "\t") {
            cursor += 1
        }
        guard cursor < chars.count else { return nil }

        var delimiter = ""
        if chars[cursor] == "'" || chars[cursor] == "\"" {
            let quote = chars[cursor]
            cursor += 1
            while cursor < chars.count && chars[cursor] != quote {
                delimiter.append(chars[cursor])
                cursor += 1
            }
            guard cursor < chars.count && chars[cursor] == quote else { return nil }
            cursor += 1
        } else {
            if chars[cursor] == "\\" { cursor += 1 }
            while cursor < chars.count {
                let c = chars[cursor]
                if c.isWhitespace || c == ";" || c == "&" || c == "|" || c == ">" || c == "<" {
                    break
                }
                delimiter.append(c)
                cursor += 1
            }
        }
        guard !delimiter.isEmpty else { return nil }

        let trailingSuffix = cursor < chars.count ? String(chars[cursor...]) : ""
        // 禁止 `cat <<EOF | sh` 这类管道喂给解释器的写法被剥离；且必须显式含文件重定向 `>`
        if trailingSuffix.contains("|") { return nil }
        guard segmentBeforeHeredoc.contains(">") || trailingSuffix.contains(">") else { return nil }

        let prefixPart = String(chars[0..<hdPos])
        return (
            sanitizedHeaderLine: prefixPart + " " + trailingSuffix,
            delimiter: delimiter,
            stripLeadingTabs: stripLeadingTabs
        )
    }

    /// 仅当命令中每一次 `rm` 的全部非 flag 参数在解析符号链接后都位于 `/private/tmp/<子路径>`（非 `/tmp` 或 `/private/tmp` 根本身且不含 `..`）时返回 true。
    private static func isStrictlyScopedTempRmCommand(_ command: String) -> Bool {
        let segments = command.split(whereSeparator: { $0 == ";" || $0 == "&" || $0 == "|" || $0.isNewline })
        var sawRm = false
        for seg in segments {
            let parts = tokenizeShellWords(String(seg))
            guard let first = parts.first, first == "rm" || first.hasSuffix("/rm") else { continue }
            sawRm = true
            let targets = parts.dropFirst().filter { !$0.hasPrefix("-") }
            guard !targets.isEmpty else { return false }
            for t in targets {
                guard !t.contains(".."), isTemporaryScratchPath(t) else { return false }
                let stdPath = URL(fileURLWithPath: (t as NSString).expandingTildeInPath)
                    .standardizedFileURL
                    .path
                let isSubpathOfTmp = (stdPath.hasPrefix("/tmp/") && stdPath.count > "/tmp/".count)
                    || (stdPath.hasPrefix("/private/tmp/") && stdPath.count > "/private/tmp/".count)
                if !isSubpathOfTmp { return false }
            }
        }
        return sawRm
    }

    private static func extractPaths(from toolCall: [String: Any]) -> [String] {
        var paths: [String] = []
        let pathKeys = ["path", "file_path", "filePath", "target_file", "targetPath", "destination", "dest", "cwd", "directory", "dir", "source"]

        func collect(from dict: [String: Any]) {
            for key in pathKeys {
                if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    paths.append(str)
                }
            }
            if let arr = dict["paths"] as? [String] {
                paths.append(contentsOf: arr.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
            if let locs = dict["locations"] as? [[String: Any]] {
                for loc in locs {
                    if let p = loc["path"] as? String, !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        paths.append(p)
                    }
                }
            }
        }

        collect(from: toolCall)
        if let rawInput = toolCall["rawInput"] as? [String: Any] { collect(from: rawInput) }
        if let args = toolCall["arguments"] as? [String: Any] { collect(from: args) }
        return paths
    }

    private static func extractCommands(from toolCall: [String: Any]) -> [String] {
        var commands: [String] = []
        let commandKeys = ["command", "cmd", "script", "shell_command"]

        func collect(from dict: [String: Any]) {
            for key in commandKeys {
                if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    commands.append(str)
                }
            }
            if let argv = dict["argv"] as? [String], !argv.isEmpty {
                commands.append(argv.joined(separator: " "))
            }
        }

        collect(from: toolCall)
        if let rawInput = toolCall["rawInput"] as? [String: Any] { collect(from: rawInput) }
        if let args = toolCall["arguments"] as? [String: Any] { collect(from: args) }
        return commands
    }
}

// MARK: - 3. 命令解析（ACP CLI → 可执行路径 + 启动参数）

enum HeadlessCommandResolver {
    struct LaunchSpec: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
    }

    static func resolve(agent: AgentRecord) -> LaunchSpec? {
        let strippedID: String = agent.agentID.hasPrefix("acp:")
            ? String(agent.agentID.dropFirst(4))
            : agent.agentID

        // 若历史记录保存的是 `npx -y @agentclientprotocol/claude-agent-acp` 等桥接命令，而本机现已全局安装原生适配器二进制，
        // 自动升级为直连原生可执行文件，彻底省去每次 npx 包解析与双层 Node 冷启动耗时。
        let binaryLeaf = URL(fileURLWithPath: agent.commandPath).lastPathComponent
        if binaryLeaf == "npx",
           let spec = ACPDiscovery.knownSpecs.first(where: {
               $0.id == strippedID || (!$0.adapterPackage.isEmpty && agent.commandArgs.contains($0.adapterPackage))
           }),
           let directPath = ACPDiscovery.findExecutable(named: spec.binaryNames),
           (try? AgentCommandPathGuard.validate(directPath)) != nil {
            return LaunchSpec(executablePath: directPath, arguments: spec.arguments)
        }

        let path = agent.commandPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty,
              (try? AgentCommandPathGuard.validate(path)) != nil,
              FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        // 优先使用 Agent 显式保存的启动参数（例如 npx 桥接或自定义 CLI 参数）
        if !agent.commandArgs.isEmpty {
            return LaunchSpec(executablePath: path, arguments: agent.commandArgs)
        }
        // `acp:<spec.id>` 优先按 `ACPDiscovery.knownSpecs` 补全参数（如 `agy` → `["acp"]`，`gemini` → `["--acp"]`）
        if let spec = ACPDiscovery.knownSpecs.first(where: { $0.id == strippedID }) {
            return LaunchSpec(executablePath: path, arguments: spec.arguments)
        }
        if let spec = ACPDiscovery.knownSpecs.first(where: { $0.binaryNames.contains(binaryLeaf) }) {
            return LaunchSpec(executablePath: path, arguments: spec.arguments)
        }
        return LaunchSpec(executablePath: path, arguments: [])
    }
}

// MARK: - 4. 会话池键与单会话状态机

struct HeadlessSessionKey: Hashable, Sendable {
    let projectID: String
    let role: String
    let agentID: String
}

/// 单个无头 ACP 子进程与 JSON-RPC 2.0 会话。所有状态仅在 `runnerQueue` 上读写。
private final class HeadlessACPSession: @unchecked Sendable {
    enum State {
        case connecting
        case idle
        case running
        case dead
    }

    let id = UUID().uuidString.lowercased()
    let key: HeadlessSessionKey
    let canonicalCWD: String
    let rawCWD: String
    let launchSpec: HeadlessCommandResolver.LaunchSpec
    let defaultModelID: String
    let mcpServersProvider: @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]]
    let runnerQueue: DispatchQueue
    let fileIOQueue: DispatchQueue
    let handshakeTimeoutSeconds: TimeInterval

    private(set) var state: State = .connecting
    private(set) var lastIdleAt: Date = Date()
    private(set) var sessionID: String?
    private(set) var supportsHTTPMCP: Bool = false
    private(set) var childPID: pid_t?
    private(set) var lastStderrSnippet: String = ""
    private(set) var activeDispatchID: String?
    private(set) var activeTaskID: String?
    private(set) var activePermissionPolicy: HeadlessPermissionPolicy = .autoSafe
    private(set) var activeRolePermissionMode: RolePermissionMode = .readWrite

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var nextRequestID = 1
    private var pendingMethodByID: [Int: String] = [:]
    private var handshakeTimeoutWork: DispatchWorkItem?
    private var onReadyCallbacks: [(Result<String, Error>) -> Void] = []
    private var pendingInteractivePermission: (requestID: ACPJSONRPCID, dispatchID: String?, reason: String, options: [ACPPermissionOption])? = nil
    /// 按 `toolCallId` 缓存首次 `tool_call` 的真实标题与输入摘要，防止后续增量 `tool_call_update`（省略未变字段）退化为 `"工具调用"`。
    private var toolMetaByCallID: [String: (title: String, inputDetail: String)] = [:]
    /// 当前派发回合的滚动执行轨迹（带 `HH:mm:ss` 时间戳），落盘到 `task_dispatches.execution_log` 供事后诊断。
    private var executionLogLines: [String] = []

    var pendingPermissionReason: String? { pendingInteractivePermission?.reason }

    var onTurnFinished: ((_ dispatchID: String?, _ error: String?) -> Void)?
    var onPermissionBlocked: ((_ dispatchID: String, _ reason: String) -> Void)?
    /// 当 UI 窗口（`ACPWorkspaceView`）当前处于前台可见态并接入了交互审批桥接时，返回 `true` 表示由窗口承接权限卡片审批（带审批超时兜底）。
    var onInteractivePermissionRequest: ((_ dispatchID: String?, _ request: ACPPermissionRequest, _ reason: String) -> Bool)?
    /// 当挂起的交互权限被用户点击或策略切换消解时触发，以便取消审批超时定时器并刷新活跃时间戳。
    var onInteractivePermissionResolved: ((_ dispatchID: String?) -> Void)?
    /// 收到任意有效 JSON-RPC 流式输出或本地工具/文件请求时触发，驱动滑动无活性看门狗续期与节流心跳。
    var onStreamActivity: ((_ dispatchID: String, _ isStreamingChunk: Bool) -> Void)?
    var onMessageChunk: ((_ text: String) -> Void)?
    var onThoughtChunk: ((_ text: String) -> Void)?
    var onToolCallUpdate: ((_ id: String, _ title: String, _ status: String, _ detail: String) -> Void)?
    var onToolActivity: ((_ dispatchID: String, _ summary: String?, _ executionLog: String, _ stderrTail: String) -> Void)?
    var onUnexpectedExit: ((_ dispatchID: String?, _ status: Int32, _ stderr: String) -> Void)?

    private static let maxStdoutBufferBytes = 8 * 1024 * 1024

    init(
        key: HeadlessSessionKey,
        cwd: String,
        canonicalCWD: String,
        launchSpec: HeadlessCommandResolver.LaunchSpec,
        defaultModelID: String = "",
        mcpServersProvider: @escaping @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]],
        runnerQueue: DispatchQueue,
        fileIOQueue: DispatchQueue,
        handshakeTimeoutSeconds: TimeInterval
    ) {
        self.key = key
        self.rawCWD = cwd
        self.canonicalCWD = canonicalCWD
        self.launchSpec = launchSpec
        self.defaultModelID = defaultModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mcpServersProvider = mcpServersProvider
        self.runnerQueue = runnerQueue
        self.fileIOQueue = fileIOQueue
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
    }

    var isProcessAlive: Bool {
        process?.isRunning == true
    }

    func start(onReady: @escaping (Result<String, Error>) -> Void) {
        onReadyCallbacks.append(onReady)
        state = .connecting
        lastStderrSnippet = ""
        stdoutBuffer = Data()
        pendingMethodByID.removeAll()
        toolMetaByCallID.removeAll()
        executionLogLines.removeAll()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchSpec.executablePath)
        proc.arguments = launchSpec.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: rawCWD, isDirectory: true)
        proc.environment = ACPDiscovery.enrichedEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.runnerQueue.async { [weak self] in
                self?.consumeStdoutChunk(chunk)
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .newlines)
                if !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.runnerQueue.async { [weak self] in
                        guard let self else { return }
                        let combined = self.lastStderrSnippet.isEmpty ? trimmed : (self.lastStderrSnippet + "\n" + trimmed)
                        self.lastStderrSnippet = String(combined.suffix(TaskDispatchLimits.stderrTailLength))
                        if let dispatchID = self.activeDispatchID {
                            self.onToolActivity?(dispatchID, nil, self.currentExecutionLog(), self.lastStderrSnippet)
                        }
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            self?.runnerQueue.async { [weak self] in
                guard let self, self.process === terminated else { return }
                let wasState = self.state
                let activeID = self.activeDispatchID
                let stderr = self.lastStderrSnippet
                self.cancelHandshakeTimeout()
                self.cleanupHandlesLocked()
                self.state = .dead
                self.activeDispatchID = nil
                self.activeTaskID = nil

                if !self.onReadyCallbacks.isEmpty {
                    let msg = stderr.isEmpty
                        ? "ACP 无头进程在握手完成前退出（exit \(terminated.terminationStatus)）"
                        : "ACP 无头进程启动失败：\(stderr)"
                    self.resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
                }
                if wasState == .running || activeID != nil {
                    self.onUnexpectedExit?(activeID, terminated.terminationStatus, stderr)
                }
            }
        }

        do {
            try proc.run()
            process = proc
            stdinHandle = inPipe.fileHandleForWriting
            childPID = proc.processIdentifier
            sendInitialize()
        } catch {
            state = .dead
            resolveReadyCallbacks(.failure(AgentCollaborationError(
                code: "agent_unavailable",
                message: "无法启动 ACP 进程（\(launchSpec.executablePath)）：\(error.localizedDescription)"
            )))
        }
    }

    private static func timestampPrefix() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    func appendExecutionLog(_ entry: String) {
        let clean = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let stamped = "[\(Self.timestampPrefix())] \(clean)"
        if let last = executionLogLines.last,
           let lastBody = last.split(separator: " ", maxSplits: 1).dropFirst().first,
           String(lastBody) == clean {
            return
        }
        executionLogLines.append(stamped)
        if executionLogLines.count > 160 {
            executionLogLines.removeFirst(executionLogLines.count - 160)
        }
    }

    func currentExecutionLog() -> String {
        executionLogLines.joined(separator: "\n")
    }

    func applyLivePermissionPolicy(_ policy: HeadlessPermissionPolicy) {
        activePermissionPolicy = policy
        if policy == .autoAll,
           let pending = pendingInteractivePermission,
           let allowOpt = HeadlessPermissionEvaluator.selectAllowOption(from: pending.options, preferAlways: true) {
            appendExecutionLog("✓ 全局切换为跳过所有权限，已自动放行待决审批")
            resolveInteractivePermission(optionID: allowOpt.optionId)
        }
    }

    func beginTurn(
        dispatchID: String,
        taskID: String,
        prompt: String,
        permissionPolicy: HeadlessPermissionPolicy,
        rolePermissionMode: RolePermissionMode,
        reused: Bool = false
    ) {
        guard let sid = sessionID else { return }
        state = .running
        activeDispatchID = dispatchID
        activeTaskID = taskID
        activePermissionPolicy = permissionPolicy
        activeRolePermissionMode = rolePermissionMode
        toolMetaByCallID.removeAll()
        executionLogLines.removeAll()
        let cmdLeaf = URL(fileURLWithPath: launchSpec.executablePath).lastPathComponent
        appendExecutionLog("🚀 启动回合 · role=\(key.role) · cmd=\(cmdLeaf) · policy=\(permissionPolicy.rawValue) · reused=\(reused)")
        onToolActivity?(dispatchID, "启动回合 (\(cmdLeaf))", currentExecutionLog(), lastStderrSnippet)
        let params: [String: Any] = [
            "sessionId": sid,
            "prompt": [
                [
                    "type": "text",
                    "text": prompt
                ]
            ]
        ]
        sendRequest(method: "session/prompt", params: params)
    }

    func beginFollowUpPrompt(_ prompt: String) -> Bool {
        guard state == .idle, let sid = sessionID, isProcessAlive else { return false }
        state = .running
        activeDispatchID = nil
        activeTaskID = nil
        let params: [String: Any] = [
            "sessionId": sid,
            "prompt": [
                [
                    "type": "text",
                    "text": prompt
                ]
            ]
        ]
        sendRequest(method: "session/prompt", params: params)
        return true
    }

    func resolveInteractivePermission(optionID: String?) {
        guard let pending = pendingInteractivePermission else { return }
        pendingInteractivePermission = nil
        onInteractivePermissionResolved?(pending.dispatchID)
        if let optionID {
            appendExecutionLog("✓ 人工批准权限请求（\(optionID)）")
            if let dispatchID = pending.dispatchID {
                onToolActivity?(dispatchID, "已批准权限 (\(optionID))", currentExecutionLog(), lastStderrSnippet)
            }
            writeJSON([
                "jsonrpc": "2.0",
                "id": pending.requestID.jsonValue,
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": optionID
                    ]
                ]
            ])
        } else {
            appendExecutionLog("✕ 人工拒绝权限请求：\(pending.reason)")
            writeJSON([
                "jsonrpc": "2.0",
                "id": pending.requestID.jsonValue,
                "result": [
                    "outcome": [
                        "outcome": "cancelled"
                    ]
                ]
            ])
            sendCancelNotification()
            if let dispatchID = pending.dispatchID {
                onPermissionBlocked?(dispatchID, pending.reason)
            }
        }
    }

    /// 前台交互权限卡片超过审批等待时限时自动回包 `cancelled` + `session/cancel`，供外层转交 `needs_human`。
    func expireInteractivePermission(timeoutSeconds: Int) -> (dispatchID: String?, reason: String)? {
        guard let pending = pendingInteractivePermission else { return nil }
        pendingInteractivePermission = nil
        let fullReason = "等待人工权限审批超时（\(timeoutSeconds) 秒未处理）：\(pending.reason)"
        appendExecutionLog("⏱ \(fullReason)")
        if let dispatchID = pending.dispatchID {
            onToolActivity?(dispatchID, nil, currentExecutionLog(), lastStderrSnippet)
        }
        writeJSON([
            "jsonrpc": "2.0",
            "id": pending.requestID.jsonValue,
            "result": [
                "outcome": [
                    "outcome": "cancelled"
                ]
            ]
        ])
        sendCancelNotification()
        return (pending.dispatchID, fullReason)
    }

    func sendCancelNotification() {
        if pendingInteractivePermission != nil {
            let pending = pendingInteractivePermission
            pendingInteractivePermission = nil
            if let pending {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": pending.requestID.jsonValue,
                    "result": ["outcome": ["outcome": "cancelled"]]
                ])
            }
        }
        guard let sid = sessionID else { return }
        sendNotification(method: "session/cancel", params: ["sessionId": sid])
    }

    func terminate() {
        cancelHandshakeTimeout()
        let proc = process
        cleanupHandlesLocked()
        state = .dead
        activeDispatchID = nil
        activeTaskID = nil
        if !onReadyCallbacks.isEmpty {
            resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: "ACP 无头会话已终止")))
        }
        if let proc {
            ACPDiscovery.terminateProcessWithEscalation(proc)
        }
    }

    private func cleanupHandlesLocked() {
        try? stdinHandle?.close()
        stdinHandle = nil
        process = nil
        childPID = nil
        sessionID = nil
        pendingMethodByID.removeAll()
        toolMetaByCallID.removeAll()
        stdoutBuffer.removeAll(keepingCapacity: false)
    }

    private func resolveReadyCallbacks(_ result: Result<String, Error>) {
        let callbacks = onReadyCallbacks
        onReadyCallbacks.removeAll()
        for cb in callbacks {
            cb(result)
        }
    }

    // MARK: - Outbound JSON-RPC

    private func sendInitialize() {
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientInfo": [
                "name": "StageBar",
                "version": ACPSessionController.clientVersion
            ],
            "clientCapabilities": [
                "fs": [
                    "readTextFile": true,
                    "writeTextFile": true
                ]
            ]
        ]
        armHandshakeTimeout(stage: "initialize")
        sendRequest(method: "initialize", params: params)
    }

    private func sendSessionNew() {
        let servers = mcpServersProvider(key.agentID, supportsHTTPMCP)
        let params: [String: Any] = [
            "cwd": rawCWD,
            "mcpServers": servers
        ]
        armHandshakeTimeout(stage: "session/new")
        sendRequest(method: "session/new", params: params)
    }

    private func armHandshakeTimeout(stage: String) {
        cancelHandshakeTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.state == .connecting else { return }
            let msg = "ACP 无头 \(stage) 握手超时（\(Int(self.handshakeTimeoutSeconds)) 秒未响应）"
            self.resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
            self.terminate()
        }
        handshakeTimeoutWork = item
        runnerQueue.asyncAfter(deadline: .now() + handshakeTimeoutSeconds, execute: item)
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeoutWork?.cancel()
        handshakeTimeoutWork = nil
    }

    private func sendRequest(method: String, params: [String: Any]) {
        let id = nextRequestID
        nextRequestID += 1
        pendingMethodByID[id] = method
        writeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ])
    }

    private func sendNotification(method: String, params: [String: Any]) {
        writeJSON([
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ])
    }

    private func writeJSON(_ dict: [String: Any]) {
        guard let handle = stdinHandle,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let bytes = line.data(using: .utf8) else { return }
        try? handle.write(contentsOf: bytes)
    }

    // MARK: - Inbound JSON-RPC

    private func consumeStdoutChunk(_ chunk: Data) {
        stdoutBuffer.append(chunk)
        let newline = UInt8(ascii: "\n")

        while let idx = stdoutBuffer.firstIndex(of: newline) {
            let lineData = stdoutBuffer.subdata(in: 0..<idx)
            stdoutBuffer.removeSubrange(0...idx)
            guard !lineData.isEmpty,
                  let text = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.hasPrefix("{"),
                  let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                continue
            }
            handleIncomingMessage(obj)
        }

        if stdoutBuffer.count > Self.maxStdoutBufferBytes {
            stdoutBuffer.removeAll(keepingCapacity: false)
            let activeID = activeDispatchID
            terminate()
            onUnexpectedExit?(activeID, -1, "ACP 输出超出缓冲区上限（8 MB）")
        }
    }

    private func handleIncomingMessage(_ msg: [String: Any]) {
        let method = msg["method"] as? String
        let rawID = msg["id"]

        // 1. Agent → Client request
        if let method, let rawID {
            let rpcID = ACPJSONRPCID(raw: rawID)
            let params = msg["params"] as? [String: Any] ?? [:]
            handleAgentRequest(method: method, id: rpcID, params: params)
            return
        }

        // 2. Agent → Client notification
        if let method {
            if method == "session/update" {
                let params = msg["params"] as? [String: Any] ?? [:]
                handleSessionUpdate(params: params)
            }
            return
        }

        // 3. Response to our request
        if let intID = rawID as? Int, let origMethod = pendingMethodByID.removeValue(forKey: intID) {
            if let err = msg["error"] as? [String: Any] {
                let errMsg = (err["message"] as? String) ?? "ACP 请求失败（\(origMethod)）"
                if origMethod == "initialize" || origMethod == "session/new" {
                    cancelHandshakeTimeout()
                    resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: errMsg)))
                    terminate()
                    return
                }
                if origMethod == "session/set_model" || origMethod == "session/set_config_option" {
                    cancelHandshakeTimeout()
                    headlessACPLogger.warning("headless set_model failed (\(self.defaultModelID)): \(errMsg); falling back to CLI default")
                    state = .idle
                    lastIdleAt = Date()
                    if let sid = sessionID {
                        resolveReadyCallbacks(.success(sid))
                    }
                    return
                }
                if origMethod == "session/prompt" {
                    let finishedID = activeDispatchID
                    activeDispatchID = nil
                    activeTaskID = nil
                    pendingInteractivePermission = nil
                    state = .idle
                    lastIdleAt = Date()
                    onTurnFinished?(finishedID, errMsg)
                }
                return
            }

            let result = msg["result"] as? [String: Any] ?? [:]
            handleResponse(for: origMethod, result: result)
        }
    }

    private func handleResponse(for method: String, result: [String: Any]) {
        switch method {
        case "initialize":
            cancelHandshakeTimeout()
            let agentCaps = result["agentCapabilities"] as? [String: Any]
            let mcpCaps = agentCaps?["mcpCapabilities"] as? [String: Any]
            supportsHTTPMCP = (mcpCaps?["http"] as? Bool) == true
            sendSessionNew()

        case "session/new":
            cancelHandshakeTimeout()
            if let sid = result["sessionId"] as? String, !sid.isEmpty {
                sessionID = sid
                let catalog = ACPDiscovery.parseSessionCapabilities(from: result)
                if !defaultModelID.isEmpty, defaultModelID != catalog.currentModelID {
                    armHandshakeTimeout(stage: "set_model")
                    if catalog.mechanism == .setConfigOption
                        || (!catalog.availableModels.isEmpty
                            && !catalog.availableModels.contains(where: { $0.id == defaultModelID })
                            && catalog.configOptionID != nil) {
                        sendRequest(method: "session/set_config_option", params: [
                            "sessionId": sid,
                            "configId": catalog.configOptionID ?? "model",
                            "value": defaultModelID
                        ])
                    } else {
                        sendRequest(method: "session/set_model", params: [
                            "sessionId": sid,
                            "modelId": defaultModelID
                        ])
                    }
                    return
                }
                state = .idle
                lastIdleAt = Date()
                resolveReadyCallbacks(.success(sid))
            } else {
                resolveReadyCallbacks(.failure(AgentCollaborationError(
                    code: "agent_unavailable",
                    message: "ACP session/new 未返回有效的 sessionId"
                )))
                terminate()
            }

        case "session/set_model", "session/set_config_option":
            cancelHandshakeTimeout()
            state = .idle
            lastIdleAt = Date()
            if let sid = sessionID {
                resolveReadyCallbacks(.success(sid))
            }

        case "session/prompt":
            let finishedID = activeDispatchID
            activeDispatchID = nil
            activeTaskID = nil
            pendingInteractivePermission = nil
            state = .idle
            lastIdleAt = Date()
            onTurnFinished?(finishedID, nil)

        default:
            break
        }
    }

    private func handleSessionUpdate(params: [String: Any]) {
        let update = (params["update"] as? [String: Any]) ?? params
        let kind = (update["sessionUpdate"] as? String) ?? ""

        if let dispatchID = activeDispatchID {
            let isStreamingChunk = (kind == "agent_message_chunk" || kind == "agent_thought_chunk")
            onStreamActivity?(dispatchID, isStreamingChunk)
        }

        switch kind {
        case "agent_message_chunk":
            if let text = ACPContentParser.extractContentText(from: update["content"]) {
                onMessageChunk?(text)
            }

        case "agent_thought_chunk":
            if let text = ACPContentParser.extractContentText(from: update["content"]) {
                onThoughtChunk?(text)
            }

        case "tool_call", "tool_call_update":
            let callID = (update["toolCallId"] as? String)
                ?? (update["id"] as? String)
                ?? UUID().uuidString
            let rawTitle = ((update["title"] as? String) ?? (update["name"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawDetail = ACPContentParser.extractToolDetail(from: update)
            let prev = toolMetaByCallID[callID]

            let title: String
            if !rawTitle.isEmpty {
                title = rawTitle
            } else if let cachedTitle = prev?.title, !cachedTitle.isEmpty {
                title = cachedTitle
            } else {
                title = "工具调用"
            }

            let inputDetail: String
            if kind == "tool_call", !rawDetail.isEmpty {
                inputDetail = rawDetail
            } else if let prevInput = prev?.inputDetail, !prevInput.isEmpty {
                inputDetail = prevInput
            } else if (update["rawInput"] != nil || update["arguments"] != nil), !rawDetail.isEmpty {
                inputDetail = rawDetail
            } else {
                inputDetail = ""
            }

            if toolMetaByCallID.count > 500 { toolMetaByCallID.removeAll() }
            toolMetaByCallID[callID] = (title: title == "工具调用" ? "" : title, inputDetail: inputDetail)

            let status = ((update["status"] as? String) ?? (kind == "tool_call" ? "in_progress" : "completed"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = rawDetail.isEmpty ? inputDetail : rawDetail
            onToolCallUpdate?(callID, title, status, detail)
            if let dispatchID = activeDispatchID {
                let displayTitle: String
                if title != "工具调用", !title.contains(" "), !inputDetail.isEmpty,
                   let firstLine = inputDetail
                       .split(whereSeparator: \.isNewline)
                       .map({ $0.trimmingCharacters(in: .whitespaces) })
                       .first(where: { !$0.isEmpty }) {
                    let clipped = firstLine.count > 72 ? String(firstLine.prefix(72)) + "…" : firstLine
                    displayTitle = "\(title): \(clipped)"
                } else {
                    displayTitle = title
                }
                let summary = status.isEmpty ? displayTitle : "\(displayTitle) (\(status))"
                appendExecutionLog("🔧 \(summary)")
                onToolActivity?(dispatchID, summary, currentExecutionLog(), lastStderrSnippet)
            }

        default:
            break
        }
    }

    private func handleAgentRequest(method: String, id: ACPJSONRPCID, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            let toolCall = params["toolCall"] as? [String: Any] ?? [:]
            let rawOptions = params["options"] as? [[String: Any]] ?? []
            var options: [ACPPermissionOption] = rawOptions.compactMap { item in
                guard let optID = (item["optionId"] as? String) ?? (item["id"] as? String) else { return nil }
                let name = (item["name"] as? String) ?? optID
                let kind = (item["kind"] as? String) ?? ""
                return ACPPermissionOption(optionId: optID, name: name, kind: kind)
            }
            if options.isEmpty {
                options = [
                    ACPPermissionOption(optionId: "allow_once", name: "允许本次", kind: "allow_once"),
                    ACPPermissionOption(optionId: "reject_once", name: "拒绝", kind: "reject_once")
                ]
            }

            let decision = HeadlessPermissionEvaluator.evaluate(
                policy: activePermissionPolicy,
                rootPath: rawCWD,
                rolePermissionMode: activeRolePermissionMode,
                toolCall: toolCall,
                options: options
            )
            switch decision {
            case .allow(let optionID):
                let permTitle = ((toolCall["title"] as? String) ?? (toolCall["name"] as? String) ?? "权限请求")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                appendExecutionLog("✓ 自动放行权限：\(permTitle) [\(activePermissionPolicy.rawValue)]")
                if let dispatchID = activeDispatchID {
                    onStreamActivity?(dispatchID, false)
                    onToolActivity?(dispatchID, nil, currentExecutionLog(), lastStderrSnippet)
                }
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.jsonValue,
                    "result": [
                        "outcome": [
                            "outcome": "selected",
                            "optionId": optionID
                        ]
                    ]
                ])
            case .block(let reason):
                let permTitle = ((toolCall["title"] as? String) ?? (toolCall["name"] as? String) ?? "请求执行操作")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let permDetail = ACPContentParser.extractToolDetail(from: toolCall)
                let permReq = ACPPermissionRequest(
                    rawRequestID: id,
                    title: permTitle,
                    detail: permDetail.isEmpty ? reason : "\(permDetail)\n(\(reason))",
                    options: options
                )
                if let handler = onInteractivePermissionRequest,
                   handler(activeDispatchID, permReq, reason) {
                    // 交由 `ACPWorkspaceView` 的权限审批卡片承接，等待用户点击允许/拒绝，同时把等待原因实时落库避免静默黑盒
                    pendingInteractivePermission = (requestID: id, dispatchID: activeDispatchID, reason: reason, options: options)
                    appendExecutionLog("🟠 等待人工审批：\(permTitle)（\(reason)）")
                    if let dispatchID = activeDispatchID {
                        onToolActivity?(dispatchID, "🟠 待审批：\(permTitle)", currentExecutionLog(), lastStderrSnippet)
                    }
                    return
                }
                appendExecutionLog("⛔ 权限拦截：\(permTitle)（\(reason)）")
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.jsonValue,
                    "result": [
                        "outcome": [
                            "outcome": "cancelled"
                        ]
                    ]
                ])
                sendCancelNotification()
                if let dispatchID = activeDispatchID {
                    onPermissionBlocked?(dispatchID, reason)
                }
            }

        case "fs/read_text_file":
            if let dispatchID = activeDispatchID {
                onStreamActivity?(dispatchID, false)
            }
            let path = (params["path"] as? String) ?? ""
            let cwd = rawCWD
            let activeProc = process
            let reqID = id
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.readTextFile(path: path, workingDirectory: cwd)
                self?.runnerQueue.async { [weak self] in
                    guard let self, self.process === activeProc else { return }
                    switch result {
                    case .success(let content):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "result": ["content": content]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        case "fs/write_text_file":
            let path = (params["path"] as? String) ?? ""
            let content = (params["content"] as? String) ?? ""
            let cwd = rawCWD
            let activeProc = process
            let reqID = id
            if activeRolePermissionMode == .readOnly {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": reqID.jsonValue,
                    "error": ["code": -32000, "message": "Access denied: role permission_mode is read_only"]
                ])
                if let dispatchID = activeDispatchID {
                    sendCancelNotification()
                    onPermissionBlocked?(dispatchID, "只读角色（read_only）尝试调用 fs/write_text_file(\(path))，已拦截")
                }
                return
            }
            if let dispatchID = activeDispatchID {
                onStreamActivity?(dispatchID, false)
            }
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.writeTextFile(path: path, content: content, workingDirectory: cwd)
                self?.runnerQueue.async { [weak self] in
                    guard let self, self.process === activeProc else { return }
                    switch result {
                    case .success:
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "result": [:]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        default:
            writeJSON([
                "jsonrpc": "2.0",
                "id": id.jsonValue,
                "error": ["code": -32601, "message": "Method not supported by StageBar headless runner: \(method)"]
            ])
        }
    }
}

// MARK: - 5. HeadlessACPRunner（会话池、超时/崩溃兜底、进程监控、取消与清理）

struct HeadlessResourceUsage: Equatable, Sendable {
    var memoryBytes: UInt64
    var cpuPercent: Double
}

/// 后台派发的 ACP 会话向 `ACPWorkspaceView` 实时同步的流式事件（Sendable，可在任意线程回调后切主线程更新 UI）。
enum HeadlessACPStreamEvent: Sendable {
    case sessionReady(
        tabID: String,
        agentID: String,
        agentDisplayName: String,
        commandPath: String,
        arguments: [String],
        role: String,
        projectName: String,
        taskID: String,
        taskTitle: String,
        cwd: String,
        childPID: pid_t?,
        acpSessionID: String,
        supportsHTTPMCP: Bool
    )
    case turnStarted(tabID: String, dispatchID: String?, prompt: String, taskTitle: String)
    case messageChunk(tabID: String, text: String)
    case thoughtChunk(tabID: String, text: String)
    case toolCall(tabID: String, id: String, title: String, status: String, detail: String)
    case permissionRequested(tabID: String, dispatchID: String?, request: ACPPermissionRequest, reason: String)
    case turnFinished(tabID: String, dispatchID: String?, error: String?)
    case sessionExited(tabID: String, status: Int32, stderr: String)
}

final class HeadlessACPRunner: @unchecked Sendable {
    private struct ActiveDispatchContext {
        let prepared: PreparedTaskDispatch
        let session: HeadlessACPSession
        let idleTimeoutSeconds: TimeInterval
        let maxDurationSeconds: TimeInterval
        let startedUptime: TimeInterval
        var lastActivityUptime: TimeInterval
        var lastHeartbeatPersistedUptime: TimeInterval
        var idleWatchdogWork: DispatchWorkItem?
        var maxDurationWork: DispatchWorkItem?
        var approvalTimeoutWork: DispatchWorkItem?
        var cancelWork: DispatchWorkItem?
        var cancelledByUser: Bool = false
        var blockedByPermission: Bool = false

        mutating func cancelWatchdogTimers() {
            idleWatchdogWork?.cancel()
            idleWatchdogWork = nil
            maxDurationWork?.cancel()
            maxDurationWork = nil
            approvalTimeoutWork?.cancel()
            approvalTimeoutWork = nil
        }

        mutating func cancelAllTimers() {
            cancelWatchdogTimers()
            cancelWork?.cancel()
            cancelWork = nil
        }
    }

    let mailStore: AgentMailStore
    private let mcpServersProvider: @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]]
    private let commandResolver: @Sendable (AgentRecord) -> HeadlessCommandResolver.LaunchSpec?
    private let directoryExists: @Sendable (String) -> Bool
    private let handshakeTimeoutSeconds: TimeInterval
    private let cancelGraceSeconds: TimeInterval
    /// 空闲会话最大存活时长（秒，默认 1800 秒；`<= 0` 表示不自动回收）。
    private let idleSessionTTLSeconds: TimeInterval
    /// 测试用：若非 nil，用此秒数覆盖 `request.timeoutSeconds`（无活性静默超时）以便快速验证超时兜底。
    private let timeoutOverrideSeconds: TimeInterval?
    /// 测试用：若非 nil，用此秒数覆盖 `request.maxDurationSeconds`（总运行时长硬上限）。
    private let maxDurationOverrideSeconds: TimeInterval?
    /// 前台 `ACPWorkspaceView` 展示交互式权限卡片时的最长等待秒数（默认 60 秒；超时未点自动取消并转 `needs_human`）。
    private let interactiveApprovalTimeoutSeconds: TimeInterval
    /// 持续收到流式思考/回复 chunk 时刷新 `task_dispatches.updated_at` 的节流间隔（默认 15 秒）。
    private let heartbeatPersistIntervalSeconds: TimeInterval
    /// 单调时钟读取器（默认 `ProcessInfo.processInfo.systemUptime`，支持测试注入）。
    private let nowProvider: @Sendable () -> TimeInterval

    private let runnerQueue = DispatchQueue(label: "com.stagebar.headless.acp.runner", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(label: "com.stagebar.headless.acp.fileio", qos: .userInitiated)
    private let statsLock = NSLock()

    /// 由 `StageStore` 注入：实时将后台派发 ACP 会话挂载并流式同步到 `ACPWorkspaceView`。
    var onStreamEvent: (@Sendable (HeadlessACPStreamEvent) -> Void)?
    /// 实时判断当前是否可在前台 `ACPWorkspaceView` 展示交互审批卡片（后台无窗口时返回 `false`，立即取消并秒转 `needs_human`）。
    /// 未设置时回退读取 `enableInteractivePermissionBridge` 以兼容既有调用。
    var canPresentInteractivePermission: (@Sendable () -> Bool)?
    /// 兼容旧开关：当未注入 `canPresentInteractivePermission` 时作为后备布尔值。
    var enableInteractivePermissionBridge: Bool = false

    /// 按 `(project_id, role, agent_id)` 维护会话池，同一 key 下可并行多个会话（`multi_session`）。
    private var sessionPool: [HeadlessSessionKey: [HeadlessACPSession]] = [:]
    /// 处于握手阶段（`initialize` / `session/new`）的派发：`dispatch_id → HeadlessACPSession`。
    private var connectingDispatches: [String: HeadlessACPSession] = [:]
    /// 在握手阶段已被 `cancel_dispatch` 取消的 `dispatch_id`，防止握手完成后仍启动回合。
    private var cancelledConnectingIDs: Set<String> = []
    /// 当前运行中的派发：`dispatch_id → ActiveDispatchContext`。
    private var activeDispatches: [String: ActiveDispatchContext] = [:]
    /// 空闲会话定期回收定时器（仅在 `sessionPool` 非空且 `idleSessionTTLSeconds > 0` 时启用）。
    private var idleReapTimer: DispatchSourceTimer?
    /// 最新进程树采样：`pid → (memoryBytes, cpuPercent)`。
    private var resourceByPID: [pid_t: HeadlessResourceUsage] = [:]
    /// 供 `activeChildPIDs()` 线程安全读取的存活 PID 快照。
    private var knownChildPIDs: Set<pid_t> = []

    init(
        mailStore: AgentMailStore,
        mcpServersProvider: @escaping @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]],
        commandResolver: @escaping @Sendable (AgentRecord) -> HeadlessCommandResolver.LaunchSpec? = {
            HeadlessCommandResolver.resolve(agent: $0)
        },
        directoryExists: @escaping @Sendable (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        },
        handshakeTimeoutSeconds: TimeInterval = 15,
        cancelGraceSeconds: TimeInterval = 2.5,
        idleSessionTTLSeconds: TimeInterval = 1800,
        timeoutOverrideSeconds: TimeInterval? = nil,
        maxDurationOverrideSeconds: TimeInterval? = nil,
        interactiveApprovalTimeoutSeconds: TimeInterval = 60,
        heartbeatPersistIntervalSeconds: TimeInterval = 15,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.mailStore = mailStore
        self.mcpServersProvider = mcpServersProvider
        self.commandResolver = commandResolver
        self.directoryExists = directoryExists
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
        self.cancelGraceSeconds = cancelGraceSeconds
        self.idleSessionTTLSeconds = idleSessionTTLSeconds
        self.timeoutOverrideSeconds = timeoutOverrideSeconds
        self.maxDurationOverrideSeconds = maxDurationOverrideSeconds
        self.interactiveApprovalTimeoutSeconds = interactiveApprovalTimeoutSeconds
        self.heartbeatPersistIntervalSeconds = heartbeatPersistIntervalSeconds
        self.nowProvider = nowProvider
    }

    deinit {
        shutdownAll()
    }

    // MARK: - 派发与取消

    func dispatch(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        runnerQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AgentCollaborationError(code: "internal_error", message: "HeadlessACPRunner 已释放")))
                return
            }
            self.dispatchLocked(request, completion: completion)
        }
    }

    func cancel(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        runnerQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AgentCollaborationError(code: "internal_error", message: "HeadlessACPRunner 已释放")))
                return
            }
            self.cancelLocked(request, completion: completion)
        }
    }

    /// 供 `ProcessMonitor.sampleSubprocessTrees(rootPIDs:)` 采集所有活跃与池化无头子进程。
    func activeChildPIDs() -> [pid_t] {
        statsLock.lock()
        defer { statsLock.unlock() }
        return Array(knownChildPIDs)
    }

    func updateResourceUsage(_ sampled: [pid_t: (memoryBytes: UInt64, cpuPercent: Double)]) {
        statsLock.lock()
        defer { statsLock.unlock() }
        var next: [pid_t: HeadlessResourceUsage] = [:]
        for pid in knownChildPIDs {
            if let s = sampled[pid] {
                next[pid] = HeadlessResourceUsage(memoryBytes: s.memoryBytes, cpuPercent: s.cpuPercent)
            }
        }
        resourceByPID = next
    }

    func resourceUsage(forPID pid: pid_t?) -> HeadlessResourceUsage? {
        guard let pid else { return nil }
        statsLock.lock()
        defer { statsLock.unlock() }
        return resourceByPID[pid]
    }

    /// 当前会话池中仍被跟踪的会话数量（供测试与诊断使用）。
    func activeSessionCount() -> Int {
        runnerQueue.sync {
            sessionPool.values.reduce(0) { $0 + $1.count }
        }
    }

    /// 立即执行一次空闲会话 TTL 回收（供测试确定性触发）。
    func reapIdleSessionsNow() {
        runnerQueue.sync {
            reapIdleSessionsLocked(now: Date())
        }
    }

    /// 当用户在偏好设置切换全局或单个 Agent 的 ACP 权限策略时，实时同步给匹配的存活无头会话，立即放行正挂起的审批。
    func applyPermissionPolicy(
        _ policy: HeadlessPermissionPolicy,
        forAgentID targetAgentID: String? = nil,
        excludingAgentIDs: Set<String> = []
    ) {
        runnerQueue.async { [weak self] in
            guard let self else { return }
            for (key, list) in self.sessionPool {
                if let targetAgentID, key.agentID != targetAgentID { continue }
                if excludingAgentIDs.contains(key.agentID) { continue }
                for session in list {
                    session.applyLivePermissionPolicy(policy)
                }
            }
        }
    }

    /// 供 `ACPWorkspaceView` 在已挂载的派发会话标签里向同一存活 ACP 子进程补发后续指令。
    func sendInteractiveFollowUp(tabID: String, prompt: String) {
        runnerQueue.async { [weak self] in
            guard let self, let session = self.findSessionLocked(id: tabID) else { return }
            _ = session.beginFollowUpPrompt(prompt)
        }
    }

    /// 供 `ACPWorkspaceView` 点击「停止」时取消该派发会话当前回合。
    func cancelInteractiveSession(tabID: String) {
        runnerQueue.async { [weak self] in
            guard let self, let session = self.findSessionLocked(id: tabID) else { return }
            if let dispatchID = session.activeDispatchID, let ctx = self.activeDispatches[dispatchID] {
                self.cancelLocked(
                    TaskCancelDispatchRequest(
                        project: ctx.prepared.project.id,
                        taskID: ctx.prepared.task.taskID,
                        dispatchID: dispatchID,
                        reason: "用户在 ACP 工作区手动停止"
                    )
                ) { _ in }
            } else {
                session.sendCancelNotification()
            }
        }
    }

    /// 供 `ACPWorkspaceView` 的 `permissionCard` 点击「允许一次」/「拒绝」后把审批结果发回子进程。
    func respondToInteractivePermission(tabID: String, optionID: String?) {
        runnerQueue.async { [weak self] in
            guard let self, let session = self.findSessionLocked(id: tabID) else { return }
            session.resolveInteractivePermission(optionID: optionID)
        }
    }

    /// 供 `ACPWorkspaceView` 手动关闭/断开一个派发会话标签。
    func disconnectInteractiveSession(tabID: String) {
        runnerQueue.async { [weak self] in
            guard let self, let session = self.findSessionLocked(id: tabID) else { return }
            if let dispatchID = session.activeDispatchID, var ctx = self.activeDispatches.removeValue(forKey: dispatchID) {
                ctx.cancelAllTimers()
                _ = try? self.mailStore.finishTaskDispatch(
                    dispatchID: dispatchID,
                    status: .cancelled,
                    errorMessage: "用户在 ACP 工作区手动断开会话"
                )
            }
            session.terminate()
            self.removeSessionLocked(session)
            self.onStreamEvent?(.sessionExited(tabID: tabID, status: 0, stderr: ""))
        }
    }

    private func findSessionLocked(id: String) -> HeadlessACPSession? {
        for (_, list) in sessionPool {
            if let found = list.first(where: { $0.id == id }) {
                return found
            }
        }
        return nil
    }

    /// 应用退出或测试结束时同步终止所有后台 ACP 子进程。
    func shutdownAll() {
        runnerQueue.sync {
            idleReapTimer?.cancel()
            idleReapTimer = nil
            for (dispatchID, _) in connectingDispatches {
                cancelledConnectingIDs.insert(dispatchID)
                _ = try? mailStore.finishTaskDispatch(
                    dispatchID: dispatchID,
                    status: .cancelled,
                    errorMessage: "StageBar 退出，握手中的无头会话已终止"
                )
            }
            connectingDispatches.removeAll()
            for (_, var ctx) in activeDispatches {
                ctx.cancelAllTimers()
                _ = try? mailStore.finishTaskDispatch(
                    dispatchID: ctx.prepared.dispatch.dispatchID,
                    status: .cancelled,
                    errorMessage: "StageBar 退出，无头会话已终止"
                )
            }
            activeDispatches.removeAll()
            for (_, sessions) in sessionPool {
                for session in sessions {
                    session.terminate()
                }
            }
            sessionPool.removeAll()
            cancelledConnectingIDs.removeAll()
            refreshPIDSnapshotLocked()
        }
    }

    // MARK: - 内部调度实现（runnerQueue）

    private func dispatchLocked(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        let prepared: PreparedTaskDispatch
        do {
            prepared = try mailStore.prepareTaskDispatch(
                request,
                supportedChannels: [.acp],
                directoryExists: directoryExists
            )
        } catch {
            completion(.failure(error))
            return
        }

        let dispatchID = prepared.dispatch.dispatchID
        guard let launchSpec = commandResolver(prepared.agent) else {
            let msg = "ACP Agent「\(prepared.agent.displayName)」命令路径不可执行：\(prepared.agent.commandPath)"
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .failed, errorMessage: msg)
            completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
            return
        }

        let key = HeadlessSessionKey(
            projectID: prepared.project.id,
            role: prepared.dispatch.role,
            agentID: prepared.agent.agentID
        )
        let canonicalCWD = URL(fileURLWithPath: prepared.dispatch.cwd, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path

        pruneDeadSessionsLocked()

        // 尝试复用已有空闲且 cwd 一致的会话
        if request.reuseSession,
           let reusable = sessionPool[key]?.first(where: {
               $0.state == .idle && $0.isProcessAlive && $0.sessionID != nil && $0.canonicalCWD == canonicalCWD
           }),
           let sid = reusable.sessionID {
            launchTurnOnSessionLocked(
                session: reusable,
                sessionID: sid,
                reused: true,
                prepared: prepared,
                completion: completion
            )
            return
        }

        // 不复用（或 cwd 变化）：释放该 key 下陈旧的空闲会话，避免僵尸进程堆积
        if !request.reuseSession || (sessionPool[key]?.contains(where: { $0.state == .idle && $0.canonicalCWD != canonicalCWD }) == true) {
            let existing = sessionPool[key] ?? []
            var kept: [HeadlessACPSession] = []
            for session in existing {
                if session.state == .idle {
                    session.terminate()
                } else {
                    kept.append(session)
                }
            }
            sessionPool[key] = kept
        }

        let session = HeadlessACPSession(
            key: key,
            cwd: prepared.dispatch.cwd,
            canonicalCWD: canonicalCWD,
            launchSpec: launchSpec,
            defaultModelID: prepared.agent.modelID,
            mcpServersProvider: mcpServersProvider,
            runnerQueue: runnerQueue,
            fileIOQueue: fileIOQueue,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        )
        wireSessionCallbacksLocked(session)
        sessionPool[key, default: []].append(session)
        connectingDispatches[dispatchID] = session
        syncIdleReapTimerLocked()

        session.start { [weak self, weak session] result in
            guard let self, let session else {
                completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: "无头会话已释放")))
                return
            }
            self.connectingDispatches.removeValue(forKey: dispatchID)
            if self.cancelledConnectingIDs.remove(dispatchID) != nil {
                session.terminate()
                self.removeSessionLocked(session)
                completion(.failure(AgentCollaborationError(
                    code: "dispatch_cancelled",
                    message: "任务派发在握手阶段已被取消"
                )))
                return
            }
            self.refreshPIDSnapshotLocked()
            switch result {
            case .success(let sid):
                self.launchTurnOnSessionLocked(
                    session: session,
                    sessionID: sid,
                    reused: false,
                    prepared: prepared,
                    completion: completion
                )
            case .failure(let error):
                self.removeSessionLocked(session)
                _ = try? self.mailStore.finishTaskDispatch(
                    dispatchID: dispatchID,
                    status: .failed,
                    errorMessage: error.localizedDescription
                )
                completion(.failure(error))
            }
        }
        refreshPIDSnapshotLocked()
    }

    private func launchTurnOnSessionLocked(
        session: HeadlessACPSession,
        sessionID: String,
        reused: Bool,
        prepared: PreparedTaskDispatch,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        let dispatchID = prepared.dispatch.dispatchID
        _ = try? mailStore.updateTaskDispatchSession(
            dispatchID: dispatchID,
            acpSessionID: sessionID,
            reusedSession: reused,
            childPID: session.childPID
        )

        let now = nowProvider()
        let idleSecs = timeoutOverrideSeconds ?? TimeInterval(prepared.dispatch.timeoutSeconds)
        let maxDurSecs = maxDurationOverrideSeconds ?? TimeInterval(prepared.maxDurationSeconds)

        var ctx = ActiveDispatchContext(
            prepared: prepared,
            session: session,
            idleTimeoutSeconds: idleSecs,
            maxDurationSeconds: maxDurSecs,
            startedUptime: now,
            lastActivityUptime: now,
            lastHeartbeatPersistedUptime: now
        )
        if idleSecs > 0 {
            ctx.idleWatchdogWork = makeIdleWatchdogWork(dispatchID: dispatchID, delay: idleSecs)
        }
        if maxDurSecs > 0 {
            let maxWork = DispatchWorkItem { [weak self] in
                self?.handleDispatchTimeoutLocked(dispatchID: dispatchID, isMaxDuration: true)
            }
            ctx.maxDurationWork = maxWork
            runnerQueue.asyncAfter(deadline: .now() + maxDurSecs, execute: maxWork)
        }
        activeDispatches[dispatchID] = ctx
        refreshPIDSnapshotLocked()

        let prompt = HeadlessPromptComposer.compose(prepared: prepared)
        onStreamEvent?(.sessionReady(
            tabID: session.id,
            agentID: prepared.agent.agentID,
            agentDisplayName: prepared.agent.displayName,
            commandPath: session.launchSpec.executablePath,
            arguments: session.launchSpec.arguments,
            role: prepared.dispatch.role,
            projectName: prepared.project.displayName,
            taskID: prepared.task.taskID,
            taskTitle: prepared.task.title,
            cwd: prepared.dispatch.cwd,
            childPID: session.childPID,
            acpSessionID: sessionID,
            supportsHTTPMCP: session.supportsHTTPMCP
        ))
        onStreamEvent?(.turnStarted(
            tabID: session.id,
            dispatchID: dispatchID,
            prompt: prompt,
            taskTitle: prepared.task.title
        ))
        session.beginTurn(
            dispatchID: dispatchID,
            taskID: prepared.task.taskID,
            prompt: prompt,
            permissionPolicy: prepared.dispatch.permissionPolicy,
            rolePermissionMode: prepared.roleRecord.permissionMode,
            reused: reused
        )

        let result = TaskDispatchResult(
            dispatchID: dispatchID,
            projectID: prepared.project.id,
            taskID: prepared.task.taskID,
            role: prepared.dispatch.role,
            agentID: prepared.agent.agentID,
            cwd: prepared.dispatch.cwd,
            acpSessionID: sessionID,
            status: .running,
            reusedSession: reused
        )
        completion(.success(result))
    }

    private func cancelLocked(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        let running: TaskDispatchRecord
        do {
            running = try mailStore.findRunningDispatch(
                project: request.project,
                taskID: request.taskID,
                dispatchID: request.dispatchID
            )
        } catch {
            completion(.failure(error))
            return
        }

        let reason = request.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalReason = reason.isEmpty ? "已通过 cancel_dispatch 取消" : String(reason.prefix(TaskDispatchLimits.reasonLength))

        if let connectingSession = connectingDispatches.removeValue(forKey: running.dispatchID) {
            // 握手阶段收到取消：先标记再立即终止，确保握手回调绝不启动 session/prompt 回合
            cancelledConnectingIDs.insert(running.dispatchID)
            connectingSession.terminate()
            removeSessionLocked(connectingSession)
        } else if var ctx = activeDispatches[running.dispatchID] {
            ctx.cancelledByUser = true
            ctx.cancelWatchdogTimers()
            ctx.session.sendCancelNotification()

            // 若子进程未在宽限期内响应 session/cancel，强杀并移除会话
            let session = ctx.session
            let dispatchID = running.dispatchID
            let escalate = DispatchWorkItem { [weak self, weak session] in
                guard let self, let session else { return }
                if session.state == .running || session.activeDispatchID == dispatchID {
                    session.terminate()
                    self.removeSessionLocked(session)
                }
                self.activeDispatches.removeValue(forKey: dispatchID)
                self.refreshPIDSnapshotLocked()
            }
            ctx.cancelWork?.cancel()
            ctx.cancelWork = escalate
            activeDispatches[running.dispatchID] = ctx
            runnerQueue.asyncAfter(deadline: .now() + cancelGraceSeconds, execute: escalate)
        }

        _ = try? mailStore.finishTaskDispatch(
            dispatchID: running.dispatchID,
            status: .cancelled,
            errorMessage: finalReason
        )

        completion(.success(TaskCancelDispatchResult(
            dispatchID: running.dispatchID,
            projectID: running.projectID,
            taskID: running.taskID,
            role: running.role,
            agentID: running.agentID,
            status: .cancelled,
            reason: finalReason
        )))
    }

    // MARK: - 会话回调（回合结束 / 权限拦截 / 崩溃 / 超时 / 活动流）

    private func wireSessionCallbacksLocked(_ session: HeadlessACPSession) {
        let tabID = session.id

        session.onMessageChunk = { [weak self] text in
            self?.onStreamEvent?(.messageChunk(tabID: tabID, text: text))
        }

        session.onThoughtChunk = { [weak self] text in
            self?.onStreamEvent?(.thoughtChunk(tabID: tabID, text: text))
        }

        session.onToolCallUpdate = { [weak self] id, title, status, detail in
            self?.onStreamEvent?(.toolCall(tabID: tabID, id: id, title: title, status: status, detail: detail))
        }

        session.onStreamActivity = { [weak self] dispatchID, isStreamingChunk in
            guard let self, var ctx = self.activeDispatches[dispatchID] else { return }
            let now = self.nowProvider()
            ctx.lastActivityUptime = now
            let shouldPersistHeartbeat = isStreamingChunk
                && self.heartbeatPersistIntervalSeconds > 0
                && (now - ctx.lastHeartbeatPersistedUptime >= self.heartbeatPersistIntervalSeconds)
            if shouldPersistHeartbeat || !isStreamingChunk {
                ctx.lastHeartbeatPersistedUptime = now
            }
            self.activeDispatches[dispatchID] = ctx
            if shouldPersistHeartbeat {
                _ = try? self.mailStore.touchTaskDispatchHeartbeat(
                    dispatchID: dispatchID,
                    fallbackSummary: "🧠 模型流式推理中..."
                )
            }
        }

        session.onInteractivePermissionRequest = { [weak self, weak session] dispatchID, request, reason in
            guard let self else { return false }
            let canPresent = self.canPresentInteractivePermission?() ?? self.enableInteractivePermissionBridge
            guard canPresent, let stream = self.onStreamEvent else {
                return false
            }
            stream(.permissionRequested(tabID: tabID, dispatchID: dispatchID, request: request, reason: reason))

            if self.interactiveApprovalTimeoutSeconds > 0 {
                let timeoutSecs = self.interactiveApprovalTimeoutSeconds
                let displaySecs = max(1, Int(timeoutSecs.rounded()))
                let work = DispatchWorkItem { [weak self, weak session] in
                    guard let self, let session else { return }
                    guard let expired = session.expireInteractivePermission(timeoutSeconds: displaySecs) else { return }
                    self.onStreamEvent?(.turnFinished(tabID: tabID, dispatchID: expired.dispatchID, error: expired.reason))
                    if let activeID = expired.dispatchID {
                        self.handlePermissionBlockedLocked(dispatchID: activeID, reason: expired.reason)
                    }
                }
                if let dispatchID, var ctx = self.activeDispatches[dispatchID] {
                    ctx.approvalTimeoutWork?.cancel()
                    ctx.approvalTimeoutWork = work
                    self.activeDispatches[dispatchID] = ctx
                }
                self.runnerQueue.asyncAfter(deadline: .now() + timeoutSecs, execute: work)
            }
            return true
        }

        session.onInteractivePermissionResolved = { [weak self] dispatchID in
            guard let self, let dispatchID, var ctx = self.activeDispatches[dispatchID] else { return }
            ctx.approvalTimeoutWork?.cancel()
            ctx.approvalTimeoutWork = nil
            ctx.lastActivityUptime = self.nowProvider()
            self.activeDispatches[dispatchID] = ctx
        }

        session.onToolActivity = { [weak self] dispatchID, summary, execLog, stderrTail in
            guard let self else { return }
            _ = try? self.mailStore.updateTaskDispatchActivity(
                dispatchID: dispatchID,
                lastToolCall: summary,
                executionLog: execLog,
                stderrTail: stderrTail
            )
        }

        session.onPermissionBlocked = { [weak self] dispatchID, reason in
            self?.handlePermissionBlockedLocked(dispatchID: dispatchID, reason: reason)
        }

        session.onTurnFinished = { [weak self, weak session] dispatchID, rpcError in
            guard let self else { return }
            self.onStreamEvent?(.turnFinished(tabID: tabID, dispatchID: dispatchID, error: rpcError))
            guard let dispatchID, var ctx = self.activeDispatches.removeValue(forKey: dispatchID) else {
                self.refreshPIDSnapshotLocked()
                return
            }
            ctx.cancelAllTimers()
            defer { self.refreshPIDSnapshotLocked() }

            if let session {
                if let rpcError, !rpcError.isEmpty {
                    session.appendExecutionLog("❌ 回合返回错误：\(rpcError)")
                } else {
                    session.appendExecutionLog("✅ 回合结束")
                }
                _ = try? self.mailStore.updateTaskDispatchActivity(
                    dispatchID: dispatchID,
                    lastToolCall: nil,
                    executionLog: session.currentExecutionLog(),
                    stderrTail: session.lastStderrSnippet,
                    requireRunning: false
                )
            }

            if ctx.cancelledByUser || ctx.blockedByPermission {
                return
            }

            let reason: String
            let statusIfUpdated: TaskDispatchStatus
            if let rpcError, !rpcError.isEmpty {
                reason = "ACP 无头执行返回错误：\(rpcError)"
                statusIfUpdated = .failed
            } else {
                reason = "ACP 无头子 Agent 回合已结束，但未调用 update_task 回写任务状态（version 仍为 \(ctx.prepared.dispatch.baseTaskVersion)）"
                statusIfUpdated = .completed
            }
            do {
                let escalated = try self.mailStore.finalizeTaskDispatchWithFallback(
                    projectID: ctx.prepared.project.id,
                    taskID: ctx.prepared.task.taskID,
                    dispatchID: dispatchID,
                    baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                    expectedRole: ctx.prepared.dispatch.role,
                    reason: reason,
                    statusIfTaskUpdated: statusIfUpdated
                )
                // 后台 ACP 流水线自动交棒：若本轮无报错且未熔断，且子 Agent 已把任务流转给另一个绑定 ACP 的角色（如 developer ⇄ reviewer），
                // 自动在后台接力派发下一跳，无需人类在中间开 Timer 或手动传话；直到任务流回 owner 或进入终态/熔断再亮 Owner 红点。
                if !escalated, (rpcError == nil || rpcError?.isEmpty == true),
                   let nextRole = self.mailStore.nextAutoHandoffRole(
                       projectID: ctx.prepared.project.id,
                       taskID: ctx.prepared.task.taskID,
                       previousRole: ctx.prepared.dispatch.role,
                       baseVersion: ctx.prepared.dispatch.baseTaskVersion
                   ) {
                    let nextRequest = TaskDispatchRequest(
                        project: ctx.prepared.project.id,
                        taskID: ctx.prepared.task.taskID,
                        role: nextRole,
                        instruction: "上一阶段角色（\(ctx.prepared.dispatch.role)）已完成并流转给你，请先读取关联协作单与任务上下文，按职责执行并调用 update_task 回写结果。",
                        reuseSession: true,
                        timeoutSeconds: ctx.prepared.dispatch.timeoutSeconds,
                        maxDurationSeconds: ctx.prepared.maxDurationSeconds
                    )
                    self.dispatch(nextRequest) { handoffResult in
                        if case .failure(let err) = handoffResult {
                            headlessACPLogger.error("Auto-handoff dispatch to \(nextRole, privacy: .public) failed: \(err.localizedDescription)")
                        }
                    }
                }
            } catch {
                headlessACPLogger.error("finalizeTaskDispatchWithFallback (turn finished) failed: \(error.localizedDescription)")
            }
        }

        session.onUnexpectedExit = { [weak self, weak session] dispatchID, status, stderr in
            guard let self else { return }
            self.onStreamEvent?(.sessionExited(tabID: tabID, status: status, stderr: stderr))
            if let session {
                self.removeSessionLocked(session)
            }
            guard let dispatchID, var ctx = self.activeDispatches.removeValue(forKey: dispatchID) else {
                self.refreshPIDSnapshotLocked()
                return
            }
            ctx.cancelAllTimers()
            defer { self.refreshPIDSnapshotLocked() }

            if ctx.cancelledByUser || ctx.blockedByPermission {
                return
            }

            let detail = stderr.isEmpty ? "" : "：\(stderr)"
            let reason = "ACP 无头进程异常退出（exit \(status)）\(detail)"
            if let session {
                session.appendExecutionLog("💥 进程异常退出（exit \(status)）")
                _ = try? self.mailStore.updateTaskDispatchActivity(
                    dispatchID: dispatchID,
                    lastToolCall: nil,
                    executionLog: session.currentExecutionLog(),
                    stderrTail: stderr,
                    requireRunning: false
                )
            }
            do {
                _ = try self.mailStore.finalizeTaskDispatchWithFallback(
                    projectID: ctx.prepared.project.id,
                    taskID: ctx.prepared.task.taskID,
                    dispatchID: dispatchID,
                    baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                    expectedRole: ctx.prepared.dispatch.role,
                    reason: reason,
                    statusIfTaskUpdated: .failed
                )
            } catch {
                headlessACPLogger.error("finalizeTaskDispatchWithFallback (exit) failed: \(error.localizedDescription)")
            }
        }
    }

    private func makeIdleWatchdogWork(dispatchID: String, delay: TimeInterval) -> DispatchWorkItem {
        let work = DispatchWorkItem { [weak self] in
            self?.checkIdleWatchdogLocked(dispatchID: dispatchID)
        }
        runnerQueue.asyncAfter(deadline: .now() + max(0.01, delay), execute: work)
        return work
    }

    private func checkIdleWatchdogLocked(dispatchID: String) {
        guard var ctx = activeDispatches[dispatchID] else { return }
        guard !ctx.cancelledByUser, !ctx.blockedByPermission, ctx.idleTimeoutSeconds > 0 else { return }

        // 若当前正展示前台交互权限卡片，由独立的 `approvalTimeoutWork`（默认 60s）接管计时，不重复按无活性熔断
        if ctx.session.pendingPermissionReason != nil {
            ctx.idleWatchdogWork = makeIdleWatchdogWork(dispatchID: dispatchID, delay: ctx.idleTimeoutSeconds)
            activeDispatches[dispatchID] = ctx
            return
        }

        let now = nowProvider()
        let elapsed = max(0, now - ctx.lastActivityUptime)
        // 预留 5ms 时钟抖动容差：若期间有过流式输出或工具活动，则按剩余静默预算顺延下一次检查
        if elapsed + 0.005 < ctx.idleTimeoutSeconds {
            let remaining = max(0.02, ctx.idleTimeoutSeconds - elapsed)
            ctx.idleWatchdogWork = makeIdleWatchdogWork(dispatchID: dispatchID, delay: remaining)
            activeDispatches[dispatchID] = ctx
            return
        }

        handleDispatchTimeoutLocked(dispatchID: dispatchID, isMaxDuration: false)
    }

    private func handlePermissionBlockedLocked(dispatchID: String, reason: String) {
        guard var ctx = activeDispatches[dispatchID] else { return }
        guard !ctx.cancelledByUser, !ctx.blockedByPermission else { return }
        ctx.blockedByPermission = true
        ctx.cancelWatchdogTimers()
        activeDispatches[dispatchID] = ctx

        _ = try? mailStore.updateTaskDispatchActivity(
            dispatchID: dispatchID,
            lastToolCall: "⛔ 权限拦截",
            executionLog: ctx.session.currentExecutionLog(),
            stderrTail: ctx.session.lastStderrSnippet,
            requireRunning: false
        )
        do {
            _ = try mailStore.escalateTaskForBlockedPermission(
                projectID: ctx.prepared.project.id,
                taskID: ctx.prepared.task.taskID,
                dispatchID: dispatchID,
                role: ctx.prepared.dispatch.role,
                reason: reason
            )
        } catch {
            headlessACPLogger.error("escalateTaskForBlockedPermission failed: \(error.localizedDescription)")
        }

        // 给子进程一个短暂机会响应 session/cancel 结束当前回合；若卡住则终止该会话
        let sess = ctx.session
        runnerQueue.asyncAfter(deadline: .now() + cancelGraceSeconds) { [weak self, weak sess] in
            guard let self, let sess else { return }
            if sess.state == .running || sess.activeDispatchID == dispatchID {
                sess.terminate()
                self.removeSessionLocked(sess)
                self.onStreamEvent?(.sessionExited(tabID: sess.id, status: 0, stderr: ""))
            }
            self.activeDispatches.removeValue(forKey: dispatchID)
            self.refreshPIDSnapshotLocked()
        }
    }

    private func handleDispatchTimeoutLocked(dispatchID: String, isMaxDuration: Bool) {
        guard var ctx = activeDispatches.removeValue(forKey: dispatchID) else { return }
        ctx.cancelAllTimers()
        guard !ctx.cancelledByUser, !ctx.blockedByPermission else { return }

        let limitSecs = isMaxDuration
            ? max(1, Int(ctx.maxDurationSeconds.rounded()))
            : max(1, Int(ctx.idleTimeoutSeconds.rounded()))
        let pendingPermReason = ctx.session.pendingPermissionReason
        let progressed = mailStore.hasTaskProgressedSinceDispatch(
            projectID: ctx.prepared.project.id,
            taskID: ctx.prepared.task.taskID,
            baseVersion: ctx.prepared.dispatch.baseTaskVersion,
            expectedRole: ctx.prepared.dispatch.role
        )

        // 若子 Agent 已经成功调用过 update_task 提交了任务进展（仅收尾总结文本未结束），绝不误报超时失败，仅发软取消让会话回到 idle 可继续复用。
        if progressed && pendingPermReason == nil {
            let note = isMaxDuration
                ? "✓ 任务状态已提交，收尾达到总时长上限 \(limitSecs)s，温和收束并保留热会话"
                : "✓ 任务状态已提交，收尾静默达 \(limitSecs)s，温和收束并保留热会话"
            ctx.session.appendExecutionLog(note)
            _ = try? mailStore.updateTaskDispatchActivity(
                dispatchID: dispatchID,
                lastToolCall: nil,
                executionLog: ctx.session.currentExecutionLog(),
                stderrTail: ctx.session.lastStderrSnippet,
                requireRunning: false
            )
            ctx.session.sendCancelNotification()
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .completed)
            onStreamEvent?(.turnFinished(tabID: ctx.session.id, dispatchID: dispatchID, error: nil))
            refreshPIDSnapshotLocked()
            return
        }

        let reason: String
        if let pendingPermReason, !pendingPermReason.isEmpty {
            reason = "ACP 等待权限审批超时（超过 \(limitSecs) 秒未获处理）：\(pendingPermReason)"
        } else if isMaxDuration {
            reason = "ACP 无头执行总时长达到上限（超过 \(limitSecs) 秒未完成）"
        } else {
            reason = "ACP 无头执行无响应超时（连续 \(limitSecs) 秒无流式输出或工具活动）"
        }
        ctx.session.appendExecutionLog("⏱ \(reason)")
        _ = try? mailStore.updateTaskDispatchActivity(
            dispatchID: dispatchID,
            lastToolCall: nil,
            executionLog: ctx.session.currentExecutionLog(),
            stderrTail: ctx.session.lastStderrSnippet,
            requireRunning: false
        )

        ctx.session.sendCancelNotification()
        onStreamEvent?(.turnFinished(tabID: ctx.session.id, dispatchID: dispatchID, error: reason))
        do {
            _ = try mailStore.finalizeTaskDispatchWithFallback(
                projectID: ctx.prepared.project.id,
                taskID: ctx.prepared.task.taskID,
                dispatchID: dispatchID,
                baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                expectedRole: ctx.prepared.dispatch.role,
                reason: reason,
                statusIfTaskUpdated: .failed
            )
        } catch {
            headlessACPLogger.error("finalizeTaskDispatchWithFallback (timeout) failed: \(error.localizedDescription)")
        }

        // 超时后若未快速退出，强杀子进程并移出池
        let session = ctx.session
        runnerQueue.asyncAfter(deadline: .now() + cancelGraceSeconds) { [weak self, weak session] in
            guard let self, let session else { return }
            if session.state == .running || session.activeDispatchID == dispatchID {
                session.terminate()
                self.removeSessionLocked(session)
                self.onStreamEvent?(.sessionExited(tabID: session.id, status: 0, stderr: ""))
            }
            self.refreshPIDSnapshotLocked()
        }
    }

    private func pruneDeadSessionsLocked() {
        for (key, list) in sessionPool {
            let alive = list.filter { $0.state != .dead && ($0.state == .connecting || $0.isProcessAlive) }
            if alive.isEmpty {
                sessionPool.removeValue(forKey: key)
            } else {
                sessionPool[key] = alive
            }
        }
        refreshPIDSnapshotLocked()
        syncIdleReapTimerLocked()
    }

    private func removeSessionLocked(_ target: HeadlessACPSession) {
        if var list = sessionPool[target.key] {
            list.removeAll(where: { $0 === target })
            if list.isEmpty {
                sessionPool.removeValue(forKey: target.key)
            } else {
                sessionPool[target.key] = list
            }
        }
        refreshPIDSnapshotLocked()
        syncIdleReapTimerLocked()
    }

    /// 仅在 `sessionPool` 非空且启用了 TTL 时维持后台定时回收器，池为空时立即停止，避免无意义唤醒。
    private func syncIdleReapTimerLocked() {
        let shouldRun = idleSessionTTLSeconds > 0 && !sessionPool.isEmpty
        if shouldRun {
            guard idleReapTimer == nil else { return }
            let interval = min(max(idleSessionTTLSeconds / 2, 0.1), 30)
            let timer = DispatchSource.makeTimerSource(queue: runnerQueue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                self?.reapIdleSessionsLocked(now: Date())
            }
            idleReapTimer = timer
            timer.resume()
        } else {
            idleReapTimer?.cancel()
            idleReapTimer = nil
        }
    }

    private func reapIdleSessionsLocked(now: Date) {
        guard idleSessionTTLSeconds > 0 else { return }
        var reapedCount = 0
        for (key, list) in sessionPool {
            var kept: [HeadlessACPSession] = []
            for session in list {
                let isReferenced = activeDispatches.values.contains(where: { $0.session === session })
                    || connectingDispatches.values.contains(where: { $0 === session })
                if !isReferenced,
                   session.state == .idle,
                   now.timeIntervalSince(session.lastIdleAt) >= idleSessionTTLSeconds {
                    session.terminate()
                    onStreamEvent?(.sessionExited(tabID: session.id, status: 0, stderr: ""))
                    reapedCount += 1
                } else if session.state != .dead && (session.state == .connecting || session.isProcessAlive) {
                    kept.append(session)
                }
            }
            if kept.isEmpty {
                sessionPool.removeValue(forKey: key)
            } else {
                sessionPool[key] = kept
            }
        }
        if reapedCount > 0 {
            headlessACPLogger.info("Reaped \(reapedCount) idle headless ACP session(s) exceeding TTL \(Int(self.idleSessionTTLSeconds))s")
        }
        refreshPIDSnapshotLocked()
        syncIdleReapTimerLocked()
    }

    private func refreshPIDSnapshotLocked() {
        var pids = Set<pid_t>()
        for (_, list) in sessionPool {
            for session in list {
                if let pid = session.childPID {
                    pids.insert(pid)
                }
            }
        }
        statsLock.lock()
        knownChildPIDs = pids
        statsLock.unlock()
    }
}

// MARK: - 6. 统一多态调度路由器（基于 AgentRegistry，消除通道硬编码分支）

final class TaskDispatchRouter: TaskDispatchRouting, @unchecked Sendable {
    let registry: AgentRegistry
    var acpRunner: HeadlessACPRunner { registry.sharedACPRunner }

    init(registry: AgentRegistry) {
        self.registry = registry
    }

    convenience init(acpRunner: HeadlessACPRunner) {
        self.init(registry: AgentRegistry(
            mailStore: acpRunner.mailStore,
            sharedACPRunner: acpRunner
        ))
    }

    func dispatchTask(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        if let agentID = registry.mailStore.resolveBoundAgentID(
            project: request.project,
            taskID: request.taskID,
            role: request.role
        ), let agent = registry.agent(for: agentID) {
            agent.dispatch(request, completion: completion)
            return
        }
        // 未解析到可执行 Agent（任务不存在 / 角色未分配 / 通道不支持 / Agent 已归档）时，
        // 交由统一前置校验返回精确的结构化错误码。
        registry.sharedACPRunner.dispatch(request, completion: completion)
    }

    func cancelDispatch(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        if let running = try? registry.mailStore.findRunningDispatch(
            project: request.project,
            taskID: request.taskID,
            dispatchID: request.dispatchID
        ), let agent = registry.agent(for: running.agentID) {
            agent.cancel(request, completion: completion)
            return
        }
        registry.sharedACPRunner.cancel(request, completion: completion)
    }
}
