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

    /// 终止本 app 启动的一切子进程（退出时兜底）
    static func killAll() {
        lock.lock()
        let procs = Array(active.values)
        lock.unlock()
        for p in procs where p.isRunning {
            kill(p.processIdentifier, SIGKILL)
        }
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
        let pipe = Pipe()
        if captureOutput {
            p.standardOutput = pipe
            p.standardError = pipe
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do {
            try p.run()
        } catch {
            return BoundedProcessResult(status: -1, timedOut: false, output: "")
        }
        let pid = p.processIdentifier
        lock.lock(); active[pid] = p; lock.unlock()
        defer {
            lock.lock(); active.removeValue(forKey: pid); lock.unlock()
        }

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + timeout)
        if waited == .timedOut {
            if p.isRunning { p.terminate() }
            let grace = sem.wait(timeout: .now() + 1.0)
            if grace == .timedOut && p.isRunning {
                kill(pid, SIGKILL)
                _ = sem.wait(timeout: .now() + 1.0)
            }
            if captureOutput { try? pipe.fileHandleForReading.close() }
            return BoundedProcessResult(status: p.terminationStatus, timedOut: true, output: "")
        }
        let data = captureOutput ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        let text = String(data: data, encoding: .utf8) ?? ""
        return BoundedProcessResult(status: p.terminationStatus, timedOut: false, output: text)
    }

    /// 带界等待一个已启动的 Process（用于 rclone 守护进程）
    @discardableResult
    static func waitForExit(_ p: Process, timeout: TimeInterval) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            p.waitUntilExit()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .success { return true }
        if p.isRunning { p.terminate() }
        if sem.wait(timeout: .now() + 1.5) == .success { return true }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        return sem.wait(timeout: .now() + 1.0) == .success
    }
}
