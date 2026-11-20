import Foundation

/// 一次 SSH 操作的临时目录：私有 agent 的套接字、known_hosts、ssh_config。
///
/// 路径要短：Unix 套接字有 104 字节上限，放在 Application Support 下会超。
/// 这里不放私钥，私钥只经 stdin 进 agent。
final class SSHWorkspace: Sendable {
    let root: String

    static var base: String {
        FileManager.default.homeDirectoryForCurrentUser.path + "/.vibe-foreman/ssh"
    }

    init() throws {
        let name = UUID().uuidString.prefix(8).lowercased()
        root = Self.base + "/" + name
        try FileManager.default.createDirectory(
            atPath: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func write(_ text: String, to name: String, mode: Int = 0o600) throws -> String {
        let path = root + "/" + name
        try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        return path
    }

    func remove() {
        ProcessSweeper.sweep(under: root)
        try? FileManager.default.removeItem(atPath: root)
    }

    /// App 崩溃时留下的目录。只清一小时前的，别碰正在跑的测试。
    static func removeStale(olderThan age: TimeInterval = 3600) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: base) else { return }
        for name in names {
            let path = base + "/" + name
            guard let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > age else { continue }
            ProcessSweeper.sweep(under: path)
            try? manager.removeItem(atPath: path)
        }
    }
}

/// 跑一个系统 SSH 工具并收集输出。环境从空开始，宿主的 `SSH_AUTH_SOCK` 不会混进来。
enum SSHCommand {
    struct Output {
        var termination: StreamingProcess.Termination
        var stdout: String
        var stderr: String
    }

    static func run(
        _ tool: String,
        _ arguments: [String],
        environment: [String: String] = [:],
        input: Data? = nil,
        timeout: TimeInterval = 20
    ) -> Output {
        let collector = OutputCollector()
        let errors = OutputCollector()
        var fullEnvironment = environment
        fullEnvironment["LANG"] = "C"
        fullEnvironment["PATH"] = "/usr/bin:/bin"
        let spec = StreamingProcess.Spec(
            executable: tool,
            arguments: arguments,
            environment: fullEnvironment,
            timeout: timeout,
            standardInput: input
        )
        let termination = StreamingProcess(spec) { stream, data in
            (stream == .stdout ? collector : errors).append(data)
        }.run()
        return Output(termination: termination, stdout: collector.text, stderr: errors.text)
    }
}

/// App 私有的 ssh-agent。**不碰用户的 agent，也不读 `~/.ssh`。**
///
/// Key 加载时带存活时间：App 崩溃后 agent 成了孤儿进程，key 也不会一直留在内存里。
final class PrivateAgent: @unchecked Sendable {
    enum LoadError: Error, Equatable {
        case invalidFormat
        case passphraseRequired
        case wrongPassphrase
        case failed(String)
    }

    /// 只回答第一次提示。ssh-add 问第二次（开头是 Bad）时给空值让它放弃，否则会一直重试。
    private static let askpassScript = """
    #!/bin/sh
    case "$1" in Bad*) exit 0;; esac
    printf '%s\\n' "$HUB_ASKPASS_VALUE"

    """

    let socket: String
    private let workspace: SSHWorkspace
    private let process: StreamingProcess
    private let exited = DispatchSemaphore(value: 0)

    init(workspace: SSHWorkspace) {
        self.workspace = workspace
        socket = workspace.root + "/a.sock"
        process = StreamingProcess(.init(
            executable: "/usr/bin/ssh-agent",
            arguments: ["-D", "-a", socket]
        )) { _, _ in }
    }

    func start() throws {
        Thread.detachNewThread { [process, exited] in
            _ = process.run()
            exited.signal()
        }
        for _ in 0..<60 {
            if FileManager.default.fileExists(atPath: socket) { return }
            usleep(50_000)
        }
        stop()
        throw LoadError.failed("ssh-agent 没有启动")
    }

    func stop() {
        process.cancel()
        _ = exited.wait(timeout: .now() + 3)
    }

    func load(privateKey: String, passphrase: String?, lifetime: Int) -> Result<Void, LoadError> {
        let askpass: String
        do {
            askpass = try workspace.write(Self.askpassScript, to: "askpass", mode: 0o700)
        } catch {
            return .failure(.failed("\(error)"))
        }
        let output = SSHCommand.run(
            "/usr/bin/ssh-add",
            ["-t", String(lifetime), "-"],
            environment: [
                "SSH_AUTH_SOCK": socket,
                "SSH_ASKPASS": askpass,
                "SSH_ASKPASS_REQUIRE": "force",
                "HUB_ASKPASS_VALUE": passphrase ?? "",
            ],
            input: Data(privateKey.utf8)
        )
        if output.termination.succeeded { return .success(()) }
        if output.stderr.contains("invalid format") { return .failure(.invalidFormat) }
        if output.termination.answered {
            // 口令不对时 ssh-add 不输出任何东西，只有退出码。
            return .failure((passphrase ?? "").isEmpty ? .passphraseRequired : .wrongPassphrase)
        }
        return .failure(.failed(output.termination.spawnError ?? "ssh-add 没有在限时内结束"))
    }

