import XCTest
@testable import HubPublisher

/// 规则文本本身的边界。真实行为在 `SandboxIsolationTests` 里实跑。
final class SandboxProfileTests: XCTestCase {

    private func policy(
        readOnly: [String] = [],
        protectedFiles: [String] = []
    ) -> SandboxPolicy {
        SandboxPolicy(
            readWrite: ["/Users/u/.vibe-foreman/p/x/home"],
            readOnly: readOnly,
            protectedFiles: protectedFiles,
            homeDirectory: "/Users/u"
        )
    }

    /// **基线必须是 deny default。**
    ///
    /// allow default 加禁读实测挡不住 Unix 套接字，`tmux new-window`
    /// 能在沙盒外跑任意命令。这条一旦被「修兼容性」的改动放宽，不会有任何报错。
    func testBaselineDeniesByDefault() {
        let text = SandboxProfile.render(policy())
        XCTAssertTrue(text.contains("(deny default)"))
        XCTAssertFalse(text.contains("(allow default)"))
    }

    /// **路径不转义就能注入规则。** 工具链目录来自用户配置，
    /// 一个引号就能闭合字符串、接一句 `(allow default)`。
    func testQuotesInPathsCannotInjectRules() {
        let hostile = "/tmp/a\")(allow default)(\""
        let text = SandboxProfile.render(policy(readOnly: [hostile]))
        XCTAssertTrue(text.contains(#"/tmp/a\")(allow default)(\""#))
        XCTAssertFalse(text.contains(#"/tmp/a")(allow default)("#))
    }

    /// **钉死的文件必须写在目录放行之后。**
    ///
    /// Seatbelt 后写的规则优先。顺序反了，`config.toml` 就能被改掉 `base_url`。
    func testProtectedFilesComeAfterDirectoryAllows() throws {
        let file = "/Users/u/.vibe-foreman/p/x/home/.codex/config.toml"
        let text = SandboxProfile.render(policy(protectedFiles: [file]))
        let allow = try XCTUnwrap(text.range(of: "(allow file-read* file-write* (subpath"))
        let deny = try XCTUnwrap(text.range(of: "(deny file-write* (literal \"\(file)\"))"))
        XCTAssertLessThan(allow.lowerBound, deny.lowerBound)
    }

    /// **祖先目录缺一级，node 就崩。** `realpathSync` 逐级 lstat，缺一级报 EPERM。
    func testAncestorsCoverEveryLevelWithoutRoot() {
        XCTAssertEqual(
            SandboxProfile.ancestors(of: ["/a/b/c"]),
            ["/a/b", "/a", "/a/b/c"]
        )
    }

    /// 真实 HOME 只能有元数据，不能进读取放行。
    func testRealHomeIsNotReadable() {
        let text = SandboxProfile.render(policy())
        XCTAssertFalse(text.contains("(allow file-read* (subpath \"/Users/u\"))"))
        XCTAssertTrue(text.contains("(allow file-read-metadata (literal \"/Users/u\"))"))
    }

    /// **阶段权限：计划和部署阶段 workspace 只读。**
    func testWorkspaceWritableOnlyDuringBuild() {
        let run = SandboxRun(id: "t", baseDirectory: "/b", homeDirectory: "/Users/u")
        XCTAssertTrue(run.policy(for: .build).readWrite.contains(run.workspace))
        for phase in [PublishPhase.plan, .deploy] {
            XCTAssertFalse(run.policy(for: phase).readWrite.contains(run.workspace))
            XCTAssertTrue(run.policy(for: phase).readOnly.contains(run.workspace))
        }
    }

    /// **control 永远不可写。** 打包阶段跑着 npm postinstall，
    /// 能写 control 就能替换 `bin/ssh`，部署阶段的审计和确认全部失效。
    func testControlIsNeverWritable() {
        let run = SandboxRun(id: "t", baseDirectory: "/b", homeDirectory: "/Users/u")
        for phase in PublishPhase.allCases {
            XCTAssertFalse(run.policy(for: phase).readWrite.contains(run.control))
        }
    }

    /// 基础环境不能带任何 API Key，也不能带 App 的环境。
    func testBaseEnvironmentIsAnAllowlist() {
        let run = SandboxRun(id: "t", baseDirectory: "/b", homeDirectory: "/Users/u")
        let env = run.baseEnvironment()
        XCTAssertEqual(env["HOME"], "/b/t/home")
        XCTAssertNil(env["ANTHROPIC_API_KEY"])
        XCTAssertNil(env["SSH_AUTH_SOCK"])
        XCTAssertNil(env["USER"])
    }
}
