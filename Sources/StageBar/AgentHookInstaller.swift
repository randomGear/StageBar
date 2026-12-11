import Darwin
import Foundation

/// 管理 GUI Agent 的生命周期 Hook：托管上报脚本、把条目合并进各家配置文件、无痕卸载。
///
/// 所有对外部配置文件的写入都遵守「只合并、不覆盖、可无痕卸载、写入前先备份」：
/// - 保留用户已有的每一个字段与条目，只追加（去重）指向 `stagebar-signal.sh` 的条目；
/// - 第一次修改某个文件之前先把它备份成 `<原路径>.stagebar.bak`（已有备份则不覆盖）；
/// - 文件不是合法 JSON、或结构对不上时直接报错，绝不写入；
/// - 启用时记下「哪些容器是 StageBar 创建的」，卸载时连同这些空容器一起收回。
///
/// 纯函数 + 文件操作，不依赖主线程；根目录通过参数注入，离线测试不会碰真实的用户目录。
enum AgentHookInstaller {
    // MARK: - 结果

    struct InstallationSummary: Equatable {
        let kind: SupportedAgentKind
        let bundleID: String
        let configFile: URL
        /// 写入前保留的原始配置；文件原本不存在时为 nil。
        let backupFile: URL?
        /// 这次新追加的 Handler 数量（重复启用时为 0）。
        let addedHandlers: Int
    }

    struct RemovalSummary: Equatable {
        let kind: SupportedAgentKind
        let removedHandlers: Int
        /// 配置文件原本就是 StageBar 创建的，移除后已经删掉。
        let removedConfigFile: Bool
        /// 启用之后配置被别的原因改过，与备份不再一致，备份保留。
        let keptBackup: Bool
    }

