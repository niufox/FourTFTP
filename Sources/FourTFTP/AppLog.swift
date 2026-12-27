import Foundation
import Darwin

/// 应用日志追加：单行写入必须完整、原子、不交错。
/// - 同进程内通过串行队列串行化（AppModel 与多个 ServerMount 共用）
/// - 跨进程（多实例 / 子进程）通过文件 flock 互斥
/// - 以 O_APPEND 打开，整行在锁内写入；仅在 EINTR / 部分写时重试，绝不 seek
enum AppLog {

    private static let writeQueue = DispatchQueue(label: "com.fourtftp.applog.write")

    /// 统一日志行格式：`[ISO8601] [slug] message`（无 slug 时省略 `[slug]`）
    static func line(_ message: String, slug: String? = nil) -> String {
        let stamp = ISO8601DateFormatter().string(from: Date())
        if let slug = slug {
            return "[\(stamp)] [\(slug)] \(message)\n"
        }
        return "[\(stamp)] \(message)\n"
    }

    /// 原子追加一行或多行到日志文件：单次写系统调用完成整行，不与其他写入者交错。
    static func append(_ text: String, to url: URL) {
        let data = Data(text.utf8)
        writeQueue.sync {
            appendData(data, to: url)
        }
    }

    /// 底层写入（调用方已持有 writeQueue 或处于测试单线程环境）：
    /// O_APPEND + flock 保证同一行不会被并发写拆开或覆盖前缀。
    static func appendData(_ data: Data, to url: URL) {
        guard !data.isEmpty else { return }
        let path = url.path
        let dir = url.deletingLastPathComponent().path
        if !FileManager.default.fileExists(atPath: dir) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { return }
        }
        defer { _ = flock(fd, LOCK_UN) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                offset += n
            }
        }
    }
}
