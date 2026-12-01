import Foundation

/// 服务器的角色。决定它能不能当构建机。
public enum ServerRole: String, Codable, CaseIterable, Sendable {
    case build
    case staging
    case production

    public var label: String {
        switch self {
        case .build: return "构建机"
        case .staging: return "测试"
        case .production: return "生产"
        }
    }
}

/// 固定下来的服务器指纹。
public struct HostKeyPin: Codable, Equatable, Sendable {
    public struct Fingerprint: Codable, Equatable, Hashable, Sendable {
        public var keyType: String
        public var sha256: String

        public init(keyType: String, sha256: String) {
            self.keyType = keyType
            self.sha256 = sha256
        }
    }

    /// known_hosts 的原文，连接时写进一次性的 known_hosts。
    public var knownHostsLines: [String]
    public var fingerprints: [Fingerprint]

    public init(knownHostsLines: [String], fingerprints: [Fingerprint]) {
        self.knownHostsLines = knownHostsLines
        self.fingerprints = fingerprints
    }
}

public struct PublishServer: Codable, Identifiable, Equatable, Sendable {
    /// 地址栏里填的是不是直接的 IP（不用再解析）。
    public var hostIsIPAddress: Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// 地址栏填的是域名时，解析出来的 IP。阻塞，放后台调。填的就是 IP 或解析失败返回空。
    public static func resolve(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let address = String(cString: buffer)
                if !addresses.contains(address) { addresses.append(address) }
            }
            cursor = info.pointee.ai_next
        }
        return addresses
    }

    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var user: String
    public var role: ServerRole
    public var identityID: UUID?
    public var hostKey: HostKeyPin?
    /// 从 server-maintenance 导入的：那边的别名。上线后往 `memory/{alias}.md` 回写历史要用。
    public var maintenanceAlias: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 22,
        user: String = "",
        role: ServerRole = .staging,
        identityID: UUID? = nil,
        hostKey: HostKeyPin? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.role = role
        self.identityID = identityID
        self.hostKey = hostKey
    }

    /// 这几个值会进 ssh 的配置和命令行。以 `-` 开头的主机名会被当成选项，
    /// 带换行的会往配置里多塞一行指令，所以这里只放行白名单字符。
    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "填写名称" }
        if !Self.isValidHost(host) { return "地址只能是域名或 IP，例如 10.0.0.8" }
        if !(1...65535).contains(port) { return "端口要在 1 到 65535 之间" }
        if !Self.isValidUser(user) { return "用户名只能包含字母、数字、点、下划线和连字符" }
        return nil
    }

    static func isValidHost(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9.:][A-Za-z0-9.:-]*/) != nil
    }

    static func isValidUser(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9._][A-Za-z0-9._-]*/) != nil
    }

    /// known_hosts 里这台机器的写法。非 22 端口带方括号，IPv6 也一样要括起来才不歧义。
    var knownHostsName: String {
        port == 22 ? host : "[\(host)]:\(port)"
    }
}

/// 导入的 SSH key 里可以公开的部分。私钥单独存，不进可观察状态。
public struct SSHIdentity: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// `ssh-ed25519 AAAA…`，不带注释。
    public var publicKey: String
    public var fingerprint: String
    public var keyType: String

    public init(id: UUID = UUID(), name: String, publicKey: String, fingerprint: String, keyType: String) {
        self.id = id
        self.name = name
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.keyType = keyType
    }
}

public struct SSHIdentitySecret: Codable, Equatable, Sendable {
    public var privateKey: String
    public var passphrase: String?

    public init(privateKey: String, passphrase: String?) {
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}

public enum BuildMode: String, Codable, CaseIterable, Sendable {
    case local
    case remote

    public var label: String {
        switch self {
        case .local: return "本地打包"
        case .remote: return "远程打包"
        }
    }
}

/// 一个仓库怎么发布。键是仓库主目录，worktree 共用。
///
/// 项目专有的路径和说明只放加密库，不写进仓库里的 `projects.yaml`。
public struct ProjectPublishConfig: Codable, Equatable, Sendable {
    public var engine: AgentEngine
    public var buildMode: BuildMode
    public var buildServerID: UUID?
    public var targetServerID: UUID?
    public var remotePath: String
    public var healthCheckURL: String
    public var notes: String
    /// 上次选的发布来源（主目录或某个 worktree）。可选字段：旧文件里没有它。
    public var sourcePath: String?
    /// 勾选的部署手册（skill 名字）。每次发布时快照原文进计划，见 `SkillCatalog`。
    public var skills: [String] = []
    /// 发布标签的格式，`{n}` 是每次 +1 的那一段，如 `hj_v2.{n}.0`。空 = 不打标签。见 `ReleaseTagger`。
    public var tagFormat: String = ""

    public init(
        engine: AgentEngine = .claude,
        buildMode: BuildMode = .local,
        buildServerID: UUID? = nil,
        targetServerID: UUID? = nil,
        remotePath: String = "",
        healthCheckURL: String = "",
        notes: String = ""
    ) {
        self.engine = engine
        self.buildMode = buildMode
        self.buildServerID = buildServerID
        self.targetServerID = targetServerID
        self.remotePath = remotePath
        self.healthCheckURL = healthCheckURL
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case engine, buildMode, buildServerID, targetServerID, remotePath, healthCheckURL, notes, sourcePath, skills, tagFormat
    }

    /// 旧文件没有 `skills`。缺字段不能算解析失败：整个加密库会被当成坏文件改名。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        engine = try container.decode(AgentEngine.self, forKey: .engine)
        buildMode = try container.decode(BuildMode.self, forKey: .buildMode)
        buildServerID = try container.decodeIfPresent(UUID.self, forKey: .buildServerID)
        targetServerID = try container.decodeIfPresent(UUID.self, forKey: .targetServerID)
        remotePath = try container.decode(String.self, forKey: .remotePath)
        healthCheckURL = try container.decode(String.self, forKey: .healthCheckURL)
        notes = try container.decode(String.self, forKey: .notes)
        sourcePath = try container.decodeIfPresent(String.self, forKey: .sourcePath)
        skills = try container.decodeIfPresent([String].self, forKey: .skills) ?? []
        tagFormat = try container.decodeIfPresent(String.self, forKey: .tagFormat) ?? ""
    }
}

/// 发布前的一项检查。
public struct ReadinessItem: Equatable, Sendable {
    public var title: String
    /// nil = 通过；否则告诉用户下一步做什么。
    public var problem: String?
    /// 打包就需要，还是到部署才需要。
    public var requiredForBuild: Bool

    public init(title: String, problem: String? = nil, requiredForBuild: Bool = false) {
        self.title = title
        self.problem = problem
        self.requiredForBuild = requiredForBuild
    }

    public var passed: Bool { problem == nil }
}
