import Foundation
import OSLog

// MARK: - Phase 3：GUI Agent 自动开项目、建对话与独占租约调度器（GUIDispatcher）
//
// 职责：
// 1. 维护全局串行 FIFO 独占租约队列（桌面 macOS 只有一个前台焦点与系统剪贴板，同一时刻仅允许一个 GUI 投递执行）；
// 2. 与手动「去处理」共享 `AgentMailDispatchService.focusLease`，避免自动派发与人工点击撞车；
// 3. 在持有租约期间执行「自动打开项目目录（auto_open_project）→ 轮询就绪 → 触发新建对话（new_session）→ 粘贴校验 → 回车 → 还原剪贴板」，
//    投递完成后立刻将派发记录落为 `completed` 并释放租约，不长期锁死同一 GUI App 的后续任务；
// 4. 支持通过 `cancel_dispatch` 取消排队中（`queued`）或正在等待窗口就绪的 GUI 派发。

private let guiDispatcherLogger = Logger(subsystem: "com.stagebar.app", category: "GUIDispatcher")

final class GUIDispatcher: @unchecked Sendable {
    private struct QueueEntry: Sendable {
        let prepared: PreparedTaskDispatch
        let request: TaskDispatchRequest
        let bundleID: String
    }

    private let mailStore: AgentMailStore
    private let dispatchService: AgentMailDispatchService
    private let directoryExists: @Sendable (String) -> Bool
    private let defaultOptions: AutomatedGUIDispatchOptions

    private let stateLock = NSLock()
    private var queue: [QueueEntry] = []
    private var isPumping = false
    private var activeDispatchID: String?
    private var activeDeliveryTask: Task<AutomatedGUIDispatchReport, Never>?
    private var cancelledIDs: Set<String> = []

    /// 测试或诊断用：通知一次 GUI 投递结束（成功 / 降级 / 取消）。
    var onDeliveryFinished: (@Sendable (_ dispatchID: String, _ report: AutomatedGUIDispatchReport?) -> Void)?

    init(
        mailStore: AgentMailStore,
        dispatchService: AgentMailDispatchService,
        defaultOptions: AutomatedGUIDispatchOptions = AutomatedGUIDispatchOptions(),
        directoryExists: @escaping @Sendable (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) {
        self.mailStore = mailStore
        self.dispatchService = dispatchService
        self.defaultOptions = defaultOptions
        self.directoryExists = directoryExists
    }

    // MARK: - 派发与取消

    func dispatch(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        let prepared: PreparedTaskDispatch
        do {
            prepared = try mailStore.prepareTaskDispatch(
                request,
                supportedChannels: [.gui],
                initialStatus: .queued,
                enforceAgentExclusivity: false,
                directoryExists: directoryExists
            )
        } catch {
            completion(.failure(error))
            return
        }

        let dispatchID = prepared.dispatch.dispatchID
        let bundleID = prepared.agent.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else {
            let msg = "GUI Agent「\(prepared.agent.displayName)」未配置 bundle_id，无法执行 GUI 派发"
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .failed, errorMessage: msg)
            completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
            return
        }

        let entry = QueueEntry(prepared: prepared, request: request, bundleID: bundleID)

        let queuePosition: Int
        let shouldStartPump: Bool
        stateLock.lock()
        if !isPumping {
            isPumping = true
            queue.append(entry)
            queuePosition = 0
            shouldStartPump = true
        } else {
            queue.append(entry)
            // 正在执行的那一项占位置 0，排队中的从 1 起算
            queuePosition = queue.count
            shouldStartPump = false
        }
        stateLock.unlock()

        let reportedStatus: TaskDispatchStatus
        if queuePosition == 0 {
            _ = try? mailStore.markTaskDispatchRunning(dispatchID: dispatchID)
            reportedStatus = .running
        } else {
            reportedStatus = .queued
        }

        if shouldStartPump {
            startPump()
        }

        completion(.success(TaskDispatchResult(
            dispatchID: dispatchID,
            projectID: prepared.project.id,
            taskID: prepared.task.taskID,
            role: prepared.dispatch.role,
            agentID: prepared.agent.agentID,
            cwd: prepared.dispatch.cwd,
            acpSessionID: "",
            status: reportedStatus,
            reusedSession: false,
            channelType: .gui,
            bundleID: bundleID,
            queuePosition: queuePosition
        )))
    }

