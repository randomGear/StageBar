import AppKit
import Darwin
import Foundation

final class ProcessMonitor: @unchecked Sendable {
    private struct CpuSample {
        let totalTimeNs: UInt64
        let timestamp: TimeInterval
    }

    private struct RawProcessSnapshot {
        let pid: pid_t
        let ppid: pid_t
        let path: String
        let memoryBytes: UInt64
        let totalCpuTimeNs: UInt64
    }

    private var previousCpuSamples: [pid_t: CpuSample] = [:]
    /// 独立的 ACP 子进程 CPU 基线：避免与 `sample()` 共用同一份字典导致紧接着调用时 dt ≈ 0、CPU 恒为 0%。
    private var previousSubprocessCpuSamples: [pid_t: CpuSample] = [:]
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = UInt64(info.numer)
        self.timebaseDenom = max(1, UInt64(info.denom))
    }

    /// Samples all user-accessible processes and aggregates memory, CPU, and process count per managed app.
    func sample(
        managedApps: [ManagedApp],
        runningAppsSnapshot: [(bundleID: String, pid: pid_t, bundlePath: String, isFrontmost: Bool)]
    ) -> [String: AppMetrics] {
        let now = ProcessInfo.processInfo.systemUptime
        let allProcs = captureAllProcesses()

        // Build children adjacency map (ppid -> [pid])
        var childrenByParent: [pid_t: [pid_t]] = [:]
        var procByPid: [pid_t: RawProcessSnapshot] = [:]
        procByPid.reserveCapacity(allProcs.count)

        for p in allProcs {
            procByPid[p.pid] = p
            if p.ppid > 1 {
                childrenByParent[p.ppid, default: []].append(p.pid)
            }
        }

        // Compute per-PID instantaneous CPU %
        var cpuPercentByPid: [pid_t: Double] = [:]
        var nextSamples: [pid_t: CpuSample] = [:]
        nextSamples.reserveCapacity(allProcs.count)

        for p in allProcs {
            nextSamples[p.pid] = CpuSample(totalTimeNs: p.totalCpuTimeNs, timestamp: now)
            if let prev = previousCpuSamples[p.pid] {
                let dt = now - prev.timestamp
                if dt > 0.1 && p.totalCpuTimeNs >= prev.totalTimeNs {
                    let deltaCpuSeconds = Double(p.totalCpuTimeNs - prev.totalTimeNs) / 1_000_000_000.0
                    let pct = (deltaCpuSeconds / dt) * 100.0
                    cpuPercentByPid[p.pid] = min(max(0.0, pct), 1600.0)
                }
            }
        }
        previousCpuSamples = nextSamples

        // Group running NSRunningApplication instances by bundleID
        var runningByBundle: [String: [(pid: pid_t, bundlePath: String, isFrontmost: Bool)]] = [:]
        for item in runningAppsSnapshot {
            runningByBundle[item.bundleID, default: []].append((item.pid, item.bundlePath, item.isFrontmost))
        }

        var result: [String: AppMetrics] = [:]

        for app in managedApps {
            let instances = runningByBundle[app.bundleIdentifier] ?? []
            guard !instances.isEmpty else {
                result[app.bundleIdentifier] = AppMetrics(isRunning: false)
                continue
            }

            // Collect all PIDs belonging to this app via:
            // 1) Process tree descent from every running main PID
            // 2) Executable path prefix matching the .app bundle (catches launchd-parented helpers)
            var matchedPids = Set<pid_t>()
            var queue: [pid_t] = instances.map(\.pid)
            for pid in queue {
                matchedPids.insert(pid)
            }

            while !queue.isEmpty {
                let current = queue.removeFirst()
                if let children = childrenByParent[current] {
                    for child in children where !matchedPids.contains(child) {
                        matchedPids.insert(child)
                        queue.append(child)
                    }
                }
            }

            let bundlePrefix: String = {
                let raw = instances.first?.bundlePath.isEmpty == false ? instances[0].bundlePath : app.appPath
                guard !raw.isEmpty else { return "" }
                return raw.hasSuffix("/") ? raw : raw + "/"
            }()

            if !bundlePrefix.isEmpty {
                for p in allProcs where p.path.hasPrefix(bundlePrefix) {
                    matchedPids.insert(p.pid)
                }
            }

            var totalMem: UInt64 = 0
            var totalCpu: Double = 0.0
            for pid in matchedPids {
                if let snap = procByPid[pid] {
                    totalMem &+= snap.memoryBytes
                }
                if let cpu = cpuPercentByPid[pid] {
                    totalCpu += cpu
                }
            }

            let primaryPid = instances.first?.pid
            let isFront = instances.contains(where: \.isFrontmost)

            result[app.bundleIdentifier] = AppMetrics(
                isRunning: true,
                isFrontmost: isFront,
                pid: primaryPid,
                processCount: matchedPids.count,
                memoryBytes: totalMem,
                cpuPercent: totalCpu,
                activeSecondsToday: 0
            )
        }

        return result
    }

    /// Samples memory and CPU for specific subprocess trees (e.g. spawned ACP agent processes).
    func sampleSubprocessTrees(rootPIDs: [pid_t]) -> [pid_t: (memoryBytes: UInt64, cpuPercent: Double)] {
        guard !rootPIDs.isEmpty else { return [:] }
        let now = ProcessInfo.processInfo.systemUptime
        let allProcs = captureAllProcesses()

        var childrenByParent: [pid_t: [pid_t]] = [:]
        var procByPid: [pid_t: RawProcessSnapshot] = [:]
        for p in allProcs {
            procByPid[p.pid] = p
            if p.ppid > 1 {
                childrenByParent[p.ppid, default: []].append(p.pid)
            }
        }

        var nextSubprocessSamples: [pid_t: CpuSample] = [:]
        var output: [pid_t: (UInt64, Double)] = [:]
        for root in rootPIDs {
            var matched = Set<pid_t>([root])
            var queue: [pid_t] = [root]
            while !queue.isEmpty {
                let cur = queue.removeFirst()
                if let children = childrenByParent[cur] {
                    for c in children where !matched.contains(c) {
                        matched.insert(c)
                        queue.append(c)
                    }
                }
            }

            var totalMem: UInt64 = 0
            var totalCpu: Double = 0.0
            for pid in matched {
                if let snap = procByPid[pid] {
                    totalMem &+= snap.memoryBytes
                    nextSubprocessSamples[pid] = CpuSample(totalTimeNs: snap.totalCpuTimeNs, timestamp: now)
                    if let prev = previousSubprocessCpuSamples[pid] {
                        let dt = now - prev.timestamp
                        if dt > 0.1 && snap.totalCpuTimeNs >= prev.totalTimeNs {
                            let deltaSec = Double(snap.totalCpuTimeNs - prev.totalTimeNs) / 1_000_000_000.0
                            totalCpu += min(max(0.0, (deltaSec / dt) * 100.0), 1600.0)
                        }
                    }
                }
            }
            output[root] = (totalMem, totalCpu)
        }
        previousSubprocessCpuSamples = nextSubprocessSamples

        return output
    }

    private func captureAllProcesses() -> [RawProcessSnapshot] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        var capacity = max(256, Int(estimatedCount) + 256)
        var pids: [pid_t] = []
        var actualCount: Int32 = 0
        for attempt in 0..<3 {
            pids = [pid_t](repeating: 0, count: capacity)
            let bufferSize = Int32(capacity * MemoryLayout<pid_t>.stride)
            actualCount = proc_listallpids(&pids, bufferSize)
            if actualCount <= 0 { return [] }
            if Int(actualCount) < capacity || attempt == 2 {
                break
            }
            capacity *= 2
        }
        guard actualCount > 0 else { return [] }

        let count = min(Int(actualCount), capacity)
        var snapshots: [RawProcessSnapshot] = []
        snapshots.reserveCapacity(count)

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var taskAll = proc_taskallinfo()
            let size = Int32(MemoryLayout<proc_taskallinfo>.stride)
            let ret = proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &taskAll, size)
            guard ret == size else { continue }

            let ppid = pid_t(taskAll.pbsd.pbi_ppid)

            // Prefer ri_phys_footprint (matches Activity Monitor Memory column)
            var memoryBytes: UInt64 = taskAll.ptinfo.pti_resident_size
            var rusage = rusage_info_v4()
            let rusageResult = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
                }
            }
            if rusageResult == 0 && rusage.ri_phys_footprint > 0 {
                memoryBytes = rusage.ri_phys_footprint
            }

            // Convert Mach absolute time ticks to nanoseconds (important on Apple Silicon)
            let totalTicks = taskAll.ptinfo.pti_total_user &+ taskAll.ptinfo.pti_total_system
            let totalNs = (totalTicks / timebaseDenom) &* timebaseNumer &+ ((totalTicks % timebaseDenom) &* timebaseNumer) / timebaseDenom

            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let path: String = pathLen > 0 ? String(cString: pathBuffer) : ""

            snapshots.append(
                RawProcessSnapshot(
                    pid: pid,
                    ppid: ppid,
                    path: path,
                    memoryBytes: memoryBytes,
                    totalCpuTimeNs: totalNs
                )
            )
        }

        return snapshots
    }
}
