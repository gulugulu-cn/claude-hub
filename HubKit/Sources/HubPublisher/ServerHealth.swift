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
    /// 服务器自己出网用的那个地址（多半是内网 IP）。地址栏填的是域名或公网 IP 时，这个能对上是哪台机器。
    public var primaryAddress: String?
    /// 在跑的容器：属于哪个 compose 项目、项目目录、docker 日志在哪、多大。
    public var containerList: [Container] = []

    public struct Container: Equatable, Sendable {
        public var name: String
        /// compose 项目名。不是 compose 起的为空。
        public var project: String
        /// compose 的工作目录，也就是项目在服务器上的目录。
        public var directory: String
        public var image: String
        /// docker 的 json 日志文件。默认不轮转，会一直长。
        public var logPath: String
        public var logBytes: Int64?
    }

    /// 按项目目录归在一起的容器。
    public struct DeployedProject: Equatable, Sendable, Identifiable {
        public var name: String
        public var directory: String
        public var containers: [Container]
        public var id: String { directory.isEmpty ? name : directory }
        public var logBytes: Int64 { containers.reduce(0) { $0 + ($1.logBytes ?? 0) } }
    }

    /// 同一个目录起的容器算一个项目，日志最大的排前面：最该先看的是哪个在吃磁盘。
    public var projects: [DeployedProject] {
        var groups: [String: [Container]] = [:]
        for container in containerList {
            groups[container.directory.isEmpty ? "/" + container.name : container.directory, default: []].append(container)
        }
        return groups.map { key, containers in
            let directory = containers[0].directory
            return DeployedProject(
                name: Self.projectName(directory: directory, project: containers[0].project, fallback: containers[0].name),
                directory: directory,
                containers: containers.sorted { ($0.logBytes ?? 0) > ($1.logBytes ?? 0) }
            )
        }
        .sorted { $0.logBytes != $1.logBytes ? $0.logBytes > $1.logBytes : $0.name < $1.name }
    }

    /// compose 项目名默认取目录名，`deploy/docker-compose` 这种目录得到的是「docker-compose」，
    /// 看不出是哪个项目：往上找第一个不是部署目录的名字（erp-admin）。
    static func projectName(directory: String, project: String, fallback: String) -> String {
        let generic: Set<String> = ["docker-compose", "docker", "compose", "deploy", "deployment"]
        guard !directory.isEmpty else { return project.isEmpty ? fallback : project }
        if !project.isEmpty, !generic.contains(project) { return project }
        let parts = directory.split(separator: "/").map(String.init)
        return parts.last { !generic.contains($0) } ?? (project.isEmpty ? fallback : project)
    }

    /// 在服务器上跑的命令。每行 `键=值`，取不到的留空 —— 机器之间差别很大
    /// （没有 docker、不是 Linux），一项失败不能让整次体检作废。
    static let probeCommand = [
        #"echo "os=$(uname -srm)""#,
        #"echo "load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || uptime | sed 's/.*averages\{0,1\}: *//' | cut -d' ' -f1 | tr -d ,)""#,
        #"echo "cpus=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)""#,
        #"echo "mem=$(free -m 2>/dev/null | awk '/^Mem:/{print $3" "$2}')""#,
        #"echo "disk=$(df -Pk / | awk 'NR==2{print $5" "$4}')""#,
        // 部署用户常常不在 docker 组里（prod-kr 就是），直接 docker ps 会被拒，
        // 以前拒了也算出「0 个容器」。先试本人，再试免密 sudo；都不行就留空，不能报 0。
        #"echo "docker=$(command -v docker >/dev/null 2>&1 && ids=$(docker ps -q 2>/dev/null || sudo -n docker ps -q 2>/dev/null) && printf '%s' "$ids" | grep -c .)""#,
        #"echo "uptime=$(cut -d. -f1 /proc/uptime 2>/dev/null)""#,
        // 只问路由表「出网走哪个源地址」，不真的发包；没有 ip 命令（macOS）就留空。
        #"echo "ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')""#,
        // 每个容器一行：名字|compose 项目|项目目录|日志文件|日志字节数|镜像。日志在 /var/lib/docker 下，只有 root 能 stat。
        #"D=; if command -v docker >/dev/null 2>&1; then if docker ps -q >/dev/null 2>&1; then D=docker; elif sudo -n docker ps -q >/dev/null 2>&1; then D="sudo -n docker"; fi; fi"#,
        #"if [ -n "$D" ]; then ids=$($D ps -q); [ -n "$ids" ] && $D inspect -f '{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{.LogPath}}|{{.Config.Image}}' $ids 2>/dev/null | while IFS='|' read -r n p w l i; do s=$(stat -c %s "$l" 2>/dev/null || sudo -n stat -c %s "$l" 2>/dev/null); echo "ctr=$n|$p|$w|$l|$s|$i"; done; fi"#,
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
            case "ip" where !value.isEmpty: health.primaryAddress = value
            case "ctr":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard fields.count >= 6 else { continue }
                health.containerList.append(Container(
                    name: fields[0].hasPrefix("/") ? String(fields[0].dropFirst()) : fields[0],
                    project: fields[1], directory: fields[2], image: fields[5...].joined(separator: "|"),
                    logPath: fields[3], logBytes: Int64(fields[4])
                ))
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
