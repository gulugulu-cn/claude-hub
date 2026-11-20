import Darwin
import Foundation

/// 阶段结束后清理逃出进程组的残留。
///
/// 进程组管不到调过 `setsid` 的后台进程。不清理的话，打包阶段（跑着不可信的
/// npm postinstall）留下的进程可以一直等到部署阶段，趁 agent 套接字出现时用它。
public enum ProcessSweeper {

    /// 找出 cwd 或命令行落在 `root` 里的进程（不含自己）。
    public static func processes(under root: String) -> [pid_t] {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return allPIDs().filter { pid in
            guard pid != getpid() else { return false }
            if let cwd = workingDirectory(of: pid), cwd == root || cwd.hasPrefix(prefix) {
                return true
            }
            return arguments(of: pid).contains { $0 == root || $0.contains(prefix) }
        }
    }

    /// SIGKILL 这些残留，返回杀掉的 pid。此时阶段已结束，不需要给它们善后的机会。
    @discardableResult
    public static func sweep(under root: String) -> [pid_t] {
        let found = processes(under: root)
        for pid in found { kill(pid, SIGKILL) }
        return found
    }

    private static func allPIDs() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        // 留余量：两次调用之间可能有新进程。
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let count = proc_listallpids(&pids, size)
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count))).filter { $0 > 0 }
    }

    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
    }

    /// `KERN_PROCARGS2`：argc（4 字节）+ 可执行路径 + 填充 NUL + argv。
    /// 别的用户的进程读不到，返回空，这正好：我们只管自己起的进程。
    private static func arguments(of pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }

        let argc = buffer.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        var result: [String] = []
        while index < size, result.count < argc {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            result.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return result
    }
}
