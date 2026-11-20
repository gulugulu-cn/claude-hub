import Foundation

/// 一个发布阶段能碰什么。App 据此生成 Seatbelt 规则，AI 改不到它。
public struct SandboxPolicy: Sendable, Equatable {
    /// 可读可写的目录（HOME、tmp、打包阶段的 workspace）。
    public var readWrite: [String]
    /// 只读目录（control、input、部署阶段的 workspace、CLI 运行时、工具链）。
    public var readOnly: [String]
    /// 允许连接的 Unix 套接字，按字面路径。
    public var unixSockets: [String]
    /// 在可写目录里被单独钉死的文件。
    ///
    /// Codex 要求 `CODEX_HOME` 可写（只读时报 `failed to initialize in-process
    /// app-server client`），但里面的 `config.toml` 能改 `base_url`，不能让 AI 动。
    public var protectedFiles: [String]
    /// 只暴露元数据的路径（把上面这些路径的祖先目录补进来）。
    public var homeDirectory: String
    /// `confstr` 取到的 Darwin 用户临时/缓存目录。
    /// `xcrun`、`swift` 不看 `TMPDIR`，只认这两个，不放行就写不了 `xcrun_db`。
    public var darwinUserDirs: [String]

    public init(
        readWrite: [String],
        readOnly: [String],
        unixSockets: [String] = [],
        protectedFiles: [String] = [],
        homeDirectory: String,
        darwinUserDirs: [String] = []
    ) {
        self.readWrite = readWrite
        self.readOnly = readOnly
        self.unixSockets = unixSockets
        self.protectedFiles = protectedFiles
        self.homeDirectory = homeDirectory
        self.darwinUserDirs = darwinUserDirs
    }
}

/// 把 `SandboxPolicy` 翻译成 `sandbox-exec` 能吃的规则文本。
public enum SandboxProfile {

    /// 系统级只读路径。**不放行整个 `/Library`**：里面的 Application Support
    /// 可能有机器级配置，而「不冒用宿主机配置」是这个沙盒存在的理由。
    static let systemReadPaths = [
        "/System", "/usr", "/bin", "/sbin", "/opt/homebrew",
        "/Applications/Xcode.app", "/Library/Developer",
        "/Library/Apple", "/Library/Keychains/System.keychain",
        "/Library/Preferences", "/private/etc", "/private/var/db/timezone",
        "/private/var/db/dyld", "/private/var/select",
    ]

    /// 放行的 mach 服务。这个清单是实测出来的，每一条删了都有东西坏：
    ///
    /// - `SecurityServer`、`trustd.agent`：**禁了 Codex 的 TLS 直接失败**。
    ///   钥匙串内容靠文件规则挡（读不到 `login.keychain`），不靠禁这两个服务。
    /// - `dnssd`、`opendirectoryd.libinfo`：域名解析和 `getpwuid`。
    ///
    /// `securityd.xpc` 刻意不在列：禁掉它实测不影响 TLS。
    static let machServices = [
        "com.apple.dnssd.service",
        "com.apple.system.opendirectoryd.libinfo",
        "com.apple.system.opendirectoryd.membership",
        "com.apple.trustd",
        "com.apple.trustd.agent",
        "com.apple.SecurityServer",
        "com.apple.SystemConfiguration.configd",
        "com.apple.system.notification_center",
        "com.apple.system.logger",
        "com.apple.logd",
        "com.apple.diagnosticd",
    ]

    /// 生成规则。
    ///
    /// **基线必须是 `deny default`，不能是 `allow default` 加禁读。**
    /// 实测后者挡不住 Unix 套接字：禁读 `$HOME` 之后 tmux、`docker.sock`、
    /// `hub.sock`、宿主 ssh-agent、LaunchServices 全都还连得上，
    /// 而 `tmux new-window` 能在沙盒外执行任意命令 —— 等于没有沙盒。
    public static func render(_ policy: SandboxPolicy) -> String {
        var lines = [
            "(version 1)",
            "(deny default)",
            "(import \"system.sb\")",
            "(allow process-fork)",
            "(allow process-exec)",
            "(allow signal (target same-sandbox))",
            "(allow sysctl-read)",
            "(allow ipc-posix-shm)",
            "(allow ipc-posix-sem)",
            "(allow pseudo-tty)",
            "(allow file-ioctl)",
            // 回环要禁：本机服务（数据库、调试端口）不该被沙盒里的 AI 碰到。
            // Seatbelt 规则后者覆盖前者，所以 deny 必须写在 allow 后面。
            "(allow network-outbound (remote tcp \"*:*\"))",
            "(deny network-outbound (remote ip \"localhost:*\"))",
            "(allow network-outbound (literal \"/private/var/run/mDNSResponder\"))",
            "(allow system-socket)",
            "(allow file-read-metadata (literal \"/\") (literal \"/etc\") (literal \"/tmp\") (literal \"/var\"))",
            "(allow file-read* (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/random\") (literal \"/dev/urandom\") (literal \"/dev/tty\") (literal \"/dev/ptmx\") (literal \"/dev/dtracehelper\") (regex #\"^/dev/ttys[0-9]+$\"))",
            "(allow file-write* (literal \"/dev/null\") (literal \"/dev/tty\") (literal \"/dev/ptmx\") (literal \"/dev/dtracehelper\") (regex #\"^/dev/ttys[0-9]+$\"))",
        ]

        for service in machServices {
            lines.append("(allow mach-lookup (global-name \(quote(service))))")
        }
        for path in systemReadPaths {
            lines.append("(allow file-read* (subpath \(quote(path))))")
        }

        let allowed = systemReadPaths + policy.readWrite + policy.readOnly + policy.darwinUserDirs
        for path in ancestors(of: allowed + policy.unixSockets + [policy.homeDirectory]) {
            // node 的 `realpathSync` 会逐级 lstat，少一级祖先就报 EPERM、
            // `npm -v` 直接崩。`xcrun` 同理：缺 `/Applications` 这一级，
            // 连 `/usr/bin/python3` 这种 xcrun 垫片都起不来。
            // 只给元数据，不给列目录和读内容。
            lines.append("(allow file-read-metadata (literal \(quote(path))))")
        }
        for path in policy.readOnly {
            lines.append("(allow file-read* (subpath \(quote(path))))")
        }
        for path in policy.readWrite + policy.darwinUserDirs {
            lines.append("(allow file-read* file-write* (subpath \(quote(path))))")
        }
        for path in policy.unixSockets {
            lines.append("(allow file-read* file-write* (literal \(quote(path))))")
            lines.append("(allow network-outbound (literal \(quote(path))))")
        }
        // 放在最后：Seatbelt 里后写的规则优先，写在前面会被上面的目录放行盖掉。
        for path in policy.protectedFiles {
            lines.append("(deny file-write* (literal \(quote(path))))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 路径的全部上级目录，去重且顺序稳定。
    static func ancestors(of paths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in paths {
            var current = (path as NSString).deletingLastPathComponent
            while current != "/", !current.isEmpty {
                if seen.insert(current).inserted { result.append(current) }
                current = (current as NSString).deletingLastPathComponent
            }
            if seen.insert(path).inserted { result.append(path) }
        }
        return result
    }

    /// SBPL 字符串转义。路径来自用户配置（工具链目录），
    /// 不转义的话一个引号就能闭合字符串、往规则里注入 `(allow default)`。
    static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
