import Foundation

/// SMB 共享名自动发现：调用系统 `smbutil view -N //guest@<host>` 匿名枚举共享。
/// 绝不接触、拼接或打印任何密码；子进程走 BoundedProcess 有界超时与回收。
enum SMBShareDiscovery {
    static let executable = "/usr/bin/smbutil"
    static let timeout: TimeInterval = 8

    struct Result {
        let shares: [String]
        let issue: SMBShareDiscoveryIssue?
    }

    /// 发现指定主机上可用的 Disk 共享；失败时返回三语可操作原因。
    static func discover(host: String, port: Int) -> Result {
        guard let args = ProtocolLogic.smbutilViewArguments(host: host, port: port) else {
            return Result(shares: [], issue: .invalidHost)
        }
        let r = BoundedProcess.run(
            executable: executable,
            arguments: args,
            timeout: timeout,
            captureOutput: true
        )
        let shares = ProtocolLogic.parseSMBShareList(r.output)
        if let issue = ProtocolLogic.smbShareDiscoveryIssue(
            timedOut: r.timedOut, status: r.status, output: r.output
        ) {
            return Result(shares: shares, issue: issue)
        }
        return Result(shares: shares, issue: nil)
    }
}