    func listPublicKey() -> String? {
        let output = SSHCommand.run("/usr/bin/ssh-add", ["-L"], environment: ["SSH_AUTH_SOCK": socket])
        return output.stdout.split(separator: "\n").first.map(String.init)
    }

    func listFingerprint() -> String? {
        let output = SSHCommand.run("/usr/bin/ssh-add", ["-l"], environment: ["SSH_AUTH_SOCK": socket])
        return output.stdout.split(separator: "\n").first.map(String.init)
    }
}

/// 导入 key 前的检查。走的就是以后连接要走的路（灌进 agent），能灌进去才算有效。
public enum SSHKeyInspector {
    public enum Failure: Error, Equatable {
        case empty
        case tooLarge
        case publicKeyGiven
        case invalidFormat
        case passphraseRequired
        case wrongPassphrase
        case failed(String)
    }

    public struct Inspected: Equatable, Sendable {
        public var publicKey: String
        public var fingerprint: String
        public var keyType: String
        /// 规范化后的私钥，存这份。
        public var privateKey: String
    }

    /// 私钥文件不会超过这个大小。选错文件时不要整个读进 ssh-add。
    public static let maximumSize = 64 * 1024

    /// 网页和聊天工具里复制出来的 key 常丢结尾换行或带 CRLF，ssh-add 都会报 invalid format。
    static func normalize(_ text: String) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return unified + "\n"
    }

    public static func inspect(privateKey: String, passphrase: String?) -> Result<Inspected, Failure> {
        let trimmed = privateKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .failure(.empty) }
        if privateKey.utf8.count > maximumSize { return .failure(.tooLarge) }
        if trimmed.hasPrefix("ssh-") || trimmed.hasPrefix("ecdsa-") { return .failure(.publicKeyGiven) }

        let normalized = normalize(privateKey)
        do {
            let workspace = try SSHWorkspace()
            defer { workspace.remove() }
            let agent = PrivateAgent(workspace: workspace)
            try agent.start()
            defer { agent.stop() }

            switch agent.load(privateKey: normalized, passphrase: passphrase, lifetime: 30) {
            case .failure(.invalidFormat): return .failure(.invalidFormat)
            case .failure(.passphraseRequired): return .failure(.passphraseRequired)
            case .failure(.wrongPassphrase): return .failure(.wrongPassphrase)
            case .failure(.failed(let reason)): return .failure(.failed(reason))
            case .success: break
            }
            guard let publicLine = agent.listPublicKey(),
                  let fingerprintLine = agent.listFingerprint(),
                  let parsed = parseFingerprint(fingerprintLine) else {
                return .failure(.failed("读不到公钥"))
            }
            let publicKey = publicLine.split(separator: " ").prefix(2).joined(separator: " ")
            return .success(Inspected(
                publicKey: publicKey,
                fingerprint: parsed.sha256,
                keyType: parsed.keyType,
                privateKey: normalized
            ))
        } catch {
            return .failure(.failed("\(error)"))
        }
    }

    /// `256 SHA256:xxx 注释可能带空格 (ED25519)`。
    static func parseFingerprint(_ line: String) -> HostKeyPin.Fingerprint? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("SHA256:"),
              let last = parts.last, last.hasPrefix("("), last.hasSuffix(")") else { return nil }
        return .init(keyType: String(last.dropFirst().dropLast()), sha256: String(parts[1]))
    }
}

/// 取服务器指纹。**这一步不做信任判断**，结果要人核对后才固定。
public enum HostKeyScanner {
    public enum Failure: Error, Equatable {
        case invalidServer(String)
        case noKeys
        case failed(String)
    }

    public static func scan(_ server: PublishServer) -> Result<HostKeyPin, Failure> {
        guard PublishServer.isValidHost(server.host), (1...65535).contains(server.port) else {
            return .failure(.invalidServer("地址或端口不合法"))
        }
        let output = SSHCommand.run(
            "/usr/bin/ssh-keyscan",
            ["-T", "8", "-p", String(server.port), server.host],
            timeout: 20
        )
        guard output.termination.launched else {
            return .failure(.failed(output.termination.spawnError ?? "ssh-keyscan 没有启动"))
        }
        let lines = parseKnownHosts(output.stdout, expectedName: server.knownHostsName)
        guard !lines.isEmpty else { return .failure(.noKeys) }

        let printed = SSHCommand.run(
            "/usr/bin/ssh-keygen", ["-lf", "-"],
            input: Data((lines.joined(separator: "\n") + "\n").utf8)
        )
        let fingerprints = printed.stdout.split(separator: "\n")
            .compactMap { SSHKeyInspector.parseFingerprint(String($0)) }
        guard !fingerprints.isEmpty else { return .failure(.failed("算不出指纹")) }
        return .success(HostKeyPin(knownHostsLines: lines, fingerprints: fingerprints))
    }

