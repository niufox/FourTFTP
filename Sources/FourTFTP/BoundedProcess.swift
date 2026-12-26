import Foundation
import Darwin

/// 有界子进程执行结果
struct BoundedProcessResult {
    let status: Int32
    let timedOut: Bool
    let output: String
}

/// 所有子进程都必须有超时与回收，避免 rclone / mount_smbfs / probe 长期悬挂。
enum BoundedProcess {
    private static let lock = NSLock()
    private static var active: [Int32: Process] = [:]

    /// 注册进程到全局 active 表（所有 Process 都必须经过这里）；退出后自动注销，避免陈旧 PID 复用误杀
    static func register(_ p: Process) {
        let pid = p.processIdentifier
        lock.lock()
        active[pid] = p
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            lock.lock()
            if active[pid] === p { active.removeValue(forKey: pid) }
            lock.unlock()
        }
    }

    static func unregister(_ p: Process) {
        lock.lock()
        active.removeValue(forKey: p.processIdentifier)
        lock.unlock()
    }

    /// 终止本 app 启动的一切子进程：先 SIGTERM，再 SIGKILL，并确认退出。
    static func killAll() {
        lock.lock()
        let procs = Array(active.values)
        lock.unlock()
        for p in procs {
            terminateAndReap(p, grace: 1.0, killGrace: 1.5)
        }
    }

    /// 统一的两级终止与回收：SIGTERM → SIGKILL → waitUntilExit（有界）
    /// 返回进程是否已确认退出。
    @discardableResult
    private static func terminateAndReap(_ p: Process, grace: TimeInterval, killGrace: TimeInterval) -> Bool {
        guard p.isRunning else { return true }
        let pid = p.processIdentifier
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            sem.signal()
        }
        p.terminate()
        if sem.wait(timeout: .now() + grace) == .success { return true }
        if p.isRunning { kill(pid, SIGKILL) }
        return sem.wait(timeout: .now() + killGrace) == .success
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
        register(p)
        defer {
            unregister(p)
            closePipe(pipe)
        }

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + timeout)
        if waited == .timedOut {
            terminateAndReap(p, grace: 1.0, killGrace: 2.0)
            return BoundedProcessResult(status: p.terminationStatus, timedOut: true, output: "")
        }
        let data = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        let text = String(data: data, encoding: .utf8) ?? ""
        return BoundedProcessResult(status: p.terminationStatus, timedOut: false, output: text)
    }

    /// 显式关闭 pipe 两端，避免 fd 泄漏
    private static func closePipe(_ pipe: Pipe?) {
        guard let pipe = pipe else { return }
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }

    /// 带界等待一个已启动的 Process（用于 mount_webdav / rclone 守护进程）
    @discardableResult
    static func waitForExit(_ p: Process, timeout: TimeInterval) -> Bool {
        register(p)
        defer { unregister(p) }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .success { return true }
        return terminateAndReap(p, grace: 1.5, killGrace: 2.0)
    }
}
