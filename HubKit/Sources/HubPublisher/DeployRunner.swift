import Foundation

/// 上线：把产物传到目标机，一口气执行**人已经确认过的**计划里的部署命令。
///
/// AI 不参与这一步。设计文档里让 AI 自己连服务器要配 hubssh 包装、askpass 逐条签名，
/// 而计划里的命令本来就是人看过的原文 —— 由 App 原样执行，命令和人看到的一字不差，
/// 没有「AI 临场多跑了一条」的可能。代价是步骤失败时 AI 不能现场修，只能停下来（改过线上就回滚）。
///
/// 早先生产机每一步都要人点「执行」，12 步点 12 下。人在确认计划时已经看过全部命令，
/// 逐条再点只是把同一个判断做 12 遍，还让人以为上线做到一半停下是正常的。

/// 上线要连的那台机器，以及连它要用的东西。
public struct DeployTarget: Sendable {
    public var server: PublishServer
    public var identity: SSHIdentity
    public var secret: SSHIdentitySecret
    public var remotePath: String
    public var healthCheckURL: String
    /// 有的话，上线结束往 `memory/{alias}.md` 回写一行。
    public var maintenance: ServerMaintenance?

    public init(
        server: PublishServer, identity: SSHIdentity, secret: SSHIdentitySecret,
        remotePath: String, healthCheckURL: String, maintenance: ServerMaintenance? = nil
    ) {
        self.server = server
        self.identity = identity
        self.secret = secret
        self.remotePath = remotePath
        self.healthCheckURL = healthCheckURL
        self.maintenance = maintenance
    }

    /// 产物上传目录。出计划时就定下，原样写进提示词，计划里的步骤直接引用它。
    public static func uploadDirectory(remotePath: String, runID: String) -> String {
        (remotePath.hasSuffix("/") ? String(remotePath.dropLast()) : remotePath) + "/.vf-upload/" + runID
    }
}

/// 一次 SSH 会话能做的事。真实实现见 `SSHDeployConnection`；测试注入假的。
public protocol DeployConnection: Sendable {
    /// 在目标机上执行一条命令。输出边跑边回调。
    func run(_ command: String, timeout: TimeInterval, output: @escaping @Sendable (String) -> Void) -> DeployCommandResult
    /// 传一个本地文件到目标机的绝对路径。
    func upload(local: String, remote: String, timeout: TimeInterval) -> DeployCommandResult
    func close()
}

public struct DeployCommandResult: Equatable, Sendable {
    public var status: Int32
    public var output: String
    public var timedOut: Bool

    public init(status: Int32, output: String = "", timedOut: Bool = false) {
        self.status = status
        self.output = output
        self.timedOut = timedOut
    }

    public var succeeded: Bool { status == 0 && !timedOut }
}

public typealias DeployConnector = @Sendable (DeployTarget) throws -> DeployConnection

public enum DeployRules {
    static let stepTimeout: TimeInterval = 10 * 60
    static let uploadTimeout: TimeInterval = 30 * 60

    /// verify 步骤没过时重试几次、每次隔多久。服务重启后要几十秒才开始监听（erp-admin 实测二十多秒），
    /// 检查抢在前面就会把好版本当坏版本回滚掉。verify 按约定只检查不改东西，重跑是安全的。
    static let verifyRetries = 3
    static let verifyRetryPause: TimeInterval = 15

    /// 动磁盘之前，部署目录所在分区至少要留的余量：数据库、日志也要写。
    static let diskHeadroom: Int64 = 1 << 30

    /// 计划里要特别提醒人看一眼的命令。只在审计划时标黄，运行时不拦（拦了就不是一次跑完）。
    /// 不求全，挡住手滑和「顺手清一下」：删数据卷、停服务、关机、批量删除、改防火墙、清 crontab、递归删除。
    static let dangerousPatterns: [String] = [
        #"compose\s+down\s+.*-v\b"#, #"compose\s+down\s+-v"#, #"\bvolume\s+(rm|prune)\b"#, #"\bsystem\s+prune\b"#,
        #"\bsystemctl\s+(stop|disable|mask)\b"#, #"\b(shutdown|reboot|halt|poweroff)\b"#,
        #"\bfind\b.*-delete\b"#, #"\biptables\b"#, #"\bufw\b"#, #"\bcrontab\s+-r\b"#,
        #"\brm\s+(-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r|-r\b|-R\b|--recursive)"#,
        #"\bdrop\s+(database|table)\b"#, #"\btruncate\b"#, #"\bmkfs\b"#, #"\bdd\s+if="#,
    ]

