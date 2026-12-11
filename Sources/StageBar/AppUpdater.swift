import AppKit
import CryptoKit
import Foundation

// MARK: - 签名身份

/// 应用的签名身份。Ad-hoc 签名每次编译都会变，macOS 据此重置辅助功能 / 屏幕录制等授权；
/// 由同一张证书签名的版本之间授权得以保留。
struct CodeSignatureIdentity: Equatable {
    enum Kind: Equatable {
        /// `codesign -s -`：签名里不含证书。
        case adHoc
        /// 由证书签发；`leafSHA256` 是叶子证书（DER）的 SHA-256（十六进制小写）。
        case certificate(leafSHA256: String)
    }

    let kind: Kind
    /// `codesign -dv` 输出里的第一行 `Authority`，仅用于展示。
    let authority: String?

    static let adHoc = CodeSignatureIdentity(kind: .adHoc, authority: nil)

    var summary: String {
        switch kind {
        case .adHoc: return "Ad-hoc 签名（每次编译都不同）"
        case .certificate: return authority.map { "证书签名（\($0)）" } ?? "证书签名"
        }
    }
}

// MARK: - 错误

enum AppUpdaterError: LocalizedError, Equatable {
    case badInstallLocation(String)
    /// Release 没有 `SHA256SUMS.txt`、下载不到，或其中没有这个 ZIP 的条目。
    case checksumMissing
    case checksumMismatch(expected: String, actual: String)
    case invalidArchive(String)
    case signatureVerificationFailed(String)
    case verificationFailed(String)
    case downloadFailed(String)
    case launchFailed(String)
    /// 用户取消了下载。
    case cancelled
    /// 用户在「签名身份有变化」的确认框里选择了不继续。
    case signatureChangeDeclined

    var errorDescription: String? {
        switch self {
        case .badInstallLocation(let message):
            return message
        case .checksumMissing:
            return "Release 里找不到这个安装包的 SHA-256 校验值，无法确认安装包完整性。"
        case .checksumMismatch:
            return "安装包的 SHA-256 与 Release 公布的不一致，已中止更新（当前版本未受影响）。"
        case .invalidArchive(let reason):
            return "安装包内容不符合预期（\(reason)），已中止更新。"
        case .signatureVerificationFailed(let detail):
            let suffix = detail.isEmpty ? "" : "：\(detail)"
            return "新版 StageBar 未通过签名校验\(suffix)，已中止更新。"
        case .verificationFailed(let reason):
            return "校验安装包时出错（\(reason)）。"
        case .downloadFailed(let reason):
            return "下载失败（\(reason)）。"
        case .launchFailed(let reason):
            return "无法启动替换脚本（\(reason)），请前往下载页手动安装。"
        case .cancelled, .signatureChangeDeclined:
            return "已取消本次更新。"
        }
    }
}

// MARK: - 纯函数与外部命令

/// 与界面无关的纯函数和外部命令封装，便于离线验证。
enum UpdaterSupport {
    struct CommandResult: Sendable {
        let status: Int32
        let output: String
    }

    static let workDirectoryPrefix = "StageBarUpdate-"
    /// 一律用绝对路径调用，不受 PATH 影响。
    static let codesignPath = "/usr/bin/codesign"
    static let dittoPath = "/usr/bin/ditto"
    static let shellPath = "/bin/sh"
    static let bundleIdentifier = "com.stagebar.app"

    // MARK: 安装位置

