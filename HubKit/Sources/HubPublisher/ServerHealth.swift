import Foundation

/// 一次体检的结果：负载、内存、磁盘、容器。全部来自只读命令。
public struct ServerHealth: Equatable, Sendable {
    public var system = ""
    public var load: Double?
    public var cpus: Int?
    public var memoryUsedMB: Int?
    public var memoryTotalMB: Int?
    public var diskUsedPercent: Int?
    public var diskFreeKB: Int?
    public var containers: Int?
    public var uptimeSeconds: Int?

    /// 在服务器上跑的命令。每行 `键=值`，取不到的留空 —— 机器之间差别很大
    /// （没有 docker、不是 Linux），一项失败不能让整次体检作废。
    static let probeCommand = [
        #"echo "os=$(uname -srm)""#,
        #"echo "load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || uptime | sed 's/.*averages\{0,1\}: *//' | cut -d' ' -f1 | tr -d ,)""#,
        #"echo "cpus=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)""#,
        #"echo "mem=$(free -m 2>/dev/null | awk '/^Mem:/{print $3" "$2}')""#,
        #"echo "disk=$(df -Pk / | awk 'NR==2{print $5" "$4}')""#,
        #"echo "docker=$(command -v docker >/dev/null 2>&1 && docker ps -q 2>/dev/null | wc -l | tr -d ' ')""#,
        #"echo "uptime=$(cut -d. -f1 /proc/uptime 2>/dev/null)""#,
    ].joined(separator: "; ")

    public static func parse(_ text: String) -> ServerHealth {
        var health = ServerHealth()
        for line in text.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            let numbers = value.split(separator: " ").map { $0.replacingOccurrences(of: "%", with: "") }
            switch line[..<separator] {
            case "os": health.system = value
            case "load": health.load = Double(value)
            case "cpus": health.cpus = Int(value)
            case "mem" where numbers.count == 2:
                health.memoryUsedMB = Int(numbers[0])
                health.memoryTotalMB = Int(numbers[1])
            case "disk" where numbers.count == 2:
                health.diskUsedPercent = Int(numbers[0])
                health.diskFreeKB = Int(numbers[1])
            case "docker": health.containers = Int(value)
            case "uptime": health.uptimeSeconds = Int(value)
            default: break
            }
        }
        return health
    }

    /// 负载除以核数：1.0 表示 CPU 刚好排满。
    public var loadFraction: Double? {
        guard let load, let cpus, cpus > 0 else { return nil }
        return load / Double(cpus)
    }

    public var memoryFraction: Double? {
        guard let memoryUsedMB, let memoryTotalMB, memoryTotalMB > 0 else { return nil }
        return Double(memoryUsedMB) / Double(memoryTotalMB)
    }

    public var diskFraction: Double? {
        diskUsedPercent.map { Double($0) / 100 }
    }

    /// 有一项到了该看一眼的程度。磁盘满是部署失败最常见的原因。
    public var needsAttention: Bool {
        [loadFraction, memoryFraction, diskFraction].contains { ($0 ?? 0) >= 0.9 }
    }
}