    /// `uploadDirectory`：本次的上传目录。计划最后一步按要求要 `rm -rf` 它，这一条不算危险，
    /// 否则每份写对了的计划都会被一键发布拦下来。只放过「整条 rm 的目标就是这个目录」，
    /// 后面再跟别的路径（`rm -rf <上传目录> /data`）照样算危险。
    public static func isDangerous(_ command: String, uploadDirectory: String? = nil) -> Bool {
        var checked = command
        if let uploadDirectory, uploadDirectory.hasPrefix("/"), uploadDirectory.count > 1 {
            checked = removingUploadCleanup(checked, uploadDirectory: uploadDirectory)
        }
        return dangerousPatterns.contains { checked.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    static func removingUploadCleanup(_ command: String, uploadDirectory: String) -> String {
        let dir = NSRegularExpression.escapedPattern(for: uploadDirectory.hasSuffix("/") ? String(uploadDirectory.dropLast()) : uploadDirectory)
        let pattern = #"(sudo\s+(-n\s+)?)?rm\s+-[a-zA-Z]+\s+(["']?)"# + dir + #"/?\3(?=\s*(;|&&|\|\||$))"#
        return command.replacingOccurrences(of: pattern, with: ":", options: .regularExpression)
    }

    /// 会改动线上的命令：替换文件、动容器、重启服务。AI 漏标 phase 时，App 用它推断从哪一步开始动线上。
    /// 宁可认多（备份用的 cp 也算），认多了只是失败时多回滚一次；认少了会把动过线上的失败当成「线上没动」。
    static let liveChangePatterns: [String] = [
        #"\b(cp|mv|install|rsync|ln|tar|unzip|tee|chmod|chown)\b"#, #"\bsed\s+-i\b"#,
        #"\bdocker\s+(cp|restart|start|stop|kill|rm|run|compose|load|tag)\b"#,
        #"\bdocker-compose\b"#, #"\bsystemctl\s+(restart|reload|start|stop)\b"#, #"\bservice\s+\S+\s+(restart|reload|start|stop)\b"#,
        #"\bpm2\s+(reload|restart|start|stop|delete)\b"#, #"\bnginx\s+-s\b"#, #"\b(kill|killall|pkill)\b"#, #"\bsupervisorctl\b"#,
    ]

    static func changesLive(_ command: String) -> Bool {
        liveChangePatterns.contains { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 只是删掉本次上传目录的步骤。
    static func isUploadCleanup(_ command: String, uploadDirectory: String?) -> Bool {
        guard let uploadDirectory, uploadDirectory.hasPrefix("/") else { return false }
        let rest = removingUploadCleanup(command, uploadDirectory: uploadDirectory)
        guard rest != command else { return false }
        return rest.replacingOccurrences(of: #"set\s+-e|[:;&|\s]"#, with: "", options: .regularExpression).isEmpty
    }

    /// 在服务器上编译。产物都在本机打好，生产机只运行；在上面编译曾经 OOM 杀掉过数据库。
    static let serverBuildPatterns: [String] = [
        #"\bcompose\b.*\bbuild\b"#, #"\bcompose\b.*\bup\b.*--build\b"#, #"\bdocker\s+build\b"#,
        #"\bgo\s+(build|run|install)\b"#, #"\bnpm\s+(ci|install|i|run\s+build)\b"#,
        #"\b(yarn|pnpm)\s+(install|build|run\s+build)\b"#, #"\bcargo\s+build\b"#, #"\bmvn\b"#, #"\bgradle\b"#,
    ]

    public static func buildsOnServer(_ command: String) -> Bool {
        serverBuildPatterns.contains { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 查部署目录所在分区还剩多少。目录可能还没建，就往上找第一个存在的父目录。
    static func diskProbe(_ remotePath: String) -> String {
        "p=\(quote(remotePath)); while [ ! -e \"$p\" ] && [ \"$p\" != / ]; do p=$(dirname \"$p\"); done; df -Pk \"$p\""
    }

    /// 从 `df -Pk` 的输出里取可用字节数。看不懂就返回 nil：不因为查不到而挡住上线。
    static func availableBytes(fromDF output: String) -> Int64? {
        let lines = output.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2, lines[0].contains("Avail") else { return nil }
        let columns = lines[lines.count - 1].split(whereSeparator: \.isWhitespace)
        guard columns.count >= 4, let kilobytes = Int64(columns[3]) else { return nil }
        return kilobytes * 1024
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 单引号包起来给远端 shell。
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 健康检查：App 自己 curl，重试 3 次。
    static func checkHealth(_ url: String, attempts: Int = 3, pause: TimeInterval = 5) -> (ok: Bool, detail: String) {
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme ?? "") else {
            return (false, "健康检查地址不是 http(s)：\(url)")
        }
        var detail = ""
        for attempt in 1...attempts {
            let output = SSHCommand.run(
                "/usr/bin/curl", ["-fsS", "-m", "15", "-o", "/dev/null", "-w", "%{http_code}", url], timeout: 20
            )
            if output.termination.succeeded { return (true, "HTTP \(output.stdout)") }
            detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if attempt < attempts { Thread.sleep(forTimeInterval: pause) }
        }
        return (false, detail.isEmpty ? "健康检查没通过" : detail)
    }
}

/// 真的 SSH：私有 agent + 固定指纹 + 只用这把 key。和「测试连接」同一套配置。
final class SSHDeployConnection: DeployConnection, @unchecked Sendable {
    private let workspace: SSHWorkspace
    private let agent: PrivateAgent
    private let config: String

    static let connector: DeployConnector = { target in try SSHDeployConnection(target: target) }

    init(target: DeployTarget) throws {
        if let error = target.server.validationError { throw DeployError(error) }
        guard let pin = target.server.hostKey else { throw DeployError("「\(target.server.name)」还没有固定指纹") }
        workspace = try SSHWorkspace()
        agent = PrivateAgent(workspace: workspace)
        do {
            try agent.start()
            // 一步最多十分钟，key 只活这么久；下一步重新连、重新加载。
            if case .failure(let error) = agent.load(
                privateKey: target.secret.privateKey, passphrase: target.secret.passphrase, lifetime: 15 * 60
            ) {
                throw DeployError("SSH Key 加载失败：\(error)")
            }
            config = try SSHConnectionTest.writeConfig(
                server: target.server, identity: target.identity, pin: pin,
                workspace: workspace, agentSocket: agent.socket
            )
        } catch {
            agent.stop()
            workspace.remove()
            throw error
        }
    }

    func run(_ command: String, timeout: TimeInterval, output: @escaping @Sendable (String) -> Void) -> DeployCommandResult {
        stream("/usr/bin/ssh", ["-F", config, "target", "--", command], timeout: timeout, output: output)
    }

    func upload(local: String, remote: String, timeout: TimeInterval) -> DeployCommandResult {
        stream("/usr/bin/scp", ["-F", config, "-S", "/usr/bin/ssh", "-q", local, "target:" + remote],
               timeout: timeout, output: { _ in })
    }

    private func stream(_ tool: String, _ arguments: [String], timeout: TimeInterval,
                        output: @escaping @Sendable (String) -> Void) -> DeployCommandResult {
        let collector = OutputCollector()
        let termination = StreamingProcess(.init(
            executable: tool, arguments: arguments,
            environment: ["LANG": "C", "PATH": "/usr/bin:/bin"], timeout: timeout
        )) { _, data in
            collector.append(data)
            output(String(decoding: data, as: UTF8.self))
        }.run()
        let status: Int32 = termination.answered && termination.signal == nil ? termination.status : -1
        return DeployCommandResult(status: status, output: collector.text, timedOut: termination.timedOut)
    }

    func close() {
        agent.stop()
        workspace.remove()
    }
}

struct DeployError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
