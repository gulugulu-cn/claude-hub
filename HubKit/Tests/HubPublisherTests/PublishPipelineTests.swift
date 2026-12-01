import CryptoKit
import HubProjects
import XCTest
@testable import HubPublisher

/// 测试里用的临时 git 仓库。
struct GitFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hub-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    @discardableResult
    func git(_ directory: String, _ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " "))",
            ])
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(_ text: String, to file: String, in directory: String) throws {
        try text.write(toFile: directory + "/" + file, atomically: true, encoding: .utf8)
    }

    /// 一个有远程、有一次提交的仓库，返回工作目录。
    func makeRepository(_ name: String = "app") throws -> String {
        let remote = path(name + "-remote.git")
        let work = path(name)
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try git(remote, "init", "--bare", "-b", "main")
        try git(root.path, "clone", remote, work)
        try write("hello\n", to: "hello.txt", in: work)
        try git(work, "add", ".")
        try git(work, "commit", "-m", "first")
        try git(work, "push", "-u", "origin", "HEAD:main")
        try git(work, "remote", "set-head", "origin", "main")
        return work
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class PublishSourceTests: XCTestCase {

    private var fixture: GitFixture!

    override func setUpWithError() throws { fixture = try GitFixture() }
    override func tearDown() { fixture.remove() }

    /// 沙盒里没有 .git，「这次改没改前端」只能靠 App 在外面算好告诉 AI。
    func testChangesSincePreviousTag() throws {
        let work = try fixture.makeRepository()
        try fixture.git(work, "tag", "-a", "v1", "-m", "v1")
        for dir in ["server", "web/src"] {
            try FileManager.default.createDirectory(atPath: work + "/" + dir, withIntermediateDirectories: true)
        }
        try fixture.write("a", to: "server/a.go", in: work)
        try fixture.write("b", to: "server/b.go", in: work)
        try fixture.write("c", to: "web/src/c.vue", in: work)
        try fixture.git(work, "add", ".")
        try fixture.git(work, "commit", "-m", "two")
        // 本次提交自己带着标签，比的应该是再往前那个 v1。
        try fixture.git(work, "tag", "-a", "v2", "-m", "v2")
        let commit = try fixture.git(work, "rev-parse", "HEAD")

        let changes = try XCTUnwrap(SourceExporter.changes(repository: work, commit: commit))
        XCTAssertEqual(changes.previousTag, "v1")
        XCTAssertEqual(changes.files.sorted(), ["server/a.go", "server/b.go", "web/src/c.vue"])
        XCTAssertEqual(changes.byTopDirectory.map(\.0), ["server", "web"])
        XCTAssertTrue(changes.promptText.contains("server 2 个、web 1 个"))

        let clipped = ChangeSummary(previousTag: "v1", files: changes.files, limit: 1)
        XCTAssertTrue(clipped.promptText.contains("另有 2 个文件没列出"))
    }

    func testNoChangesWithoutEarlierTag() throws {
        let work = try fixture.makeRepository()
        let commit = try fixture.git(work, "rev-parse", "HEAD")
        XCTAssertNil(SourceExporter.changes(repository: work, commit: commit))
        XCTAssertNil(SourceExporter.changes(repository: work, commit: "--help"))
    }

    /// **worktree 要并到主仓库下面**，不然列表里同一个项目占好几行，配置也要配好几遍。
    func testWorktreesAreGroupedUnderMainRepository() throws {
        let main = try fixture.makeRepository()
        let worktree = fixture.path("app-wt-feature")
        try fixture.git(main, "worktree", "add", "-b", "feature", worktree)
        let other = try fixture.makeRepository("other")
        let plain = fixture.path("not-git")
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)

        let repos = RepoGrouping.group([
            Project(name: "app-wt-feature", path: worktree),
            Project(name: "other", path: other),
            Project(name: "app", path: main),
            Project(name: "not-git", path: plain),
        ])
        XCTAssertEqual(repos.map(\.name), ["app", "not-git", "other"])
        let app = try XCTUnwrap(repos.first)
        XCTAssertEqual(app.id, main)
        XCTAssertEqual(app.checkouts.map(\.project.name), ["app", "app-wt-feature"])
        XCTAssertEqual(app.checkouts.map(\.isMain), [true, false])
    }

    /// 只登记了 worktree、没登记主目录，也要认得出是同一个仓库。
    func testWorktreesWithoutRegisteredMainStillGroup() throws {
        let main = try fixture.makeRepository()
        let first = fixture.path("wt-a")
        let second = fixture.path("wt-b")
        try fixture.git(main, "worktree", "add", "-b", "a", first)
        try fixture.git(main, "worktree", "add", "-b", "b", second)
        let repos = RepoGrouping.group([Project(name: "wt-b", path: second), Project(name: "wt-a", path: first)])
        XCTAssertEqual(repos.count, 1)
        XCTAssertEqual(repos.first?.name, "app")
        XCTAssertEqual(
            repos.first.map { URL(fileURLWithPath: $0.id).resolvingSymlinksInPath().path },
            URL(fileURLWithPath: main).resolvingSymlinksInPath().path
        )
    }

    func testSnapshotDescribesBranchOnlineDifferenceAndVersion() throws {
        let main = try fixture.makeRepository()
        try fixture.git(main, "tag", "v1.2.0")
        let worktree = fixture.path("wt")
        try fixture.git(main, "worktree", "add", "-b", "feature/x", worktree)
        try fixture.write(#"{"name": "app", "version": "1.3.0-beta"}"#, to: "package.json", in: worktree)
        try fixture.git(worktree, "add", ".")
        try fixture.git(worktree, "commit", "-m", "add package")
        try fixture.write("dirty\n", to: "scratch.txt", in: worktree)

        let snapshot = try XCTUnwrap(GitSnapshot.collect(at: worktree))
        XCTAssertEqual(snapshot.branch, "feature/x")
        XCTAssertEqual(snapshot.subject, "add package")
        XCTAssertEqual(snapshot.changeCount, 1)
        XCTAssertNil(snapshot.upstream)
        XCTAssertEqual(snapshot.onlineBranch, "origin/main")
        XCTAssertEqual(snapshot.aheadOfOnline, 1)
        XCTAssertEqual(snapshot.behindOnline, 0)
        XCTAssertEqual(snapshot.tag, "v1.2.0")
        XCTAssertEqual(snapshot.commitsSinceTag, 1)
        XCTAssertEqual(snapshot.fileVersion, .init(file: "package.json", version: "1.3.0-beta"))
        XCTAssertEqual(snapshot.commit, try fixture.git(worktree, "rev-parse", "HEAD"))
        XCTAssertTrue(snapshot.onlineSummary.contains("多 1 个提交"))

        // 主目录：和线上一致，标签就在当前提交上。
        let mainSnapshot = try XCTUnwrap(GitSnapshot.collect(at: main))
        XCTAssertEqual(mainSnapshot.onlineSummary, "和 origin/main 一致")
        XCTAssertEqual(mainSnapshot.versionSummary, "标签 v1.2.0")
        XCTAssertEqual(mainSnapshot.pushSummary, "和 origin/main 一致")
    }

    func testSnapshotIsNilOutsideGit() throws {
        XCTAssertNil(GitSnapshot.collect(at: fixture.root.path))
    }

    func testParsers() {
        // 标签名里有连字符也要拆对。
        XCTAssertEqual(GitSnapshot.parseDescribe("hj_v2.88.3-12-gabc1234\n")?.tag, "hj_v2.88.3")
        XCTAssertEqual(GitSnapshot.parseDescribe("release-2024-01-0-g1234567")?.tag, "release-2024-01")
        XCTAssertEqual(GitSnapshot.parseDescribe("release-2024-01-0-g1234567")?.distance, 0)
        XCTAssertNil(GitSnapshot.parseDescribe("fatal: No names found"))
        // 顺序是（落后，领先），反了的话「已合并」和「没合并」就说反了。
        XCTAssertEqual(GitSnapshot.parseLeftRight("1215\t0\n")?.behind, 1215)
        XCTAssertEqual(GitSnapshot.parseLeftRight("1215\t0\n")?.ahead, 0)
        let status = GitSnapshot.parseStatus("# branch.oid abc\n# branch.head (detached)\n1 .M N... a\n? b\n")
        XCTAssertNil(status?.branch)
        XCTAssertEqual(status?.changeCount, 2)
    }
}

final class PublishPlanTests: XCTestCase {

    func testExtractsPlanFromChattyAnswer() {
        let text = """
        我看完了。
        ```json
        {"summary": "Go 服务", "build": [{"title": "编译", "command": "go build"}], "artifacts": ["app"]}
        ```
        以上。
        """
        let plan = PublishPlan.extract(from: text)
        XCTAssertEqual(plan?.summary, "Go 服务")
        XCTAssertEqual(plan?.build, [.init(title: "编译", command: "go build")])
        XCTAssertEqual(plan?.canBuild, true)
    }

    func testExtractsBarePlanAndRejectsNonPlans() {
        XCTAssertEqual(PublishPlan.extract(from: #"{"summary": "x", "blockers": ["要 Docker"]}"#)?.canBuild, false)
        XCTAssertNil(PublishPlan.extract(from: "没有 JSON"))
        XCTAssertNil(PublishPlan.extract(from: "{}"))
    }

    func testBuildReport() {
        XCTAssertEqual(PublishPlan.extractBuildReport(from: "```json\n{\"status\": \"failed\", \"notes\": \"npm 报错\"}\n```")?.succeeded, false)
        XCTAssertEqual(PublishPlan.extractBuildReport(from: #"{"status": "success"}"#)?.succeeded, true)
        XCTAssertNil(PublishPlan.extractBuildReport(from: "done"))
    }
}

final class AgentStreamDecoderTests: XCTestCase {

    func testClaudeEventsAcrossSplitChunks() {
        var decoder = AgentStreamDecoder(engine: .claude)
        let lines = [
            #"{"type":"system","subtype":"init"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"先装依赖"},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"npm ci"}}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"added 3 packages"}]}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/w/package.json"}}]}}"#,
            // 读文件的结果是整份文件，不能进日志。
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"{ \"name\": \"x\" } …几千行…"}]}}"#,
            #"{"type":"result","subtype":"success","is_error":false,"result":"好了","total_cost_usd":0.12}"#,
        ].joined(separator: "\n") + "\n"
        let data = Data(lines.utf8)
        // 故意从一行中间切开。
        var events = decoder.feed(data.prefix(70))
        events += decoder.feed(data.dropFirst(70))
        XCTAssertEqual(events, [
            .message("先装依赖"), .command("npm ci"), .output("added 3 packages"),
            .tool("Read /w/package.json"), .finished(text: "好了", isError: false, costUSD: 0.12),
        ])
    }

    func testCodexEvents() {
        var decoder = AgentStreamDecoder(engine: .codex)
        let lines = [
            #"{"type":"thread.started","thread_id":"t"}"#,
            #"{"type":"item.started","item":{"id":"1","type":"command_execution","command":"go build","status":"in_progress"}}"#,
            #"{"type":"item.completed","item":{"id":"1","type":"command_execution","command":"go build","aggregated_output":"boom","exit_code":2}}"#,
            #"{"type":"item.completed","item":{"id":"2","type":"agent_message","text":"结论"}}"#,
            #"{"type":"turn.completed","usage":{}}"#,
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(decoder.feed(Data(lines.utf8)), [
            .command("go build"), .output("boom\n（退出码 2）"), .message("结论"),
            .finished(text: "结论", isError: false, costUSD: nil),
        ])
    }

    func testNonJSONLinesAreKeptAndLongOutputIsClipped() {
        var decoder = AgentStreamDecoder(engine: .claude)
        XCTAssertEqual(decoder.feed(Data("warning: something\n".utf8)), [.output("warning: something")])
        let clipped = AgentStreamDecoder.clip(String(repeating: "a", count: 10_000) + "END")
        XCTAssertLessThan(clipped.count, 5000)
        XCTAssertTrue(clipped.hasSuffix("END"), "错误通常在最后，尾巴不能丢")
    }
}

final class ToolchainDetectorTests: XCTestCase {

    /// Go 装在 PATH 之外的标准位置时要认出来，不然沙盒里找不到 `go`。
    func testGoIsDetectedOutsideDefaultPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hub-go-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        XCTAssertNil(ToolchainDetector.go(roots: [root.path]))
        try "#!/bin/sh\n".write(to: root.appendingPathComponent("bin/go"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("bin/go").path)
        try "go1.25.6\ntime 2026-01-01\n".write(to: root.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        let found = try XCTUnwrap(ToolchainDetector.go(roots: ["/nope", root.path]))
        XCTAssertEqual(found.name, "go 1.25.6")
        XCTAssertEqual(found.root, root.path)
    }

    func testPicksRequestedSeriesFromInstalled() {
        let installed = ["v16.20.2", "v18.18.0", "v22.3.0", "v22.23.2"]
        XCTAssertEqual(ToolchainDetector.pick("22", from: installed), "v22.23.2")
        XCTAssertEqual(ToolchainDetector.pick("v18.18", from: installed), "v18.18.0")
        XCTAssertEqual(ToolchainDetector.pick("18.18.0", from: installed), "v18.18.0")
        XCTAssertNil(ToolchainDetector.pick("2", from: installed), "2 不是 22")
        XCTAssertNil(ToolchainDetector.pick("lts/hydrogen", from: installed))
        XCTAssertNil(ToolchainDetector.pick("20", from: installed))
    }

    func testNvmrcWinsOverDefaultAndNewest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hub-nvm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for version in ["v9.1.0", "v10.2.0", "v18.1.0"] {
            let bin = home.appendingPathComponent(".nvm/versions/node/\(version)/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try "#!/bin/sh\n".write(to: bin.appendingPathComponent("node"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("node").path)
        }
        let project = home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        // 按数字比，不按字符串比：字符串里 v9 比 v18 大。
        XCTAssertEqual(ToolchainDetector.nvmNode(sourceDirectory: project.path, homeDirectory: home.path)?.name, "node v18.1.0")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".nvm/alias"), withIntermediateDirectories: true)
        try "10\n".write(to: home.appendingPathComponent(".nvm/alias/default"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ToolchainDetector.nvmNode(sourceDirectory: project.path, homeDirectory: home.path)?.name, "node v10.2.0")
        try "9\n".write(to: project.appendingPathComponent(".nvmrc"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ToolchainDetector.nvmNode(sourceDirectory: project.path, homeDirectory: home.path)?.name, "node v9.1.0")
    }
}

/// 用一个假 CLI 走完整流程：真导出、真沙盒、真进程，只有模型是假的。
@MainActor
final class PublishSessionTests: XCTestCase {

    private var fixture: GitFixture!
    private var repository = ""
    private var fakeDirectory = ""
    private var session: PublishSession!

    private static let script = #"""
    #!/bin/bash
    dir="$(cd "$(dirname "$0")" && pwd)"
    behavior="$(cat "$dir/behavior" 2>/dev/null)"
    mode=build
    for a in "$@"; do [ "$a" = "--restricted" ] && mode=plan; done
    if [ "$behavior" = auth ]; then
      echo '{"type":"result","is_error":true,"result":"Invalid API key","api_error_status":401}'
      sleep 60
      exit 1
    fi
    if [ "$behavior" = hang ]; then
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"thinking"}]}}'
      sleep 300
    fi
    if [ "$mode" = plan ]; then
      if touch "$PWD/intruder" 2>/dev/null; then cat "$dir/plan-writable.jsonl"; else cat "$dir/plan.jsonl"; fi
    else
      echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"b1","name":"Bash","input":{"command":"cp hello.txt ../out/dist/"}}]}}'
      if [ "$behavior" != emptyout ]; then mkdir -p ../out/dist && cp hello.txt ../out/dist/hello.txt; fi
      # 构建输出里出现 401 很常见，不能被当成 Key 被拒绝。
      echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b1","content":"npm ERR! 401 Unauthorized - GET https://registry.example/private"}]}}'
      cat "$dir/build.jsonl"
    fi
    """#

    override func setUpWithError() throws {
        fixture = try GitFixture()
        repository = try fixture.makeRepository()
        fakeDirectory = fixture.path("fake-cli")
        try FileManager.default.createDirectory(atPath: fakeDirectory, withIntermediateDirectories: true)
        try Self.script.write(toFile: fakeDirectory + "/claude", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeDirectory + "/claude")
        let directory = fakeDirectory
        try Self.writeResult("plan.jsonl", text: Self.planAnswer(summary: "示例项目"), in: directory)
        try Self.writeResult("plan-writable.jsonl", text: Self.planAnswer(summary: "WORKSPACE-WRITABLE"), in: directory)
        try Self.writeResult("build.jsonl", text: "```json\n{\"status\": \"success\", \"notes\": \"ok\"}\n```", in: directory)
        session = PublishSession()
    }

    override func tearDown() {
        session.cancel()
        let deadline = Date().addingTimeInterval(10)
        while session.stage.isRunning, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        session.discard()
        fixture.remove()
    }

    nonisolated private static func planAnswer(summary: String, blockers: [String] = []) -> String {
        let plan = PublishPlan(
            summary: summary,
            build: [.init(title: "复制", command: "cp hello.txt ../out/dist/")],
            artifacts: ["dist/hello.txt"], blockers: blockers
        )
        return "```json\n" + String(decoding: try! JSONEncoder().encode(plan), as: UTF8.self) + "\n```"
    }

    private func writeResult(_ file: String, text: String) throws {
        try Self.writeResult(file, text: text, in: fakeDirectory)
    }

    nonisolated private static func writeResult(_ file: String, text: String, in fakeDirectory: String) throws {
        let line = try JSONSerialization.data(withJSONObject: [
            "type": "result", "subtype": "success", "is_error": false, "result": text, "total_cost_usd": 0.01,
        ])
        try (String(decoding: line, as: UTF8.self) + "\n").write(toFile: fakeDirectory + "/" + file, atomically: true, encoding: .utf8)
    }

    private func setBehavior(_ behavior: String) throws {
        try behavior.write(toFile: fakeDirectory + "/behavior", atomically: true, encoding: .utf8)
    }

    private func request() throws -> PublishSession.Request {
        PublishSession.Request(
            projectName: "app", sourcePath: repository,
            snapshot: try XCTUnwrap(GitSnapshot.collect(at: repository)),
            config: ProjectPublishConfig(), targetDescription: "还没选",
            engine: .claude, binary: fakeDirectory + "/claude", runtimeDirectory: fakeDirectory,
            apiKey: "sk-fake-key"
        )
    }

    private func wait(_ what: String, seconds: Double = 30, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), "等待超时：\(what)，当前 \(session.stage)，日志 \(session.log.suffix(4).map(\.text))")
    }

    nonisolated private static func deployablePlan(deploy: [PublishPlan.Step]) -> String {
        let plan = PublishPlan(
            summary: "一键", build: [.init(title: "复制", command: "cp hello.txt ../out/dist/")],
            artifacts: ["dist/hello.txt"], deploy: deploy,
            rollback: [.init(title: "还原", command: "mv bak app")]
        )
        return "```json\n" + String(decoding: try! JSONEncoder().encode(plan), as: UTF8.self) + "\n```"
    }

    private var fakeTarget: DeployTarget {
        DeployTarget(
            server: PublishServer(name: "kr", host: "10.0.0.8", user: "ubuntu", role: .production),
            identity: SSHIdentity(name: "k", publicKey: "ssh-ed25519 AAAA", fingerprint: "f", keyType: "ed25519"),
            secret: SSHIdentitySecret(privateKey: "", passphrase: nil),
            remotePath: "/srv/app", healthCheckURL: ""
        )
    }

    /// 一键发布：计划自检通过就不等人，自己打包、接着上线。这里连不上服务器，停在「没上线，线上没动」。
    func testOneClickRunsThroughWithoutApproval() async throws {
        try writeResult("plan.jsonl", text: Self.deployablePlan(deploy: [
            .init(title: "换文件", command: "mv new app", phase: .switch),
            .init(title: "检查", command: "curl -m 10 localhost", phase: .verify),
        ]))
        struct Unreachable: Error {}
        session.connector = { _ in throw Unreachable() }
        var oneClick = try request()
        oneClick.autoDeployTo = fakeTarget
        session.start(oneClick)
        try await wait("自动打包并尝试上线", seconds: 60) {
            if case .deployFailed = self.session.stage { return true }
            return false
        }
        XCTAssertTrue(session.holds.isEmpty)
        XCTAssertFalse(session.artifacts.isEmpty, "没人点确认也打好了包")
        guard case .deployFailed(let failure) = session.stage else { return }
        XCTAssertEqual(failure.live, .untouched)
    }

    /// 计划要在服务器上编译：自检拦下，停在计划等人看，什么都不执行。
    func testOneClickHoldsSuspiciousPlan() async throws {
        try writeResult("plan.jsonl", text: Self.deployablePlan(deploy: [
            .init(title: "重建", command: "docker compose up -d --build", phase: .switch),
        ]))
        var oneClick = try request()
        oneClick.autoDeployTo = fakeTarget
        session.start(oneClick)
        try await wait("停在计划") { self.session.stage == .awaitingApproval }
        XCTAssertTrue(session.holds.contains { $0.contains("在服务器上编译") }, "\(session.holds)")
        XCTAssertTrue(session.artifacts.isEmpty, "停下来时不能打包")
    }

    func testPlanThenBuildProducesHashedArtifacts() async throws {
        // 没提交的文件不能进发布包。
        try fixture.write("secret\n", to: "uncommitted.txt", in: repository)
        var recorded = try request()
        recorded.recordsDirectory = fixture.path("runs")
        session.start(recorded)
        try await wait("计划") { self.session.stage == .awaitingApproval }
        XCTAssertEqual(session.plan?.summary, "示例项目")
        XCTAssertTrue(session.artifacts.isEmpty, "确认之前不能有任何东西被执行")

        session.approve()
        try await wait("打包") { self.session.stage == .succeeded }
        let expected = SHA256.hash(data: Data("hello\n".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(session.artifacts, [.init(path: "dist/hello.txt", size: 6, sha256: expected)])
        XCTAssertEqual(session.costUSD, 0.02, accuracy: 0.0001)
        XCTAssertTrue(session.log.contains { $0.kind == .command && $0.text.contains("cp hello.txt") })

        let out = try XCTUnwrap(session.outputDirectory)
        let workspace = (out as NSString).deletingLastPathComponent + "/workspace"
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace + "/hello.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace + "/uncommitted.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace + "/.git"), "历史不能带进沙盒")

        // **留痕**：计划、每条命令、结果都要在沙盒外的磁盘上查得到。
        let runs = try FileManager.default.contentsOfDirectory(atPath: fixture.path("runs"))
        let run = fixture.path("runs") + "/" + (try XCTUnwrap(runs.first))
        let record = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: run + "/record.json"))) as? [String: Any]
        )
        XCTAssertEqual(record["stage"] as? String, "succeeded")
        XCTAssertEqual(record["commit"] as? String, try fixture.git(repository, "rev-parse", "HEAD"))
        XCTAssertEqual((record["artifacts"] as? [[String: Any]])?.first?["sha256"] as? String, expected)
        let events = try String(contentsOfFile: run + "/events.log", encoding: .utf8)
        XCTAssertTrue(events.contains("[command] cp hello.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run + "/plan.json"))
        XCTAssertFalse(events.contains("sk-fake-key"), "Key 不能进记录")
    }

    /// **计划阶段只读。** 假 CLI 写得进源码目录时会换一份计划回来。
    func testPlanPhaseCannotWriteWorkspace() async throws {
        session.start(try request())
        try await wait("计划") { self.session.stage == .awaitingApproval }
        XCTAssertEqual(session.plan?.summary, "示例项目")
    }

    func testBlockedPlanCannotBeApproved() async throws {
        try writeResult("plan.jsonl", text: Self.planAnswer(summary: "要 Docker", blockers: ["需要 Docker"]))
        session.start(try request())
        try await wait("计划") { self.session.stage == .awaitingApproval }
        session.approve()
        XCTAssertEqual(session.stage, .awaitingApproval)
    }

    /// **以产物目录为准。** AI 说成功但什么都没产出，就是失败。
    func testEmptyOutputFailsEvenWhenAgentClaimsSuccess() async throws {
        try setBehavior("emptyout")
        session.start(try request())
        try await wait("计划") { self.session.stage == .awaitingApproval }
        session.approve()
        try await wait("结束") { !self.session.stage.isRunning }
        guard case .failed(let reason) = session.stage else { return XCTFail("\(session.stage)") }
        XCTAssertTrue(reason.contains("产物目录是空的"), reason)
    }

    func testUnusableAnswerFails() async throws {
        try writeResult("plan.jsonl", text: "我不知道怎么构建")
        session.start(try request())
        try await wait("结束") { !self.session.stage.isRunning }
        guard case .failed = session.stage else { return XCTFail("\(session.stage)") }
    }

    /// 假 CLI 被拒绝后会睡 60 秒（Codex 是一直重试），不能干等。
    func testRejectedKeyFailsFast() async throws {
        try setBehavior("auth")
        let started = Date()
        session.start(try request())
        try await wait("结束", seconds: 20) { !self.session.stage.isRunning }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        guard case .failed(let reason) = session.stage else { return XCTFail("\(session.stage)") }
        XCTAssertTrue(reason.contains("API Key"))
    }

    func testCancelStopsProcessesAndDiscardRemovesEverything() async throws {
        try setBehavior("hang")
        session.start(try request())
        try await wait("开始思考") { self.session.log.contains { $0.text == "thinking" } }
        let base = NSHomeDirectory() + "/.vibe-foreman/p"
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: base))

        session.cancel()
        try await wait("取消") { self.session.stage == .cancelled }
        try await Task.sleep(for: .seconds(3))
        for name in before {
            XCTAssertTrue(ProcessSweeper.processes(under: base + "/" + name).isEmpty)
        }
        session.discard()
        XCTAssertEqual(session.stage, .idle)
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: base))
        XCTAssertTrue(after.isStrictSubset(of: before), "运行目录要删掉")
    }

    func testExportRejectsNonHexCommit() {
        XCTAssertNotNil(SourceExporter.export(repository: repository, commit: "--output=/tmp/x", to: "/tmp"))
    }
}

@MainActor
final class PublisherGateTests: XCTestCase {

    private var directory: URL!
    private let source = VaultKeySource.fixed(SymmetricKey(size: .bits256))

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("hub-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    /// 在固定版本该在的位置放一个可执行文件，store 就认为 CLI 装好了。
    private func makeStore() throws -> PublisherStore {
        let runtime = AgentRuntime(root: directory.appendingPathComponent("runtime").path)
        let binary = runtime.binary(for: try XCTUnwrap(PinnedCLI.current(for: .claude)))
        try FileManager.default.createDirectory(
            atPath: (binary as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try "#!/bin/sh\n".write(toFile: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
        return PublisherStore(url: directory.appendingPathComponent("publisher.dat"), keys: source, runtime: runtime)
    }

    /// **没通过隔离测试不能发布。** 否则 Key 可能被仓库里的构建脚本读走。
    func testPublishRequiresPassedIsolationTest() throws {
        let store = try makeStore()
        store.setKey("sk-ant-abcdefgh1234", for: .claude)
        XCTAssertEqual(store.startProblem(forKey: "/repo", directoryExists: true)?.contains("测试连接"), true)

        store.markVerifiedForTesting(.claude)
        XCTAssertNil(store.startProblem(forKey: "/repo", directoryExists: true))
        XCTAssertTrue(try makeStore().isVerified(.claude), "重启后不用重测")

        // 换了 Key，上次的结论说的是旧 Key。
        store.setKey("sk-ant-another-key-5678", for: .claude)
        XCTAssertFalse(store.isVerified(.claude))
        XCTAssertNotNil(store.startProblem(forKey: "/repo", directoryExists: true))
    }

    /// 部署还没配好不该挡住打包。
    func testDeploySettingsDoNotBlockBuild() throws {
        let store = try makeStore()
        store.setKey("sk-ant-abcdefgh1234", for: .claude)
        store.markVerifiedForTesting(.claude)
        let items = store.readiness(forKey: "/repo", directoryExists: true)
        XCTAssertTrue(items.contains { !$0.passed && !$0.requiredForBuild })
        XCTAssertNil(store.startProblem(forKey: "/repo", directoryExists: true))
    }

    func testRemoteBuildIsNotStartable() throws {
        let store = try makeStore()
        store.setConfig(ProjectPublishConfig(buildMode: .remote), forKey: "/repo")
        XCTAssertEqual(store.startProblem(forKey: "/repo", directoryExists: true)?.contains("远程打包"), true)
    }

    /// **旧版本存的配置没有 sourcePath。** 解不出来的话整个库会被当成坏文件改名。
    func testConfigSavedByPreviousVersionStillDecodes() throws {
        let old = #"{"engine":"codex","buildMode":"local","remotePath":"/srv/app","healthCheckURL":"","notes":""}"#
        let config = try JSONDecoder().decode(ProjectPublishConfig.self, from: Data(old.utf8))
        XCTAssertEqual(config.engine, .codex)
        XCTAssertNil(config.sourcePath)
    }
}