    func cancel(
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
        let finalReason = reason.isEmpty ? "已通过 cancel_dispatch 取消 GUI 派发" : String(reason.prefix(TaskDispatchLimits.reasonLength))

        var taskToCancel: Task<AutomatedGUIDispatchReport, Never>?
        stateLock.lock()
        cancelledIDs.insert(running.dispatchID)
        queue.removeAll(where: { $0.prepared.dispatch.dispatchID == running.dispatchID })
        if activeDispatchID == running.dispatchID {
            taskToCancel = activeDeliveryTask
        }
        stateLock.unlock()

        taskToCancel?.cancel()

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

    /// 应用退出或测试收尾时清空排队并取消当前投递。
    func shutdownAll() {
        stateLock.lock()
        let pending = queue
        queue.removeAll()
        let activeID = activeDispatchID
        let task = activeDeliveryTask
        if let activeID { cancelledIDs.insert(activeID) }
        for item in pending {
            cancelledIDs.insert(item.prepared.dispatch.dispatchID)
        }
        stateLock.unlock()

        task?.cancel()
        for item in pending {
            _ = try? mailStore.finishTaskDispatch(
                dispatchID: item.prepared.dispatch.dispatchID,
                status: .cancelled,
                errorMessage: "StageBar 退出，排队中的 GUI 派发已取消"
            )
        }
        if let activeID {
            _ = try? mailStore.finishTaskDispatch(
                dispatchID: activeID,
                status: .cancelled,
                errorMessage: "StageBar 退出，GUI 派发已取消"
            )
        }
    }

    // MARK: - 串行独占租约泵（MainActor）

    private func startPump() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runPumpLoop()
        }
    }

    @MainActor
    private func runPumpLoop() async {
        while true {
            guard let entry = dequeueNextEntry() else { return }
            let dispatchID = entry.prepared.dispatch.dispatchID

            if isCancelled(dispatchID) {
                clearActive(dispatchID: dispatchID)
                onDeliveryFinished?(dispatchID, nil)
                continue
            }

            _ = try? mailStore.markTaskDispatchRunning(dispatchID: dispatchID)

            // 获取全局焦点/剪贴板独占租约（与手动「去处理」共享同一把锁）
            await dispatchService.focusLease.acquire()

            var deliveredReport: AutomatedGUIDispatchReport?
            if !isCancelled(dispatchID) {
                let mailRequest = Self.makeMailRequest(prepared: entry.prepared, bundleID: entry.bundleID)
                let instruction = MailDispatchInstruction.taskText(prepared: entry.prepared)
                var options = defaultOptions
                options.newSession = entry.request.newSession
                options.autoOpenProject = entry.request.autoOpenProject
                // 超时上限受请求 timeoutSeconds 约束，同时保留窗口就绪等待的合理上限
                options.windowReadyTimeout = min(defaultOptions.windowReadyTimeout, TimeInterval(entry.request.timeoutSeconds))
                let resolvedOptions = options

                let service = dispatchService
                let deliveryTask = Task { @MainActor in
                    await service.dispatchAutomated(
                        request: mailRequest,
                        instructionText: instruction,
                        options: resolvedOptions
                    )
                }
                setActiveTask(deliveryTask, for: dispatchID)
                deliveredReport = await deliveryTask.value
            }

            // 投递完毕立刻释放独占租约，绝不长期锁死同一 GUI App 的后续任务
            dispatchService.focusLease.release()

            let wasCancelled = isCancelled(dispatchID)
            clearActive(dispatchID: dispatchID)

            if wasCancelled {
                _ = try? mailStore.finishTaskDispatch(
                    dispatchID: dispatchID,
                    status: .cancelled,
                    errorMessage: "已取消 GUI 派发"
                )
            } else if let report = deliveredReport {
                recordOutcome(report, prepared: entry.prepared, bundleID: entry.bundleID)
            }

            onDeliveryFinished?(dispatchID, deliveredReport)
        }
    }

    private func dequeueNextEntry() -> QueueEntry? {
        stateLock.lock()
        defer { stateLock.unlock() }
        while !queue.isEmpty {
            let next = queue.removeFirst()
            let id = next.prepared.dispatch.dispatchID
            if cancelledIDs.contains(id) {
                cancelledIDs.remove(id)
                continue
            }
            activeDispatchID = id
            activeDeliveryTask = nil
            return next
        }
        activeDispatchID = nil
        activeDeliveryTask = nil
        isPumping = false
        return nil
    }

    private func setActiveTask(_ task: Task<AutomatedGUIDispatchReport, Never>, for dispatchID: String) {
        stateLock.lock()
        if activeDispatchID == dispatchID {
            activeDeliveryTask = task
        }
        let cancelled = cancelledIDs.contains(dispatchID)
        stateLock.unlock()
        if cancelled {
            task.cancel()
        }
    }

    private func clearActive(dispatchID: String) {
        stateLock.lock()
        if activeDispatchID == dispatchID {
            activeDispatchID = nil
            activeDeliveryTask = nil
        }
        cancelledIDs.remove(dispatchID)
        stateLock.unlock()
    }

    private func isCancelled(_ dispatchID: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelledIDs.contains(dispatchID)
    }

    private func recordOutcome(_ report: AutomatedGUIDispatchReport, prepared: PreparedTaskDispatch, bundleID: String) {
        let dispatchID = prepared.dispatch.dispatchID
        let mailReq = Self.makeMailRequest(prepared: prepared, bundleID: bundleID)
        switch report.outcome {
        case .submitted(let appName), .filled(let appName):
            var tags: [String] = []
            if report.openedProject { tags.append("已打开项目") }
            if report.triggeredNewSession { tags.append("新建对话") }
            let suffix = tags.isEmpty ? "" : "（\(tags.joined(separator: " / "))）"
            let actionLabel = (report.outcome == .submitted(appName: appName)) ? "已投递并发送给" : "已填入"
            let summary = "\(actionLabel) \(appName)\(suffix)"
            _ = try? mailStore.updateTaskDispatchActivity(dispatchID: dispatchID, lastToolCall: summary)
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .completed)
            guiDispatcherLogger.info("GUI dispatch completed: \(dispatchID) -> \(summary)")

        case .degraded(let reason):
            let text = MailDispatchMessages.toast(for: .degraded(reason), request: mailReq)
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .failed, errorMessage: text)
            guiDispatcherLogger.warning("GUI dispatch degraded: \(dispatchID) -> \(text)")

        case .copiedOnly, .ignoredByDebounce:
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .failed, errorMessage: "GUI 派发未完成投递")
        }
    }

    private static func makeMailRequest(prepared: PreparedTaskDispatch, bundleID: String) -> MailDispatchRequest {
        MailDispatchRequest(
            projectID: prepared.project.id,
            projectDisplayName: prepared.project.displayName,
            rootPath: prepared.dispatch.cwd,
            toRole: prepared.dispatch.role,
            target: .message(
                subject: prepared.task.title,
                threadID: prepared.task.threadID ?? prepared.task.taskID,
                messageID: prepared.dispatch.dispatchID
            ),
            bundleID: bundleID,
            windowTitleHint: prepared.roleRecord.windowTitleHint
        )
    }
}
