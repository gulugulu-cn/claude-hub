import Darwin
import Foundation

/// 发布的阶段。每个阶段一个独立 CLI 进程，权限互不继承。
public enum PublishPhase: String, Sendable, CaseIterable {
    case plan, build, deploy
}

/// 一次发布在磁盘上的位置，以及它每个阶段的沙盒。
///
/// 根路径刻意短且无空格：放在 `Application Support` 下，agent 套接字路径
/// 实测 113 字节，超过 `sun_path` 上限；空格还会破坏 `PATH` 和 Makefile。
public struct SandboxRun: Sendable {
    public static let maxSocketPathLength = 103

    public let id: String
    public let root: String
    public let homeDirectory: String
    public let runtimeDirectories: [String]
    /// 项目声明的工具链根目录（如 `~/.nvm/versions/node/v23.6.1`），只读放行，
    /// `<根>/bin` 进 PATH。真实 HOME 默认读不到，用 nvm 这类工具的项目必须声明。
    /// `/usr/local/bin/node` 常是指向 HOME 的软链，表现为 `npm: command not found`。
    public let toolchainDirectories: [String]

    public var control: String { root + "/control" }
    public var home: String { root + "/home" }
    public var tmp: String { root + "/tmp" }
    public var workspace: String { root + "/workspace" }
    public var out: String { root + "/out" }
    public var input: String { root + "/input" }
    public var binDirectory: String { control + "/bin" }
    public var profilePath: String { control + "/profile.sb" }

    public init(
        id: String = SandboxRun.makeID(),
        baseDirectory: String? = nil,
        homeDirectory: String = NSHomeDirectory(),
        runtimeDirectories: [String] = [],
        toolchainDirectories: [String] = []
    ) {
        self.id = id
        let base = baseDirectory ?? homeDirectory + "/.vibe-foreman/p"
        self.root = base + "/" + id
        self.homeDirectory = homeDirectory
        self.runtimeDirectories = runtimeDirectories
        self.toolchainDirectories = toolchainDirectories
    }

    public static func makeID() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
    }

    /// 建好不随阶段变化的目录。权限 0700：运行目录里有 agent 套接字。
    public func create() throws {
        for path in [root, control, binDirectory, workspace, out, input] {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    /// 为阶段准备环境：重建 HOME 和 tmp，写规则文件。
    ///
    /// **HOME 和 tmp 每阶段重建**，否则打包阶段（跑着不可信的 npm postinstall）
    /// 能在里面种 `.zshenv`、`.gitconfig`，等到部署阶段拿着 SSH 权限时生效。
    public func prepare(
        phase: PublishPhase,
        unixSockets: [String] = [],
        protectedFiles: [String] = []
    ) throws {
        let manager = FileManager.default
        for path in [home, tmp] {
            if manager.fileExists(atPath: path) { try manager.removeItem(atPath: path) }
            try manager.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let profile = SandboxProfile.render(policy(
            for: phase, unixSockets: unixSockets, protectedFiles: protectedFiles
        ))
        try profile.write(toFile: profilePath, atomically: true, encoding: .utf8)
    }

    public func policy(
        for phase: PublishPhase,
        unixSockets: [String] = [],
        protectedFiles: [String] = []
    ) -> SandboxPolicy {
        var writable = [home, tmp]
        var readable = [control, input] + runtimeDirectories + toolchainDirectories
        switch phase {
        case .build:
            writable += [workspace, out]
        case .plan, .deploy:
            // 计划阶段的只读全靠这里：Codex 内层是 danger-full-access。
            readable += [workspace]
        }
        return SandboxPolicy(
            readWrite: writable,
            readOnly: readable,
            unixSockets: unixSockets,
            protectedFiles: protectedFiles,
            homeDirectory: homeDirectory,
            darwinUserDirs: Self.darwinUserDirectories()
        )
    }

    /// 沙盒里跑一条命令的规格。环境是白名单，不继承 App 的任何变量。
    public func spec(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        currentDirectory: String? = nil,
        timeout: TimeInterval? = nil
    ) -> StreamingProcess.Spec {
        StreamingProcess.Spec(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-f", profilePath, executable] + arguments,
            environment: baseEnvironment().merging(extraEnvironment) { _, new in new },
            currentDirectory: currentDirectory ?? workspace,
            timeout: timeout
        )
    }

    /// 基础环境。**绝不能改成写进 App 自己的环境**：现有 5 个 `claude -p`
    /// 调用方继承 App 环境，设了 `ANTHROPIC_API_KEY` 它们会静默改走 API 计费。
    public func baseEnvironment() -> [String: String] {
        [
            "HOME": home,
            "TMPDIR": tmp + "/",
            "PATH": ([binDirectory] + toolchainDirectories.map { $0 + "/bin" } + [
                "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
            ]).joined(separator: ":"),
            "LANG": "en_US.UTF-8",
            "GIT_CONFIG_NOSYSTEM": "1",
            // Xcode 的 gitconfig 带 osxkeychain，这里显式清空。
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "credential.helper",
            "GIT_CONFIG_VALUE_0": "",
        ]
    }

    /// 删除整个运行目录。
    public func remove() throws {
        if FileManager.default.fileExists(atPath: root) {
            try FileManager.default.removeItem(atPath: root)
        }
    }

    /// `confstr` 取 Darwin 用户临时和缓存目录。返回 realpath：
    /// Seatbelt 按真实路径匹配，而这里返回的 `/var/folders` 其实是 `/private/var/folders`。
    static func darwinUserDirectories() -> [String] {
        [_CS_DARWIN_USER_TEMP_DIR, _CS_DARWIN_USER_CACHE_DIR].compactMap { name in
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(name, &buffer, buffer.count) > 0 else { return nil }
            guard let resolved = realpath(buffer, nil) else { return nil }
            defer { free(resolved) }
            let path = String(cString: resolved)
            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }
    }
}
