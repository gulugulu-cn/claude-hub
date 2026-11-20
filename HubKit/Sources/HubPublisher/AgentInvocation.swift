import Foundation

/// 一次沙盒内 CLI 调用的全部参数。
public struct AgentInvocation: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    /// 要钉死的文件，传给 `SandboxRun.prepare`。
    public var protectedFiles: [String]
    /// `prepare` 之后要写进 HOME 的配置文件（路径 → 内容）。
    public var configFiles: [String: String]
}

extension AgentInvocation {

    /// Claude 的调用。
    ///
    /// - `--bare`：跳过 hooks、钥匙串、CLAUDE.md 自动发现，认证只认 API Key。
    /// - `--setting-sources ''`：`--bare` **不跳过**项目的 `.claude/settings.json`
    ///   （实测它还在打印 `Ignoring 16 permissions.allow entries`），
    ///   仓库里的 `env`、`apiKeyHelper` 不能被读到。
    /// - `--tools`：`--allowed-tools` 只授权不限制，真正限定工具集的是这个。
    ///   两个都要给：无人值守时没授权的工具会被直接拒绝。
    public static func claude(
        binary: String,
        run: SandboxRun,
        phase: PublishPhase,
        prompt: String,
        apiKey: String?,
        model: String? = nil
    ) -> AgentInvocation {
        let tools = toolList(for: phase).joined(separator: ",")
        var arguments = [
            "--bare",
            "--setting-sources", "",
            "--strict-mcp-config",
            "--no-session-persistence",
            "--print",
            "--verbose",
            "--output-format", "stream-json",
            "--tools", tools,
            "--allowed-tools", tools,
        ]
        if phase == .plan { arguments.append("--restricted") }
        if let model { arguments += ["--model", model] }
        arguments += ["--", prompt]

        var environment = [
            "CLAUDE_CONFIG_DIR": run.home + "/.claude",
            // 它不看 TMPDIR，默认在 `/tmp/claude-<uid>` 建目录。那是宿主机上所有
            // 会话共用的目录，沙盒不放行，CLI 会报 EEXIST 直接退出，走不到认证。
            "CLAUDE_CODE_TMPDIR": run.tmp,
            // 不让 CLI 把 Key 传给它起的 Bash。
            "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        ]
        if let apiKey { environment["ANTHROPIC_API_KEY"] = apiKey }

        return AgentInvocation(
            executable: binary,
            arguments: arguments,
            environment: environment,
            protectedFiles: [],
            configFiles: [:]
        )
    }

    /// Codex 的调用。
    ///
    /// 内层必须是 `danger-full-access`：外面已经有 Seatbelt，再嵌套一层实测报
    /// `sandbox_apply: Operation not permitted`。所以计划阶段的只读**完全靠外层规则**，
    /// 这里什么也限制不了。
    public static func codex(
        binary: String,
        run: SandboxRun,
        prompt: String,
        apiKey: String?,
        model: String? = nil
    ) -> AgentInvocation {
        let codexHome = run.home + "/.codex"
        let config = codexHome + "/config.toml"

        var arguments = [
            "exec",
            "--json",
            "--ephemeral",
            "--skip-git-repo-check",
            "-s", "danger-full-access",
            "-C", run.workspace,
        ]
        if let model { arguments += ["-m", model] }
        arguments += ["--", prompt]

        var environment = ["CODEX_HOME": codexHome]
        if let apiKey { environment["CODEX_API_KEY"] = apiKey }

        return AgentInvocation(
            executable: binary,
            arguments: arguments,
            environment: environment,
            // CODEX_HOME 必须可写，但 config.toml 能改 base_url，单独钉死。
            protectedFiles: [config],
            configFiles: [config: codexConfig(path: run.baseEnvironment()["PATH"] ?? "")]
        )
    }

    /// `project_root_markers = []` 让它不去找仓库里的 `AGENTS.md`；
    /// `inherit = "none"` 让它起的 shell 拿不到 Key。
    /// PATH 要和沙盒的一致，否则声明的工具链（nvm 的 node）在它的 shell 里找不到。
    static func codexConfig(path: String) -> String {
        // TOML 基本字符串：反斜杠和引号要转义，路径来自本机目录名。
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        approval_policy = "never"
        check_for_update_on_startup = false
        project_root_markers = []
        cli_auth_credentials_store = "file"

        [history]
        persistence = "none"

        [analytics]
        enabled = false

        [feedback]
        enabled = false

        [shell_environment_policy]
        inherit = "none"
        set = { PATH = "\(escaped)" }

        """
    }

    /// 按阶段给工具。计划阶段不能跑命令。
    static func toolList(for phase: PublishPhase) -> [String] {
        switch phase {
        case .plan: return ["Read", "Grep", "Glob"]
        case .build, .deploy: return ["Bash", "Read", "Edit", "Write", "Grep", "Glob"]
        }
    }

    /// 写配置文件。在 `SandboxRun.prepare` 之后调（它会重建 HOME）。
    public func writeConfigFiles() throws {
        for (path, content) in configFiles {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

extension SandboxRun {
    /// 把一次调用组装成可跑的规格。
    public func spec(
        for invocation: AgentInvocation,
        timeout: TimeInterval? = nil
    ) -> StreamingProcess.Spec {
        spec(
            executable: invocation.executable,
            arguments: invocation.arguments,
            extraEnvironment: invocation.environment,
            timeout: timeout
        )
    }
}
