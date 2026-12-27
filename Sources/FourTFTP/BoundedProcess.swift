import Foundation
import Darwin

/// 有界子进程执行结果
struct BoundedProcessResult {
    let status: Int32
    let timedOut: Bool
    let output: String
}

/// 单个子进程的退出状态缓存：
/// 后台轮询 isRunning 确认退出后才标记 finished，之后才允许读取 terminationStatus，
/// 彻底避免进程仍运行时访问 NSConcreteTask.terminationStatus 抛异常导致 SIGABRT。
/// 不使用 Process.waitUntilExit()：其在非主线程依赖当前线程 CFRunLoop 等待退出通知，
/// 并发/快速退出/迟启动等待线程时可能错过唤醒而无限挂起。
final class ProcessExitMonitor {
    private let condition = NSCondition()
    private var finished = false
    private var cachedStatus: Int32?
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    func markFinished() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// 有界等待进程退出并返回退出码；若超时仍未确认退出则返回 nil（绝不读取 terminationStatus）。
    func waitStatus(timeout: TimeInterval) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while !finished {
            if !condition.wait(until: deadline) { break }
        }
        guard finished else {
            condition.unlock()
            return nil
        }
        let status: Int32
        if let cached = cachedStatus {
            status = cached
        } else {
            // 已确认退出，此时读取 terminationStatus 是安全的
            status = process.terminationStatus
            cachedStatus = status
        }
        condition.unlock()
        return status
    }
}

/// 所有子进程都必须有超时与回收，避免 rclone / mount_smbfs / probe 长期悬挂。
enum BoundedProcess {
    private static let lock = NSLock()
    private static var active: [Int32: Process] = [:]
    private static var monitors: [Int32: ProcessExitMonitor] = [:]
    /// 超时且未能在 killGrace 内确认回收时使用的哨兵退出码，区别于正常退出码
    static let timedOutStatus: Int32 = -1

    /// 注册进程到全局 active 表（所有 Process 都必须经过这里）；退出后自动注销，避免陈旧 PID 复用误杀。
    /// 重复注册同一 Process 幂等复用同一个退出监视器，避免重复启动退出监视。
    @discardableResult
    static func register(_ p: Process) -> ProcessExitMonitor {
        let pid = p.processIdentifier
        lock.lock()
        if let existing = monitors[pid], active[pid] === p {
            let monitor = existing
            lock.unlock()
            return monitor
        }
        let monitor = ProcessExitMonitor(p)
        active[pid] = p
        monitors[pid] = monitor
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            // 不调用 waitUntilExit()：其内部 CFRunLoop 等待在并发/快速退出时可能错过唤醒无限挂起。
            // 有界短轮询 isRunning；确认退出后 markFinished，waitStatus 才读取 terminationStatus。
            while p.isRunning {
                usleep(2_000)
            }
            monitor.markFinished()
            lock.lock()
            if active[pid] === p { active.removeValue(forKey: pid) }
            if monitors[pid] === monitor { monitors.removeValue(forKey: pid) }
            lock.unlock()
        }
        return monitor
    }

    static func unregister(_ p: Process) {
        let pid = p.processIdentifier
        lock.lock()
        if active[pid] === p {
            active.removeValue(forKey: pid)
            monitors.removeValue(forKey: pid)
        }
        lock.unlock()
    }

    /// 终止本 app 启动的一切子进程：先 SIGTERM，再 SIGKILL，并确认退出。
    static func killAll() {
        lock.lock()
        let procs = Array(active.values)
        lock.unlock()
        for p in procs {
            let monitor = register(p)
            terminateAndReap(p, monitor: monitor, grace: 1.0, killGrace: 1.5)
        }
    }

    /// 统一的两级终止与回收：SIGTERM → SIGKILL → 有界等待退出
    /// 返回确认退出后的退出码；若 killGrace 内仍未确认退出则返回 nil，
    /// 调用方不得在此时读取 terminationStatus。
    @discardableResult
    private static func terminateAndReap(_ p: Process,
                                         monitor: ProcessExitMonitor,
                                         grace: TimeInterval,
                                         killGrace: TimeInterval) -> Int32? {
        if let status = monitor.waitStatus(timeout: 0) { return status }
        guard p.isRunning else {
            // 进程已退出但后台监视尚未标记：有界等待状态刷新
            return monitor.waitStatus(timeout: killGrace)
        }
        let pid = p.processIdentifier
        p.terminate()
        if let status = monitor.waitStatus(timeout: grace) { return status }
        if p.isRunning { kill(pid, SIGKILL) }
        return monitor.waitStatus(timeout: killGrace)
    }

    /// 去掉代理环境变量，保证回环与局域网直连
    static func cleanEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                  "http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
            env.removeValue(forKey: k)
        }
        env["NO_PROXY"] = "*"
        env["no_proxy"] = "*"
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// 运行外部命令，最多等待 timeout 秒：超时先 SIGTERM，再 SIGKILL，并等待回收。
    /// captureOutput 为 true 时返回 stdout+stderr（调用方负责脱敏，绝不记录明文密码）。
    /// 超时分支绝不读取仍在运行的 process.terminationStatus。
    @discardableResult
    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:],
        timeout: TimeInterval,
        captureOutput: Bool = false
    ) -> BoundedProcessResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = cleanEnvironment(environment)
        var pipe: Pipe?
        if captureOutput {
            let p2 = Pipe()
            p.standardOutput = p2
            p.standardError = p2
            pipe = p2
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do {
            try p.run()
        } catch {
            closePipe(pipe)
            return BoundedProcessResult(status: -1, timedOut: false, output: "")
        }
        let monitor = register(p)
        defer {
            unregister(p)
            closePipe(pipe)
        }

        if let status = monitor.waitStatus(timeout: timeout) {
            let data = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            return BoundedProcessResult(status: status, timedOut: false, output: text)
        }
        // 超时：SIGTERM → SIGKILL → 有界等待回收；仅确认退出后采用真实退出码，
        // 否则返回哨兵状态，绝不在进程仍运行时访问 terminationStatus。
        let reapStatus = terminateAndReap(p, monitor: monitor, grace: 1.0, killGrace: 2.0)
        return BoundedProcessResult(status: reapStatus ?? timedOutStatus, timedOut: true, output: "")
    }

    /// 显式关闭 pipe 两端，避免 fd 泄漏
    private static func closePipe(_ pipe: Pipe?) {
        guard let pipe = pipe else { return }
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }

    /// 带界等待一个已启动的 Process（用于 mount_webdav / rclone 守护进程）。
    /// 返回 true 仅表示在 timeout 内正常退出；超时会终止并回收进程后返回 false，
    /// 调用方在返回 false 时不得读取 terminationStatus。
    @discardableResult
    static func waitForExit(_ p: Process, timeout: TimeInterval) -> Bool {
        let monitor = register(p)
        defer { unregister(p) }
        if monitor.waitStatus(timeout: timeout) != nil { return true }
        terminateAndReap(p, monitor: monitor, grace: 1.5, killGrace: 2.0)
        return false
    }
}
