import AppKit
import Darwin
import Foundation

// MARK: - 基于 libproc 套接字与进程树反查的指挥端（Owner App）确定性识别器
//
// 当任意桌面软件（如 Antigravity / ZCode / Cursor / Claude / Gemini，或 Ghostty / iTerm2 终端）
// 通过本机 TCP（127.0.0.1:<clientPort> → 127.0.0.1:<serverPort>）调用 `start_stagebar_mode`
// 或 `register_session(role: "owner")` 时：
// 1. 先按 `PROC_PIDFDSOCKETINFO` 找出持有该客户端临时端口的进程 PID；
// 2. 若该进程在 `StageBar.app` 自身子进程树下（即内置/无头 ACP Worker），立即忽略，绝不误认成 Owner App；
// 3. 沿 `ppid` 父进程链向上提取最外层 `/.../Xxx.app` 包并解析其 `Bundle ID`；
// 4. 若未能从套接字命中（如连接已瞬时关闭），再退回显式 `bundle_id` 或 MCP `clientInfo.name` 已知映射。

enum OwnerAppResolver {

    /// 识别发起本次 MCP 请求的桌面宿主应用 Bundle ID。
    static func resolveOwnerBundleID(
        clientPort: UInt16?,
        serverPort: UInt16?,
        explicitBundleID: String? = nil,
        clientInfoName: String? = nil
    ) -> String? {
        let stageBarPID = getpid()
        let stageBarBundleID = Bundle.main.bundleIdentifier ?? "com.stagebar.app"

        if let explicit = explicitBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           explicit != stageBarBundleID {
            return explicit
        }

        if let clientPort, let serverPort, clientPort > 0, serverPort > 0,
           let socketPID = findProcessHoldingLoopbackSocket(clientPort: clientPort, serverPort: serverPort) {
            if let resolved = resolveHostAppBundleID(forPID: socketPID, excludingAncestorPID: stageBarPID),
               resolved != stageBarBundleID {
                return resolved
            }
            // 如果是 StageBar 自身拉起的子进程（无头 ACP Worker），直接返回 nil，不走下面的兜底误绑
            if isDescendant(pid: socketPID, ofAncestor: stageBarPID) {
                return nil
            }
        }

        if let clientInfoName, let mapped = bundleIDFromClientInfo(clientInfoName), mapped != stageBarBundleID {
            return mapped
        }

        return nil
    }

    // MARK: - 1. Socket → PID (`PROC_PIDFDSOCKETINFO`)

    private static func findProcessHoldingLoopbackSocket(clientPort: UInt16, serverPort: UInt16) -> pid_t? {
        let estimatedCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimatedCount > 0 else { return nil }

        let capacity = Int(estimatedCount) / MemoryLayout<pid_t>.stride + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytesReturned = pids.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listpids(UInt32(PROC_ALL_PIDS), 0, base, Int32(buf.count))
        }
        guard bytesReturned > 0 else { return nil }
        let count = Int(bytesReturned) / MemoryLayout<pid_t>.stride
        let selfPID = getpid()
        let fdInfoStride = MemoryLayout<proc_fdinfo>.stride
        let sockInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0, pid != selfPID else { continue }