    static func volumeIsReadOnly(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    /// 安装位置预检：不能就地更新时返回给用户看的说明，可以更新时返回 nil。
    static func installLocationIssue(
        bundleURL: URL,
        volumeIsReadOnly: Bool,
        fileManager: FileManager = .default
    ) -> String? {
        let url = bundleURL.standardizedFileURL
        let path = url.path
        guard path.hasSuffix(".app") else {
            return "StageBar 当前不是从 .app 包运行的，无法应用内更新。请前往下载页手动安装。"
        }
        // 从「下载」里直接打开、且带有隔离标记的 app 会被系统挪到这里运行
        if path.contains("/AppTranslocation/") {
            return "StageBar 正在系统的隔离位置（App Translocation）运行，无法原地更新。请先把 StageBar.app 拖入「应用程序」文件夹，再从那里重新打开。"
        }
        // 通常是直接在挂载的 DMG（/Volumes/…）里运行
        if volumeIsReadOnly {
            return "StageBar 正在只读磁盘映像里运行，无法原地更新。请先把 StageBar.app 拖入「应用程序」文件夹，再从那里重新打开。"
        }
        let parent = url.deletingLastPathComponent()
        if !fileManager.isWritableFile(atPath: path) || !fileManager.isWritableFile(atPath: parent.path) {
            return "没有写入「\(parent.path)」的权限，应用内更新需要管理员权限。你可以前往下载页手动安装，或在终端执行（必要时加 sudo）：\(UpdateChecker.upgradeCommand)"
        }
        return nil
    }

    /// 清掉上次异常退出遗留的工作目录（正常情况下替换脚本结束时会自己删掉）；一小时内动过的不碰。
    @discardableResult
    static func removeStaleWorkDirectories(
        in directory: URL,
        olderThan age: TimeInterval = 3600,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> Int {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(workDirectoryPrefix) {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(modified) > age else { continue }
            if (try? fileManager.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    // MARK: 校验

    /// 解析 `shasum -a 256` 风格的校验文件（每行 `<哈希>  <文件名>`，兼容 CRLF 与 `sha256sum` 的 `*` 二进制标记），
    /// 返回 `fileName` 对应的哈希（十六进制小写）；找不到时为 nil。
    static func expectedChecksum(in text: String, forFileName fileName: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let separator = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let hash = line[..<separator].lowercased()
            let name = line[line.index(after: separator)...]
                .drop(while: { $0 == " " || $0 == "\t" || $0 == "*" })
            guard hash.count == 64, hash.allSatisfy(\.isHexDigit) else { continue }
            if name == fileName {
                return hash
            }
        }
        return nil
    }

    /// 流式计算文件的 SHA-256（逐 1 MiB 读取，安装包再大也不占内存）。
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 读取 .app 的 `CFBundleIdentifier`；不是合法的 .app 包时为 nil。
    static func bundleIdentifier(ofAppBundleAt appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary["CFBundleIdentifier"] as? String
    }

    /// `codesign -dv` 的第一行 `Authority`（签发者名称）；Ad-hoc 签名没有 Authority，返回 nil。
    static func parseSigningAuthority(dvOutput: String) -> String? {
        for line in dvOutput.split(whereSeparator: \.isNewline) where line.hasPrefix("Authority=") {
            return String(line.dropFirst("Authority=".count))
        }
        return nil
    }

    /// 替换前是否要就「重启后可能需要重新授权」征求用户确认。只有**同一张证书**签发的版本之间授权得以保留，
    /// 可以静默替换；新版是 Ad-hoc 签名时每次编译的 `cdhash` 都不同（当前版本也是 Ad-hoc 也一样），
    /// 或者签发证书变了，重启后辅助功能 / 屏幕录制权限都会失效，必须先问。
    static func needsSignatureChangeConfirmation(
        current: CodeSignatureIdentity,
        incoming: CodeSignatureIdentity
    ) -> Bool {
        if case .adHoc = incoming.kind {
            return true
        }
        return current.kind != incoming.kind
    }

    /// 确认框标题。Ad-hoc → Ad-hoc 时说清楚原因（不是换了证书，而是 Ad-hoc 每次编译都不同）。
    static func signatureChangeTitle(current: CodeSignatureIdentity, incoming: CodeSignatureIdentity) -> String {
        if case .adHoc = current.kind, case .adHoc = incoming.kind {
            return "新版仍是 Ad-hoc 签名，重启后需要重新授权"
        }
        return "本次更新的签名身份有变化"
    }

    /// 读取 .app 的签名身份：Ad-hoc 签名里没有证书（`--extract-certificates` 不产出文件），
    /// 否则以叶子证书的 SHA-256 作为身份。
    static func signatureIdentity(ofAppBundleAt appURL: URL, scratchDirectory: URL) async throws -> CodeSignatureIdentity {
        let verbose = try await runCommand(codesignPath, ["-dv", "--verbose=2", appURL.path])
        guard verbose.status == 0 else {
            throw AppUpdaterError.verificationFailed("无法读取 \(appURL.lastPathComponent) 的签名")
        }
        let prefix = scratchDirectory.appendingPathComponent("signing-" + UUID().uuidString).path
        _ = try await runCommand(codesignPath, ["-d", "--extract-certificates=\(prefix)", appURL.path])
        let leafURL = URL(fileURLWithPath: prefix + "0")
        guard FileManager.default.fileExists(atPath: leafURL.path) else {
            return .adHoc
        }
        return CodeSignatureIdentity(
            kind: .certificate(leafSHA256: try sha256Hex(ofFileAt: leafURL)),
            authority: parseSigningAuthority(dvOutput: verbose.output)
        )
    }

    /// 运行外部命令并返回退出码与合并后的输出。在后台队列里等待进程结束，不占用主线程。
    static func runCommand(_ launchPath: String, _ arguments: [String]) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: launchPath)
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // 先读到 EOF 再等待退出，避免输出撑满管道缓冲区时双方互等
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: CommandResult(
                    status: process.terminationStatus,
                    output: String(decoding: data, as: UTF8.self)
                ))
            }
        }
    }

    // MARK: 跨线程传递

    /// 加锁的键值存储：给 `URLSession` 的 delegate 队列与主线程之间传递少量数据用。
    /// 同一个会话的 delegate 回调在一条串行队列上先后到达，但新旧会话各有一条队列，可能并发访问，所以要加锁。
    final class LockedStorage<Key: Hashable, Value>: @unchecked Sendable {
        private var storage: [Key: Value] = [:]
        private let lock = NSLock()

        func set(_ value: Value?, for key: Key) {
            lock.lock()
            defer { lock.unlock() }
            storage[key] = value
        }

        /// 取出并移除；没有则为 nil。
        func take(_ key: Key) -> Value? {
            lock.lock()
            defer { lock.unlock() }
            return storage.removeValue(forKey: key)
        }
    }

    // MARK: 进度节流

    /// 进度变化不足 2% 且距上次上报不足 100ms 的更新不报；到 1.0 时必报；迟到的旧进度丢弃。
    static func shouldReportProgress(value: Double, last: Double?, lastReportedAt: Date, now: Date) -> Bool {
        guard let last else { return true }
        if value < last { return false }
        if value >= 1 { return last < 1 }
        if value - last >= 0.02 { return true }
        return now.timeIntervalSince(lastReportedAt) >= 0.1
    }

    // MARK: 替换脚本

    /// 替换脚本全文。路径全部经 argv（`$1`…`$4`）传入并以 `"$N"` 引用，脚本里不拼接任何路径，
    /// 所以路径里有空格、引号或 `$` 都不需要转义。
    static let replacementScript = #"""
        #!/bin/sh
        # 由 StageBar 自动更新生成。
        #   $1 旧进程 PID   $2 目标 .app   $3 新版 .app   $4 工作目录（新版解压在这里，结束时整个删除）
        OLD_PID="$1"
        TARGET_APP="$2"
        NEW_APP="$3"
        WORK_DIR="$4"

        # 1) 等旧进程退出：每 0.1s 探测一次，最多等 5s；超时就放弃，不动现有安装
        waited=0
        while kill -0 "$OLD_PID" 2>/dev/null; do
          waited=$((waited + 1))
          if [ "$waited" -gt 50 ]; then
            rm -rf "$WORK_DIR"
            exit 1
          fi
          sleep 0.1
        done

        # 2) 旧版先挪到工作目录做备份，再把新版放进原位置；第二步失败就把备份挪回去（回滚）
        if [ -e "$TARGET_APP" ]; then
          if ! mv "$TARGET_APP" "$WORK_DIR/StageBar.backup.app"; then
            rm -rf "$WORK_DIR"
            exit 1
          fi
          if ! mv "$NEW_APP" "$TARGET_APP"; then
            # 回滚也失败时保留备份，绝不删掉仅剩的可用版本
            if mv "$WORK_DIR/StageBar.backup.app" "$TARGET_APP"; then
              rm -rf "$WORK_DIR"
            fi
            exit 1
          fi
        else
          # 目标已不在原位（比如刚被移走）：没有备份可回滚，直接尝试把新版放进去
          if ! mv "$NEW_APP" "$TARGET_APP"; then
            rm -rf "$WORK_DIR"
            exit 1
          fi
        fi

        # 3) 去掉下载隔离标记（应用内下载的包通常没有，这里是保险），拉起新版；失败则回滚旧版
        xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        if ! open "$TARGET_APP"; then
          if [ -e "$WORK_DIR/StageBar.backup.app" ]; then
            rm -rf "$TARGET_APP"
            if mv "$WORK_DIR/StageBar.backup.app" "$TARGET_APP"; then
              open "$TARGET_APP" 2>/dev/null || true
              rm -rf "$WORK_DIR"
            fi
          fi
          exit 1
        fi

        # 4) 等新进程启动（最多 5 秒），再清掉备份与工作目录
        i=0
        while [ "$i" -lt 25 ]; do
          if pgrep -x StageBar >/dev/null 2>&1; then
            break
          fi
          i=$((i + 1))
          sleep 0.2
        done
        rm -rf "$WORK_DIR"
        """#

    /// 允许用于应用内更新下载与校验的 HTTPS Host 白名单（覆盖 GitHub Releases 及资产 CDN）。
    static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedDownloadHosts.contains(host)
    }

    /// 脱离式启动替换脚本的参数：外层 `/bin/sh -c` 只负责把脚本放到后台，自己立即退出。
    static func launchArguments(script: URL, oldPID: Int32, targetApp: URL, newApp: URL, workDir: URL) -> [String] {
        [
            "-c", "nohup /bin/sh \"$1\" \"$2\" \"$3\" \"$4\" \"$5\" >/dev/null 2>&1 &", "--",
            script.path, String(oldPID), targetApp.path, newApp.path, workDir.path,
        ]
    }

    /// 脱离式启动替换脚本：不等待它结束，当前进程随后自行退出。
    static func launchDetached(script: URL, oldPID: Int32, targetApp: URL, newApp: URL, workDir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = launchArguments(
            script: script, oldPID: oldPID, targetApp: targetApp, newApp: newApp, workDir: workDir
        )
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

// MARK: - 更新器

/// 零依赖的应用内更新：下载 → SHA-256 / Bundle ID / 签名三道校验 → 签名身份比对 → 脱离式替换并重启。
/// 任何一步失败都会清掉临时目录，当前运行的版本不受影响。
@MainActor
final class AppUpdater: NSObject, URLSessionDownloadDelegate {
    enum Event {
        /// 下载进度（已节流）：0.0...1.0；总大小未知时为 nil。
        case progress(Double?)
        case verifying
        case installing
        /// 替换脚本已脱离式启动，当前进程即将退出。
        case finished
        case failed(AppUpdaterError)
    }

    /// 下载用的会话配置；声明为 var 便于测试注入桩协议（离线测试不走真实网络）。
    var sessionConfiguration: URLSessionConfiguration = AppUpdater.makeDownloadConfiguration()

    /// 当前运行的 .app。离线测试进程不是 .app 包，测试时注入。
    var currentAppURL: URL = Bundle.main.bundleURL
    /// 签名身份读取；nil 时调用 `codesign`。测试注入后可以覆盖「签名身份变化」分支。
    var identityProvider: ((URL) async throws -> CodeSignatureIdentity)?
    /// 签名身份变化时征求用户意见；nil 时弹原生 `NSAlert`。
    var confirmSignatureChangeHandler: ((CodeSignatureIdentity, CodeSignatureIdentity) -> Bool)?
    /// 启动替换脚本，参数依次为脚本、目标 .app、新 .app、工作目录；nil 时真正脱离式启动。
    var replacementLauncher: ((URL, URL, URL, URL) throws -> Void)?
    /// 替换脚本启动后结束当前进程；nil 时调用 `NSApp.terminate`。
    var terminateHandler: (() -> Void)?

    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var workDirectory: URL?
    private var currentInfo: UpdateInfo?
    private var zipFileName = ""
    private var eventHandler: ((Event) -> Void)?
    private var lastReportedProgress: Double?
    private var lastReportedAt = Date.distantPast
    /// 每次启动 / 取消都加一，迟到的回调凭它作废。
    private var generation = 0
    /// 下载完成时把文件挪进工作目录的失败原因，按「会话 + 任务」记录，由同一任务的完成回调取走。
    nonisolated private let moveFailures = UpdaterSupport.LockedStorage<DownloadKey, String>()

    /// 一次下载的标识：会话对象 + 任务编号。
    private struct DownloadKey: Hashable {
        let session: ObjectIdentifier
        let task: Int

        init(session: URLSession, task: URLSessionTask) {
            self.session = ObjectIdentifier(session)
            self.task = task.taskIdentifier
        }
    }

    /// `nonisolated`：属性默认值在非隔离上下文里求值。
    nonisolated private static func makeDownloadConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 10 * 60
        configuration.waitsForConnectivity = false
        return configuration
    }

    override init() {
        super.init()
        UpdaterSupport.removeStaleWorkDirectories(in: FileManager.default.temporaryDirectory)
    }

    // MARK: 对外

    func start(info: UpdateInfo, onEvent: @escaping (Event) -> Void) {
        generation += 1
        eventHandler = onEvent
        guard let zipURL = info.zipDownloadURL, UpdaterSupport.isAllowedDownloadURL(zipURL) else {
            fail(.badInstallLocation("这个 Release 的安装包下载地址不在受信任的 GitHub 域名范围内，请前往下载页手动安装。"))
            return
        }
        // 位置不合适时连下载都不开始
        if let issue = UpdaterSupport.installLocationIssue(
            bundleURL: currentAppURL,
            volumeIsReadOnly: UpdaterSupport.volumeIsReadOnly(at: currentAppURL)
        ) {
            fail(.badInstallLocation(issue))
            return
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UpdaterSupport.workDirectoryPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            fail(.downloadFailed("无法创建临时目录：\(error.localizedDescription)"))
            return
        }
        workDirectory = workDir
        currentInfo = info
        zipFileName = zipURL.lastPathComponent
        lastReportedProgress = nil
        lastReportedAt = .distantPast

        let session = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: zipURL)
        // `didFinishDownloadingTo` 返回后系统会删掉临时文件，所以把目的地挂在任务上，在回调里立刻挪走
        task.taskDescription = workDir.appendingPathComponent(zipFileName).path
        downloadTask = task
        task.resume()
    }

    /// 取消下载并清理临时目录；不在下载阶段时什么都不做。
    func cancel() {
        guard downloadTask != nil else { return }
        generation += 1
        downloadTask?.cancel()
        downloadTask = nil
        session?.invalidateAndCancel()
        session = nil
        eventHandler = nil
        removeWorkDirectory()
    }

    // MARK: URLSessionDownloadDelegate
    //
    // 取消 / 失败后立刻重新开始时，旧会话的回调（含 `URLError.cancelled`）会迟到。每个回调都把 `session`
    // 带进主线程，入口处校验它仍是当前会话，否则丢弃——旧回调绝不能中止新下载或清掉新的工作目录。

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // 总大小未知（-1）时不报进度，界面走不确定进度条
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor [weak self] in
            self?.reportProgress(fraction, from: session)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        var moveError: String?
        if let destination = downloadTask.taskDescription, !destination.isEmpty {
            do {
                try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: destination))
            } catch {
                moveError = error.localizedDescription
            }
        } else {
            moveError = "下载任务缺少目标路径"
        }
        // 结果记在这里，由同一任务的完成回调在 delegate 队列上取走；不让两个无序的 Task 在主线程上先后写、读
        moveFailures.set(moveError, for: DownloadKey(session: session, task: downloadTask))
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let moveError = moveFailures.take(DownloadKey(session: session, task: task))
        let errorCode = (error as NSError?)?.code
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        Task { @MainActor [weak self] in
            self?.downloadDidComplete(
                session: session, moveError: moveError, statusCode: statusCode, errorCode: errorCode
            )
        }
    }

    // MARK: 流程

    private func reportProgress(_ fraction: Double, from session: URLSession) {
        guard session === self.session else { return }
        let value = min(max(fraction, 0), 1)
        let now = Date()
        guard UpdaterSupport.shouldReportProgress(
            value: value, last: lastReportedProgress, lastReportedAt: lastReportedAt, now: now
        ) else { return }
        lastReportedProgress = value
        lastReportedAt = now
        eventHandler?(.progress(value))
    }

    private func downloadDidComplete(session: URLSession, moveError: String?, statusCode: Int?, errorCode: Int?) {
        // 旧会话的迟到回调：此时 `currentInfo` / `workDirectory` 可能已经是新下载的，不能拿来当本次结果
        guard session === self.session else { return }
        downloadTask = nil
        guard let info = currentInfo, let workDir = workDirectory else { return }
        if let errorCode {
            let reason = URLError(URLError.Code(rawValue: errorCode)).localizedDescription
            fail(.downloadFailed(reason))
            return
        }
        if let statusCode, statusCode != 200 {
            fail(.downloadFailed("服务器返回 HTTP \(statusCode)"))
            return
        }
        if let moveError {
            fail(.downloadFailed("无法保存下载的安装包：\(moveError)"))
            return
        }
        let zipURL = workDir.appendingPathComponent(zipFileName)
        guard FileManager.default.fileExists(atPath: zipURL.path) else {
            fail(.downloadFailed("下载的安装包不存在"))
            return
        }
        eventHandler?(.verifying)
        Task { @MainActor [weak self] in
            await self?.verifyAndInstall(info: info, zipURL: zipURL)
        }
    }

    private func verifyAndInstall(info: UpdateInfo, zipURL: URL) async {
        let generation = self.generation
        let workDir = zipURL.deletingLastPathComponent()

        /// 中途被新的启动 / 取消顶替：这一次的结果全部作废。
        func isStale() -> Bool {
            if generation == self.generation { return false }
            if workDir != self.workDirectory {
                try? FileManager.default.removeItem(at: workDir)
            }
            return true
        }

        do {
            // 1) SHA-256：对照 Release 里的 SHA256SUMS.txt（fail-closed：缺失或非受信任域名拒绝安装）
            guard let checksumsURL = info.checksumsURL,
                  UpdaterSupport.isAllowedDownloadURL(checksumsURL),
                  let downloadSession = self.session else {
                throw AppUpdaterError.checksumMissing
            }
            let (data, response) = try await downloadSession.data(from: checksumsURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let expected = UpdaterSupport.expectedChecksum(
                    in: String(decoding: data, as: UTF8.self), forFileName: zipURL.lastPathComponent
                  ) else {
                throw AppUpdaterError.checksumMissing
            }
            let actual = try await Task.detached(priority: .userInitiated) {
                try UpdaterSupport.sha256Hex(ofFileAt: zipURL)
            }.value
            guard expected.caseInsensitiveCompare(actual) == .orderedSame else {
                throw AppUpdaterError.checksumMismatch(expected: expected, actual: actual)
            }
            guard !isStale() else { return }

            // 2) 解压，并确认里面确实是 StageBar
            let extractDirectory = workDir.appendingPathComponent("extracted", isDirectory: true)
            let unzip = try await Task.detached(priority: .userInitiated) { () -> UpdaterSupport.CommandResult in
                try? FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true)
                return try await UpdaterSupport.runCommand(
                    UpdaterSupport.dittoPath, ["-x", "-k", zipURL.path, extractDirectory.path]
                )
            }.value
            guard unzip.status == 0 else {
                throw AppUpdaterError.invalidArchive("无法解压安装包")
            }
            let newApp = extractDirectory.appendingPathComponent("StageBar.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: newApp.path) else {
                throw AppUpdaterError.invalidArchive("安装包的顶层没有 StageBar.app")
            }
            let bundleID = UpdaterSupport.bundleIdentifier(ofAppBundleAt: newApp)
            guard bundleID == UpdaterSupport.bundleIdentifier else {
                throw AppUpdaterError.invalidArchive(
                    "安装包里 StageBar.app 的标识符是 \(bundleID ?? "缺失")，不是 \(UpdaterSupport.bundleIdentifier)"
                )
            }
            guard !isStale() else { return }

            // 3) 签名校验
            let verification = try await UpdaterSupport.runCommand(
                UpdaterSupport.codesignPath, ["--verify", "--deep", "--strict", newApp.path]
            )
            guard verification.status == 0 else {
                throw AppUpdaterError.signatureVerificationFailed(
                    verification.output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            guard !isStale() else { return }

            // 4) 签名身份比对：只有同一张证书签发才静默替换；新版是 Ad-hoc 签名或证书变了，必须由用户确认
            let currentIdentity = try await identity(ofAppBundleAt: currentAppURL, scratchDirectory: workDir)
            let incomingIdentity = try await identity(ofAppBundleAt: newApp, scratchDirectory: workDir)
            guard !isStale() else { return }
            if UpdaterSupport.needsSignatureChangeConfirmation(current: currentIdentity, incoming: incomingIdentity) {
                let confirmed = confirmSignatureChangeHandler?(currentIdentity, incomingIdentity)
                    ?? Self.presentSignatureChangeAlert(current: currentIdentity, incoming: incomingIdentity)
                guard confirmed else { throw AppUpdaterError.signatureChangeDeclined }
            }
            guard !isStale() else { return }

            // 5) 替换并重启：脚本接管工作目录，由它在结束时清理
            eventHandler?(.installing)
            try launchReplacement(from: newApp, in: workDir)
            session?.finishTasksAndInvalidate()
            session = nil
            let handler = eventHandler
            eventHandler = nil
            handler?(.finished)
            (terminateHandler ?? { NSApp.terminate(nil) })()
        } catch let error as AppUpdaterError {
            guard !isStale() else { return }
            fail(error)
        } catch {
            guard !isStale() else { return }
            fail(.verificationFailed(error.localizedDescription))
        }
    }

    private func identity(ofAppBundleAt appURL: URL, scratchDirectory: URL) async throws -> CodeSignatureIdentity {
        if let provider = identityProvider {
            return try await provider(appURL)
        }
        return try await UpdaterSupport.signatureIdentity(ofAppBundleAt: appURL, scratchDirectory: scratchDirectory)
    }

    private func launchReplacement(from newApp: URL, in workDir: URL) throws {
        do {
            let scriptURL = workDir.appendingPathComponent("replace-stagebar.sh")
            try UpdaterSupport.replacementScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            let targetApp = currentAppURL.standardizedFileURL
            if let launcher = replacementLauncher {
                try launcher(scriptURL, targetApp, newApp, workDir)
            } else {
                try UpdaterSupport.launchDetached(
                    script: scriptURL,
                    oldPID: ProcessInfo.processInfo.processIdentifier,
                    targetApp: targetApp,
                    newApp: newApp,
                    workDir: workDir
                )
            }
        } catch {
            throw AppUpdaterError.launchFailed(error.localizedDescription)
        }
    }

    /// 原生确认框。StageBar 是常驻菜单栏的 accessory 应用，先把应用激活，弹窗才拿得到焦点。
    private static func presentSignatureChangeAlert(
        current: CodeSignatureIdentity,
        incoming: CodeSignatureIdentity
    ) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = UpdaterSupport.signatureChangeTitle(current: current, incoming: incoming)
        alert.informativeText = "重启后可能需要在「系统设置 › 隐私与安全性」中重新授予一次辅助功能与屏幕录制权限。"
            + "\n\n当前版本：\(current.summary)\n新版本：\(incoming.summary)\n\n是否继续更新？"
        alert.addButton(withTitle: "继续更新")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func fail(_ error: AppUpdaterError) {
        downloadTask = nil
        session?.invalidateAndCancel()
        session = nil
        removeWorkDirectory()
        let handler = eventHandler
        eventHandler = nil
        handler?(.failed(error))
    }

    private func removeWorkDirectory() {
        if let workDirectory {
            try? FileManager.default.removeItem(at: workDirectory)
        }
        workDirectory = nil
        currentInfo = nil
    }
}