    enum InstallerError: Error, LocalizedError, Equatable {
        case unreadable(URL)
        /// 不是合法 JSON，或顶层不是对象。
        case malformed(URL)
        /// 用户自己把 Hook 总开关关掉了。
        case hooksDisabled(URL)
        case unexpectedType(key: String, file: URL)
        case writeFailed(URL, String)
        case backupFailed(URL, String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let url):
                return "无法读取 \(url.path)"
            case .malformed(let url):
                return "\(url.path) 不是合法的 JSON 对象，StageBar 不会修改它"
            case .hooksDisabled(let url):
                return "\(url.path) 里的 Hook 总开关是关闭状态，StageBar 不会替你打开；请手动开启后再启用"
            case .unexpectedType(let key, let file):
                return "\(file.path) 里的「\(key)」结构与预期不符，StageBar 不会修改它"
            case .writeFailed(let url, let reason):
                return "写入 \(url.path) 失败：\(reason)"
            case .backupFailed(let url, let reason):
                return "备份 \(url.path) 失败：\(reason)"
            }
        }
    }

    // MARK: - 常量

    /// 托管脚本的版本；脚本第 2 行写着同一个数字，不一致就在启动 / 启用时静默更新。
    static let scriptVersion = 1
    static let scriptFileName = "stagebar-signal.sh"
    static let backupSuffix = ".stagebar.bak"
    /// Antigravity 把这两个事件写成 `{ matcher, hooks: [...] }` 分组，其余事件是 Handler 列表。
    private static let groupedEvents: Set<String> = ["PreToolUse", "PostToolUse"]

    static func defaultStageBarDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".stagebar", isDirectory: true)
    }

    static func scriptURL(stageBarDirectory: URL) -> URL {
        stageBarDirectory.appendingPathComponent("bin", isDirectory: true).appendingPathComponent(scriptFileName)
    }

    static func configURL(for kind: SupportedAgentKind, homeDirectory: URL) -> URL {
        let raw = homeDirectory.appendingPathComponent(kind.hookConfigRelativePath ?? "")
        return AgentMCPConfigInstaller.resolveSymlinkedConfigURL(raw)
    }

    static func backupURL(forConfig config: URL) -> URL {
        URL(fileURLWithPath: config.path + backupSuffix)
    }

    /// 各家配置里要挂的事件。不能照抄同一张表：
    /// - MiniMax 没有 `PostToolUseFailure`，而且它的文档写明「文件里出现无效内容会让整个文件的
    ///   Hook 全部失效」，写一个它不认识的事件等于把用户自己的 Hook 一起关掉；
    /// - Antigravity（Gemini 的可选 Hook）只写不参与拦截的事件。它的 `PreToolUse` 文档要求输出
    ///   `decision`，而托管脚本按约定不输出任何内容，这个组合在该引擎里的行为没法离线验证。
    static func hookEvents(for kind: SupportedAgentKind) -> [String] {
        switch kind {
        case .zcode:
            return ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                    "PostToolUse", "PostToolUseFailure", "Stop"]
        case .minimaxCode:
            return ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                    "PostToolUse", "Stop"]
        case .gemini:
            return ["SessionStart", "PreInvocation", "PostInvocation", "Stop"]
        }
    }

    // MARK: - 托管脚本

    /// 纯 bash 3.2（macOS 自带），不依赖 python / jq：`/usr/bin/python3` 在没装命令行工具的机器上
    /// 会弹安装对话框，解释器启动也要几十毫秒。
    ///
    /// 硬性约定：无论发生什么，脚本始终 `exit 0` 且 stdout 为空——Agent 把非 0 退出码 / 非空 stdout
    /// 当成「阻断 / 拒绝」指令，这里只做「写一个状态文件」这一件副作用。
    static let scriptSource = ##"""
    #!/bin/bash
    # stagebar-signal-version: 1
    # StageBar「GUI Agent 工作状态信号中心」的上报脚本，由 StageBar 托管，请勿手改。
    # 用法：stagebar-signal.sh --bundle <bundleId> --event <eventName>

    export LC_ALL=C
    PATH=/usr/bin:/bin

    STAGEBAR_ROOT="${HOME}/.stagebar"
    SIGNAL_DIR="${STAGEBAR_ROOT}/signals"

    bundle="" event="" session=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --bundle)  if [ $# -ge 2 ]; then bundle="$2";  shift; fi ;;
        --event)   if [ $# -ge 2 ]; then event="$2";   shift; fi ;;
        --session) if [ $# -ge 2 ]; then session="$2"; shift; fi ;;
      esac
      shift
    done

    report() {
      case "$bundle" in
        ""|*[!A-Za-z0-9._-]*) return ;;
      esac
      case "$event" in
        UserPromptSubmit|PreInvocation|PreToolUse|PostToolUse|PostToolUseFailure|BeforeAgent|BeforeTool|AfterTool)
          state="working" ;;
        PermissionRequest)
          state="waiting" ;;
        Stop|PostInvocation|AfterAgent|SessionEnd|SessionStart)
          state="idle" ;;
        *)
          return ;;
      esac

      # stdin 是 Agent 传入的事件 JSON（可选）。一直读到 EOF 再退出：对方可能还在写，提前走人会
      # 让它撞上 broken pipe。只有开头一段用于解析。
      payload="" line=""
      while IFS= read -r -t 1 line || [ -n "$line" ]; do
        if [ "${#payload}" -lt 65536 ]; then payload="$payload$line"; fi
        line=""
      done

      sid=""
      for key in session_id sessionId conversationId conversation_id; do
        key_re="\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]+)\""
        if [[ "$payload" =~ $key_re ]]; then sid="${BASH_REMATCH[1]}"; break; fi
      done
      if [ -z "$sid" ]; then
        for candidate in "$session" "$ZCODE_SESSION_ID" "$CLAUDE_SESSION_ID" "$MINIMAX_SESSION_ID"; do
          case "$candidate" in
            ""|*'$'*) continue ;;
          esac
          sid="$candidate"
          break
        done
      fi
      sid="${sid//[^A-Za-z0-9._-]/_}"
      sid="${sid:0:64}"
      [ -n "$sid" ] || sid="default"

      tool=""
      for key in tool_name toolName; do
        key_re="\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]+)\""
        if [[ "$payload" =~ $key_re ]]; then tool="${BASH_REMATCH[1]}"; break; fi
      done
      if [ -z "$tool" ]; then
        nested_re='"tool(Call)?"[[:space:]]*:[[:space:]]*\{'
        if [[ "$payload" =~ $nested_re ]]; then
          rest="${payload#*"${BASH_REMATCH[0]}"}"
          name_re='"name"[[:space:]]*:[[:space:]]*"([^"]+)"'
          if [[ "$rest" =~ $name_re ]]; then tool="${BASH_REMATCH[1]}"; fi
        fi
      fi
      tool="${tool//[^A-Za-z0-9_.:@-]/_}"
      tool="${tool:0:40}"
      if [ -n "$tool" ]; then detail="$event: $tool"; else detail="$event"; fi
      safe_bundle="${bundle//[^A-Za-z0-9._-]/_}"

      if [ -d "$STAGEBAR_ROOT" ]; then
        [ -d "$SIGNAL_DIR" ] || mkdir -p "$SIGNAL_DIR" 2>/dev/null
        if [ -d "$SIGNAL_DIR" ]; then
          tmp="$SIGNAL_DIR/.tmp-$$-$RANDOM"
          printf '{"bundleId":"%s","sessionId":"%s","state":"%s","event":"%s","detail":"%s","ts":%s}\n' \
            "$safe_bundle" "$sid" "$state" "$event" "$detail" "$(date +%s)" >| "$tmp" 2>/dev/null
          if [ -s "$tmp" ]; then
            mv -f "$tmp" "$SIGNAL_DIR/$safe_bundle-$sid.json" 2>/dev/null
          fi
        fi
      fi
    }

    report >/dev/null 2>&1
    exit 0
    """##

    /// 当前磁盘上的脚本版本；文件不存在或读不出版本行为 nil。
    static func installedScriptVersion(stageBarDirectory: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: scriptURL(stageBarDirectory: stageBarDirectory)) else {
            return nil
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 2048)) ?? Data()
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let marker = "# stagebar-signal-version: "
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).prefix(8) {
            guard let range = line.range(of: marker) else { continue }
            return Int(line[range.upperBound...].trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// 启动时的维护：已经启用过（脚本存在）才检查版本并静默更新；没启用过就不凭空建目录。
    @discardableResult
    static func updateScriptIfNeeded(stageBarDirectory: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: scriptURL(stageBarDirectory: stageBarDirectory).path),
              installedScriptVersion(stageBarDirectory: stageBarDirectory) != scriptVersion
        else { return false }
        try writeScript(stageBarDirectory: stageBarDirectory)
        return true
    }

    private static func writeScript(stageBarDirectory: URL) throws {
        let url = scriptURL(stageBarDirectory: stageBarDirectory)
        do {
            try writeAtomically(Data(scriptSource.utf8), to: url, permissions: 0o755)
        } catch let error as InstallerError {
            throw error
        } catch {
            throw InstallerError.writeFailed(url, error.localizedDescription)
        }
    }

    // MARK: - 启用 / 停用

    /// 写入 / 更新托管脚本，并把 Hook 条目合并进配置文件。重复调用是幂等的。
    static func install(
        for kind: SupportedAgentKind,
        bundleID: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) throws -> InstallationSummary {
        let resolvedBundleID = kind.bundleIDs.contains(bundleID) ? bundleID : kind.primaryBundleID
        let config = configURL(for: kind, homeDirectory: homeDirectory)
        let scriptPath = scriptURL(stageBarDirectory: stageBarDirectory).path
        var states = loadStates(stageBarDirectory: stageBarDirectory)
        var record = states[kind.rawValue] ?? StateRecord(configPath: config.path, bundleID: resolvedBundleID)
        record.bundleID = resolvedBundleID

        let fileExisted = FileManager.default.fileExists(atPath: config.path)
        let root: NSMutableDictionary = fileExisted ? try readObject(at: config) : NSMutableDictionary()

        // 先在内存里合并：结构对不上 / 总开关被关都在这里抛错，此时配置文件与托管脚本都还没被碰过。
        let added = try merge(kind, bundleID: resolvedBundleID, scriptPath: scriptPath,
                              into: root, record: &record, file: config)
        try writeScript(stageBarDirectory: stageBarDirectory)
        let inheritedStageBarCreated = AgentMCPConfigInstaller.didCreateConfigFile(
            at: config, for: kind, stageBarDirectory: stageBarDirectory
        )
        let stageBarOwnsFile = record.createdFile || !fileExisted || inheritedStageBarCreated
        if added > 0 || !fileExisted {
            if fileExisted && !stageBarOwnsFile { try backupOnce(original: config) }
            try write(root, to: config, isExistingFile: fileExisted, kind: kind)
        }
        record.createdFile = stageBarOwnsFile
        record.installedAt = Date().timeIntervalSince1970
        states[kind.rawValue] = record
        try saveStates(states, stageBarDirectory: stageBarDirectory)

        let backup = backupURL(forConfig: config)
        return InstallationSummary(
            kind: kind,
            bundleID: resolvedBundleID,
            configFile: config,
            backupFile: FileManager.default.fileExists(atPath: backup.path) ? backup : nil,
            addedHandlers: added
        )
    }

    /// 只移除包含 `stagebar-signal.sh` 的条目；StageBar 自己建的空容器、总开关、配置文件一并收回。
    static func uninstall(
        for kind: SupportedAgentKind,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) throws -> RemovalSummary {
        let config = configURL(for: kind, homeDirectory: homeDirectory)
        var states = loadStates(stageBarDirectory: stageBarDirectory)
        let record = states[kind.rawValue]

        guard FileManager.default.fileExists(atPath: config.path) else {
            states[kind.rawValue] = nil
            try saveStates(states, stageBarDirectory: stageBarDirectory)
            try removeScriptIfUnused(stageBarDirectory: stageBarDirectory, states: states)
            return RemovalSummary(kind: kind, removedHandlers: 0, removedConfigFile: false, keptBackup: false)
        }

        // 配置读不出来就不动它：宁可留着自己的条目，也不能在看不懂文件的情况下写回去。
        let root = try readObject(at: config)
        var removed = 0
        var mutated = false

        switch kind {
        case .zcode:
            if let hooks = root["hooks"] as? NSMutableDictionary {
                if let events = hooks["events"] as? NSMutableDictionary {
                    removed = removeScriptEntries(from: events, kind: kind)
                    mutated = removed > 0
                    mutated = removeCreatedEvents(record, from: events) || mutated
                    if record?.createdContainers.contains("hooks.events") == true, events.count == 0 {
                        hooks.removeObject(forKey: "events")
                        mutated = true
                    }
                }
                // 总开关是 StageBar 写的才收回，配置回到启用前的样子；用户自己写的从不动
                if record?.addedEnabledFlag == true, (hooks["enabled"] as? Bool) == true {
                    hooks.removeObject(forKey: "enabled")
                    mutated = true
                }
                if record?.createdContainers.contains("hooks") == true, hooks.count == 0 {
                    root.removeObject(forKey: "hooks")
                    mutated = true
                }
            }

        case .minimaxCode:
            if let hooks = root["hooks"] as? NSMutableDictionary {
                removed = removeScriptEntries(from: hooks, kind: kind)
                mutated = removed > 0
                mutated = removeCreatedEvents(record, from: hooks) || mutated
                if record?.addedEnabledFlag == true, (root["enabled"] as? Bool) == true {
                    root.removeObject(forKey: "enabled")
                    mutated = true
                }
                if record?.createdContainers.contains("hooks") == true, hooks.count == 0 {
                    root.removeObject(forKey: "hooks")
                    mutated = true
                }
            }

        case .gemini:
            if let container = root["stagebar-signal"] as? NSMutableDictionary {
                removed = removeScriptEntries(from: container, kind: kind)
                mutated = removed > 0
                // 这个顶层键是 StageBar 自己的名字，里面清空的数组都是我们的残留
                mutated = removeEmptyArrays(in: container) || mutated
                if record?.addedEnabledFlag == true, (container["enabled"] as? Bool) == true {
                    container.removeObject(forKey: "enabled")
                    mutated = true
                }
                if container.count == 0 {
                    root.removeObject(forKey: "stagebar-signal")
                    mutated = true
                }
            }
        }

        var removedConfigFile = false
        if record?.createdFile == true, root.count == 0 {
            // 文件本来就是 StageBar 建的，现在又空了
            try FileManager.default.removeItem(at: config)
            removedConfigFile = true
        } else if mutated {
            try write(root, to: config, isExistingFile: true, kind: kind)
        }

        // 卸载后的配置与备份一致，或文件原本就是 StageBar 建的且已删空，备份就没有存在的必要了；
        // 用户在启用之后改过别的内容则保留。
        let backup = backupURL(forConfig: config)
        var keptBackup = false
        if FileManager.default.fileExists(atPath: backup.path) {
            let matchesBackup = !removedConfigFile
                && ((try? readObject(at: backup))?.isEqual(to: root) ?? false)
            if removedConfigFile || matchesBackup {
                try? FileManager.default.removeItem(at: backup)
            } else {
                keptBackup = true
            }
        }

        states[kind.rawValue] = nil
        try saveStates(states, stageBarDirectory: stageBarDirectory)
        try removeScriptIfUnused(stageBarDirectory: stageBarDirectory, states: states)

        return RemovalSummary(kind: kind, removedHandlers: removed, removedConfigFile: removedConfigFile,
                              keptBackup: keptBackup)
    }

    // MARK: - 查询

    static func setupState(
        for kind: SupportedAgentKind,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentHookSetupState {
        let config = configURL(for: kind, homeDirectory: homeDirectory)
        guard FileManager.default.fileExists(atPath: config.path) else {
            return AgentHookSetupState(configFileURL: nil)
        }
        do {
            let root = try readObject(at: config)
            var installed = false
            var disabled = false
            switch kind {
            case .zcode:
                if let hooks = root["hooks"] as? NSDictionary {
                    disabled = (hooks["enabled"] as? Bool) == false
                    installed = tableContainsScript(hooks["events"], kind: kind)
                }
            case .minimaxCode:
                disabled = (root["enabled"] as? Bool) == false
                installed = tableContainsScript(root["hooks"], kind: kind)
            case .gemini:
                if let container = root["stagebar-signal"] as? NSDictionary {
                    disabled = (container["enabled"] as? Bool) == false
                    installed = tableContainsScript(container, kind: kind)
                }
            }
            return AgentHookSetupState(configFileURL: config, isInstalled: installed,
                                       isExplicitlyDisabled: disabled, readError: nil)
        } catch {
            return AgentHookSetupState(configFileURL: config, readError: "不是合法 JSON 或无法读取")
        }
    }

    /// 只包含 StageBar 自己要追加的内容的配置片段（「复制 Hook 配置」用），不含用户的任何字段。
    static func previewConfigSnippet(
        for kind: SupportedAgentKind,
        bundleID: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) -> String {
        let resolved = bundleID.flatMap { kind.bundleIDs.contains($0) ? $0 : nil } ?? kind.primaryBundleID
        let root = NSMutableDictionary()
        var record = StateRecord(configPath: "", bundleID: resolved)
        _ = try? merge(kind, bundleID: resolved, scriptPath: scriptURL(stageBarDirectory: stageBarDirectory).path,
                       into: root, record: &record, file: configURL(for: kind, homeDirectory: homeDirectory))
        return (try? serialize(root)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    // MARK: - 合并

    /// 把条目并入配置树，返回新追加的 Handler 数量。任何一处结构与预期不符都抛错，此时文件尚未写入。
    private static func merge(
        _ kind: SupportedAgentKind,
        bundleID: String,
        scriptPath: String,
        into root: NSMutableDictionary,
        record: inout StateRecord,
        file: URL
    ) throws -> Int {
        var added = 0

        switch kind {
        case .zcode:
            // ~/.zcode/cli/config.json：hooks: { enabled, events: { "<Event>": [ { matcher?, hooks: [...] } ] } }
            let hooks = try childObject(of: root, key: "hooks", path: "hooks", record: &record, file: file)
            try ensureEnabled(in: hooks, record: &record, file: file)
            let events = try childObject(of: hooks, key: "events", path: "hooks.events", record: &record, file: file)
            for event in hookEvents(for: kind) {
                let groups = try childArray(of: events, key: event, record: &record, file: file)
                added += upsertGroup(kind, event: event, bundleID: bundleID, scriptPath: scriptPath, in: groups)
            }

        case .minimaxCode:
            // ~/.minimax/hooks.json：{ enabled, hooks: { "<Event>": [ { matcher?, hooks: [...] } ] } }
            try ensureEnabled(in: root, record: &record, file: file)
            let hooks = try childObject(of: root, key: "hooks", path: "hooks", record: &record, file: file)
            for event in hookEvents(for: kind) {
                let groups = try childArray(of: hooks, key: event, record: &record, file: file)
                added += upsertGroup(kind, event: event, bundleID: bundleID, scriptPath: scriptPath, in: groups)
            }

        case .gemini:
            // ~/.gemini/config/hooks.json：{ "<hookName>": { enabled?, "<Event>": [...] } }
            let container = try childObject(of: root, key: "stagebar-signal", path: "stagebar-signal",
                                            record: &record, file: file)
            try ensureEnabled(in: container, record: &record, file: file)
            for event in hookEvents(for: kind) {
                let list = try childArray(of: container, key: event, record: &record, file: file)
                if isFlat(event, kind: kind) {
                    added += upsertFlat(kind, event: event, bundleID: bundleID, scriptPath: scriptPath, in: list)
                } else {
                    added += upsertGroup(kind, event: event, bundleID: bundleID, scriptPath: scriptPath, in: list)
                }
            }
        }
        return added
    }

    /// 总开关：已经是 true 就不动；不存在就写成 true 并记下；明确为 false（或不是布尔值）就拒绝。
    private static func ensureEnabled(in object: NSMutableDictionary, record: inout StateRecord, file: URL) throws {
        if let current = object["enabled"] {
            guard let enabled = current as? Bool, enabled else { throw InstallerError.hooksDisabled(file) }
            return
        }
        object["enabled"] = true
        record.addedEnabledFlag = true
    }

    /// 取出 `parent[key]` 这个对象；不存在就创建，并记成「StageBar 建的」。已存在但不是对象则抛错。
    private static func childObject(
        of parent: NSMutableDictionary, key: String, path: String,
        record: inout StateRecord, file: URL
    ) throws -> NSMutableDictionary {
        if let existing = parent[key] {
            guard let object = existing as? NSMutableDictionary else {
                throw InstallerError.unexpectedType(key: key, file: file)
            }
            return object
        }
        let object = NSMutableDictionary()
        parent[key] = object
        if !record.createdContainers.contains(path) { record.createdContainers.append(path) }
        return object
    }

    private static func childArray(
        of parent: NSMutableDictionary, key: String,
        record: inout StateRecord, file: URL
    ) throws -> NSMutableArray {
        if let existing = parent[key] {
            guard let array = existing as? NSMutableArray else {
                throw InstallerError.unexpectedType(key: key, file: file)
            }
            return array
        }
        let array = NSMutableArray()
        parent[key] = array
        if !record.createdEvents.contains(key) { record.createdEvents.append(key) }
        return array
    }

    private static func makeHandler(
        kind: SupportedAgentKind, event: String, bundleID: String, scriptPath: String
    ) -> NSDictionary {
        switch kind {
        case .zcode:
            // ZCode 的 `process` 类型：可执行文件 + 参数，不经过 shell，只有这几个字段。
            return ["type": "process", "command": scriptPath,
                    "args": ["--bundle", bundleID, "--event", event], "timeoutMs": 5000]
        case .minimaxCode:
            return ["type": "command", "name": "StageBar 工作状态灯",
                    "command": shellCommand(scriptPath, event: event, bundleID: bundleID), "timeout": 5]
        case .gemini:
            return ["type": "command",
                    "command": shellCommand(scriptPath, event: event, bundleID: bundleID), "timeout": 5]
        }
    }

    private static func singleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func shellCommand(_ scriptPath: String, event: String, bundleID: String) -> String {
        "\(singleQuote(scriptPath)) --bundle \(singleQuote(bundleID)) --event \(singleQuote(event))"
    }

    /// 在「分组列表」`[ { matcher?, hooks: [handler] } ]` 里放上我们的分组。
    private static func upsertGroup(
        _ kind: SupportedAgentKind, event: String, bundleID: String, scriptPath: String, in groups: NSMutableArray
    ) -> Int {
        var group: [String: Any] = ["hooks": [makeHandler(kind: kind, event: event, bundleID: bundleID, scriptPath: scriptPath)]]
        if kind == .gemini { group["matcher"] = "" }
        return upsert(group as NSDictionary, in: groups, identifiesOurs: groupIsPurelyOurs)
    }

    /// 在「Handler 列表」里放上我们的 Handler。
    private static func upsertFlat(
        _ kind: SupportedAgentKind, event: String, bundleID: String, scriptPath: String, in handlers: NSMutableArray
    ) -> Int {
        let desired = makeHandler(kind: kind, event: event, bundleID: bundleID, scriptPath: scriptPath)
        return upsert(desired, in: handlers, identifiesOurs: referencesScript)
    }

    /// `identifiesOurs` 认定的条目已经和 `desired` 一致就什么都不动；重复 / 过时（比如换了 Bundle ID）
    /// 则收敛成一条最新的。混有用户自己 Handler 的分组不会被它认领，原样保留。
    private static func upsert(
        _ desired: NSDictionary, in list: NSMutableArray, identifiesOurs: (Any) -> Bool
    ) -> Int {
        let ours = list.filter(identifiesOurs)
        if ours.isEmpty {
            list.add(desired)
            return 1
        }
        if ours.count == 1, (ours[0] as? NSDictionary)?.isEqual(to: desired) == true { return 0 }
        list.removeObjects(in: ours)
        list.add(desired)
        return 1
    }

    /// Handler 是否指向托管脚本（`command` 里含脚本名，或 `args` 里有脚本路径）。
    static func referencesScript(_ value: Any) -> Bool {
        guard let handler = value as? [String: Any] else { return false }
        if let command = handler["command"] as? String, command.contains(scriptFileName) { return true }
        if let args = handler["args"] as? [Any] {
            return args.contains { ($0 as? String)?.contains(scriptFileName) ?? false }
        }
        return false
    }

    /// 分组里至少有一个 Handler 指向托管脚本。
    private static func groupReferencesScript(_ value: Any) -> Bool {
        guard let group = value as? [String: Any], let handlers = group["hooks"] as? [Any] else { return false }
        return handlers.contains { referencesScript($0) }
    }

    /// 分组里的 Handler 全部指向托管脚本，即这是 StageBar 自己建的分组。
    private static func groupIsPurelyOurs(_ value: Any) -> Bool {
        guard let group = value as? [String: Any], let handlers = group["hooks"] as? [Any],
              !handlers.isEmpty else { return false }
        return handlers.allSatisfy { referencesScript($0) }
    }

    /// 这个事件在该应用里是「Handler 列表」而不是「分组列表」。
    private static func isFlat(_ event: String, kind: SupportedAgentKind) -> Bool {
        kind == .gemini && !groupedEvents.contains(event)
    }

    private static func tableContainsScript(_ value: Any?, kind: SupportedAgentKind) -> Bool {
        guard let table = value as? [String: Any] else { return false }
        for (event, list) in table {
            guard let items = list as? [Any] else { continue }
            let matches: (Any) -> Bool = isFlat(event, kind: kind) ? referencesScript : groupReferencesScript
            if items.contains(where: matches) { return true }
        }
        return false
    }

    // MARK: - 卸载时的清理

    /// 从事件表（事件名 → 分组列表 / Handler 列表）里移除我们的条目，返回移除的 Handler 数。
    private static func removeScriptEntries(from table: NSMutableDictionary, kind: SupportedAgentKind) -> Int {
        var removed = 0
        for (key, value) in table {
            guard let event = key as? String, let list = value as? NSMutableArray else { continue }
            if isFlat(event, kind: kind) {
                removed += removeMatching(from: list, identifiesOurs: referencesScript)
            } else {
                removed += removeScriptGroups(from: list)
            }
        }
        return removed
    }

    private static func removeMatching(from list: NSMutableArray, identifiesOurs: (Any) -> Bool) -> Int {
        let ours = list.filter(identifiesOurs)
        if !ours.isEmpty { list.removeObjects(in: ours) }
        return ours.count
    }

    /// 分组里只有我们时就整组拿掉；还留有用户自己的 Handler 时只拿掉我们那一条。
    private static func removeScriptGroups(from groups: NSMutableArray) -> Int {
        var removed = 0
        var emptyGroups: [Any] = []
        for case let group as NSMutableDictionary in groups {
            guard let handlers = group["hooks"] as? NSMutableArray else { continue }
            let ours = handlers.filter(referencesScript)
            if ours.isEmpty { continue }
            removed += ours.count
            if ours.count == handlers.count {
                emptyGroups.append(group)
            } else {
                handlers.removeObjects(in: ours)
            }
        }
        if !emptyGroups.isEmpty { groups.removeObjects(in: emptyGroups) }
        return removed
    }

    /// StageBar 创建的事件数组空了就删掉；用户自己的（哪怕也是空的）保留。返回是否有改动。
    private static func removeCreatedEvents(_ record: StateRecord?, from table: NSMutableDictionary) -> Bool {
        var changed = false
        for event in record?.createdEvents ?? [] where (table[event] as? NSArray)?.count == 0 {
            table.removeObject(forKey: event)
            changed = true
        }
        return changed
    }

    /// 容器里已经清空的数组一律移除。只用于 StageBar 自己命名的容器。
    private static func removeEmptyArrays(in table: NSMutableDictionary) -> Bool {
        let emptyKeys = table.allKeys.filter { (table[$0] as? NSArray)?.count == 0 }
        guard !emptyKeys.isEmpty else { return false }
        table.removeObjects(forKeys: emptyKeys)
        return true
    }

    /// 一款应用都没启用时，托管脚本也不留。
    private static func removeScriptIfUnused(stageBarDirectory: URL, states: [String: StateRecord]) throws {
        guard states.isEmpty else { return }
        let script = scriptURL(stageBarDirectory: stageBarDirectory)
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        try FileManager.default.removeItem(at: script)
        let bin = script.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: bin.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: bin)
        }
    }

    // MARK: - 文件读写

    private static func readObject(at url: URL) throws -> NSMutableDictionary {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw InstallerError.unreadable(url)
        }
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data),
              let dictionary = json as? [String: Any],
              let root = mutableDeepCopy(of: dictionary) as? NSMutableDictionary
        else { throw InstallerError.malformed(url) }
        return root
    }

    /// 解析结果转成全新的可变容器：改子容器一定反映到根对象上，不依赖桥接的细节。
    private static func mutableDeepCopy(of value: Any) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            let copy = NSMutableDictionary()
            for (key, item) in dictionary { copy[key] = mutableDeepCopy(of: item) }
            return copy
        case let array as [Any]:
            return NSMutableArray(array: array.map { mutableDeepCopy(of: $0) })
        default:
            return value
        }
    }

    private static func serialize(_ root: NSDictionary) throws -> Data {
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// 写配置文件。新建文件统一使用 0600；已有文件保持它原来的权限。
    private static func write(
        _ root: NSMutableDictionary, to url: URL, isExistingFile: Bool, kind: SupportedAgentKind
    ) throws {
        let data = try serialize(root)
        var permissions: Int16 = 0o600
        if isExistingFile,
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let mode = attributes[.posixPermissions] as? NSNumber {
            permissions = mode.int16Value
        }
        do {
            try writeAtomically(data, to: url, permissions: permissions)
        } catch let error as InstallerError {
            throw error
        } catch {
            throw InstallerError.writeFailed(url, error.localizedDescription)
        }
    }

    /// 第一次修改前把原文件备份成 `<原路径>.stagebar.bak`；已经有备份就不动它。
    private static func backupOnce(original: URL) throws {
        let backup = backupURL(forConfig: original)
        guard !FileManager.default.fileExists(atPath: backup.path) else { return }
        do {
            try FileManager.default.copyItem(at: original, to: backup)
        } catch {
            throw InstallerError.backupFailed(backup, error.localizedDescription)
        }
    }

    /// 写临时文件 → 设权限 → `rename` 原子替换。中途失败不会留下半截配置。
    private static func writeAtomically(_ data: Data, to url: URL, permissions: Int16) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).stagebar-\(UUID().uuidString).tmp")
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard fileManager.createFile(atPath: temporary.path, contents: data,
                                         attributes: [.posixPermissions: permissions]) else {
                throw InstallerError.writeFailed(url, "无法创建临时文件")
            }
            if rename(temporary.path, url.path) != 0 {
                throw InstallerError.writeFailed(url, String(cString: strerror(errno)))
            }
        } catch {
            // 只清理我们自己刚建的临时文件
            if fileManager.fileExists(atPath: temporary.path) { try? fileManager.removeItem(at: temporary) }
            if let installerError = error as? InstallerError { throw installerError }
            throw InstallerError.writeFailed(url, error.localizedDescription)
        }
    }

    // MARK: - 安装记录

    /// 启用时记下「哪些东西是 StageBar 放进去的」，卸载时才能原样收回。
    private struct StateRecord: Codable, Equatable {
        var configPath: String
        var bundleID: String
        /// 配置文件原本不存在，是 StageBar 创建的。
        var createdFile = false
        /// StageBar 创建的容器（「.」连接的路径，如 `hooks`、`hooks.events`）。
        var createdContainers: [String] = []
        /// StageBar 创建的事件数组。
        var createdEvents: [String] = []
        /// 总开关原本不存在，是 StageBar 写成 true 的。
        var addedEnabledFlag = false
        var installedAt: Double = 0
    }

    static func didCreateConfigFile(
        at config: URL,
        for kind: SupportedAgentKind,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) -> Bool {
        guard let record = loadStates(stageBarDirectory: stageBarDirectory)[kind.rawValue] else { return false }
        return record.createdFile && record.configPath == config.path
    }

    private static func stateURL(stageBarDirectory: URL) -> URL {
        stageBarDirectory.appendingPathComponent("hook-install-state.json")
    }

    /// 记录读不出来（比如将来格式变了）就当作没有记录：卸载时只是不收回容器与总开关，条目照样移除。
    private static func loadStates(stageBarDirectory: URL) -> [String: StateRecord] {
        guard let data = try? Data(contentsOf: stateURL(stageBarDirectory: stageBarDirectory)),
              let states = try? JSONDecoder().decode([String: StateRecord].self, from: data)
        else { return [:] }
        return states
    }

    private static func saveStates(_ states: [String: StateRecord], stageBarDirectory: URL) throws {
        let url = stateURL(stageBarDirectory: stageBarDirectory)
        guard !states.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let urlForError = url
        do {
            try writeAtomically(try encoder.encode(states), to: url, permissions: 0o644)
        } catch let error as InstallerError {
            throw error
        } catch {
            throw InstallerError.writeFailed(urlForError, error.localizedDescription)
        }
    }
}