            let neededBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard neededBytes > 0 else { continue }
            let fdCapacity = Int(neededBytes) / fdInfoStride + 8
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCapacity)
            let actualBytes = fds.withUnsafeMutableBytes { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return proc_pidinfo(pid, PROC_PIDLISTFDS, 0, base, Int32(buf.count))
            }
            guard actualBytes > 0 else { continue }
            let fdCount = Int(actualBytes) / fdInfoStride

            for j in 0..<fdCount where fds[j].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var sInfo = socket_fdinfo()
                let ret = proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &sInfo, sockInfoSize)
                guard ret == sockInfoSize else { continue }
                let family = sInfo.psi.soi_family
                guard (family == AF_INET || family == AF_INET6),
                      sInfo.psi.soi_kind == SOCKINFO_TCP else { continue }

                let rawLocal = UInt16(truncatingIfNeeded: sInfo.psi.soi_proto.pri_in.insi_lport)
                let rawForeign = UInt16(truncatingIfNeeded: sInfo.psi.soi_proto.pri_in.insi_fport)
                let localPort = UInt16(bigEndian: rawLocal)
                let foreignPort = UInt16(bigEndian: rawForeign)
                if localPort == clientPort && foreignPort == serverPort {
                    return pid
                }
            }
        }
        return nil
    }

    // MARK: - 2. PID → 父进程树 & 最外层 `.app` Bundle ID

    private static func isDescendant(pid: pid_t, ofAncestor ancestorPID: pid_t) -> Bool {
        var current = pid
        var visited = Set<pid_t>()
        for _ in 0..<24 {
            guard current > 1, visited.insert(current).inserted else { break }
            if current == ancestorPID { return true }
            guard let parent = parentPID(of: current) else { break }
            current = parent
        }
        return false
    }

    private static func resolveHostAppBundleID(forPID startPID: pid_t, excludingAncestorPID excludedPID: pid_t) -> String? {
        if isDescendant(pid: startPID, ofAncestor: excludedPID) {
            return nil
        }
        var current = startPID
        var visited = Set<pid_t>()
        var firstFoundBundleID: String?

        for _ in 0..<24 {
            guard current > 1, visited.insert(current).inserted else { break }
            if current == excludedPID {
                return nil
            }
            if firstFoundBundleID == nil {
                if let path = executablePath(of: current),
                   let outermostAppURL = outermostAppBundleURL(fromExecutablePath: path),
                   let bid = Bundle(url: outermostAppURL)?.bundleIdentifier,
                   !bid.isEmpty {
                    firstFoundBundleID = bid
                } else if let runningBID = NSRunningApplication(processIdentifier: current)?.bundleIdentifier,
                          !runningBID.isEmpty {
                    firstFoundBundleID = runningBID
                }
            }
            guard let parent = parentPID(of: current) else { break }
            current = parent
        }
        return firstFoundBundleID
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size)
        guard ret == size else { return nil }
        let ppid = pid_t(bsd.pbi_ppid)
        return ppid > 0 ? ppid : nil
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let ret = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard ret > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 提取路径中最外层的 `/.../Foo.app`（例如 Electron Helper `Antigravity.app/Contents/Frameworks/Helper.app/...` 取外层 `Antigravity.app`）。
    static func outermostAppBundleURL(fromExecutablePath path: String) -> URL? {
        let components = (path as NSString).pathComponents
        var built = ""
        for comp in components {
            if comp == "/" {
                built = "/"
                continue
            }
            if built == "/" {
                built += comp
            } else {
                built += "/" + comp
            }
            if comp.lowercased().hasSuffix(".app") {
                return URL(fileURLWithPath: built, isDirectory: true)
            }
        }
        return nil
    }

    // MARK: - 3. MCP `clientInfo.name` 已知客户端映射兜底

    static func bundleIDFromClientInfo(_ rawName: String) -> String? {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        let candidates: [(keyword: String, bundleIDs: [String])] = [
            ("antigravity", ["com.google.antigravity"]),
            ("zcode", ["dev.zcode.app"]),
            ("cursor", ["com.todesktop.230313mzl4w4u92"]),
            ("claude", ["com.anthropic.claudefordesktop"]),
            ("windsurf", ["com.exafunction.windsurf"]),
            ("vscode", ["com.microsoft.VSCode"]),
            ("visual studio code", ["com.microsoft.VSCode"]),
            ("minimax", ["com.minimax.agent.cn", "com.minimax.agent"]),
            ("gemini", ["com.google.GeminiMacOS"])
        ]

        for item in candidates where lower.contains(item.keyword) {
            for bid in item.bundleIDs {
                if NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) != nil {
                    return bid
                }
            }
            return item.bundleIDs.first
        }
        return nil
    }
}