    /// 只留「这台机器 + key 类型 + key」三段的行。
    /// 对方返回的内容不可信，多余的字段可能是 known_hosts 里的标记或别的主机。
    static func parseKnownHosts(_ text: String, expectedName: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 3, !line.hasPrefix("#"), parts[0] == expectedName else { return nil }
            return String(line)
        }
    }
}

/// 「体检」：只用这里导入的 key 和固定的指纹，跑一组只读命令。连得上才有结果，所以也是连接测试。
public enum SSHConnectionTest {
    public enum Outcome: Equatable, Sendable {
        case connected(String)
        /// 指纹和固定的不一样。可能是重装过，也可能是被劫持。
        case hostKeyChanged
        /// 连上了，但服务器不接受这把 key。
        case keyRejected
        case unreachable(String)
        case failed(String)
    }

    static let probeCommand = ServerHealth.probeCommand

    public static func run(
        server: PublishServer,
        identity: SSHIdentity,
        secret: SSHIdentitySecret,
        timeout: TimeInterval = 25
    ) -> Outcome {
        if let error = server.validationError { return .failed(error) }
        guard let pin = server.hostKey else { return .failed("还没有固定服务器指纹") }
        do {
            let workspace = try SSHWorkspace()
            defer { workspace.remove() }
            let agent = PrivateAgent(workspace: workspace)
            try agent.start()
            defer { agent.stop() }

            switch agent.load(privateKey: secret.privateKey, passphrase: secret.passphrase, lifetime: 60) {
            case .success: break
            case .failure(let error): return .failed("这把 key 加载失败：\(error)")
            }
            let config = try writeConfig(
                server: server, identity: identity, pin: pin,
                workspace: workspace, agentSocket: agent.socket
            )
            // 不传 HOME 也不影响：OpenSSH 按用户数据库找家目录，隔离靠 -F 和下面的配置。
            let output = SSHCommand.run(
                "/usr/bin/ssh", ["-F", config, "target", probeCommand],
                timeout: timeout
            )
            return classify(output)
        } catch {
            return .failed("\(error)")
        }
    }

    /// `-F` 让 ssh 跳过 `~/.ssh/config` 和 `/etc/ssh/ssh_config`。
    /// `IdentitiesOnly` + 公钥文件：只用这把 key，不去试 `~/.ssh/id_*`。
    static func writeConfig(
        server: PublishServer,
        identity: SSHIdentity,
        pin: HostKeyPin,
        workspace: SSHWorkspace,
        agentSocket: String
    ) throws -> String {
        let knownHosts = try workspace.write(pin.knownHostsLines.joined(separator: "\n") + "\n", to: "known_hosts")
        // ssh 会按私钥的规矩检查这个文件的权限，0644 会被拒绝。
        let publicKey = try workspace.write(identity.publicKey + "\n", to: "id.pub")
        return try workspace.write("""
        Host target
          HostName \(server.host)
          Port \(server.port)
          User \(server.user)
          IdentityAgent \(agentSocket)
          IdentityFile \(publicKey)
          IdentitiesOnly yes
          UserKnownHostsFile \(knownHosts)
          GlobalKnownHostsFile /dev/null
          StrictHostKeyChecking yes
          UpdateHostKeys no
          BatchMode yes
          PreferredAuthentications publickey
          ConnectTimeout 12
          ConnectionAttempts 1
          ForwardAgent no
          ForwardX11 no
          ClearAllForwardings yes
          ControlMaster no
          ControlPath none
          ProxyCommand none
          PermitLocalCommand no

        """, to: "ssh_config")
    }

    static func classify(_ output: SSHCommand.Output) -> Outcome {
        if output.termination.timedOut { return .unreachable("等了太久没有连上") }
        if !output.termination.launched {
            return .failed(output.termination.spawnError ?? "ssh 没有启动")
        }
        if output.termination.succeeded {
            return .connected(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if output.stderr.contains("Host key verification failed") { return .hostKeyChanged }
        if output.stderr.contains("Permission denied") { return .keyRejected }
        let lastLine = output.stderr.split(separator: "\n").last.map(String.init) ?? "退出码 \(output.termination.status)"
        return .unreachable(lastLine)
    }
}
