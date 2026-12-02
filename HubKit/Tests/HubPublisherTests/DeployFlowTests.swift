import XCTest
@testable import HubPublisher

/// 上线的状态机：查磁盘 → 传产物 → 校验 → 一口气跑完 → 健康检查；失败时按线上动没动决定回不回滚。
/// 用假的 SSH，不连真机。
@MainActor
final class DeployFlowTests: XCTestCase {

    /// 记下每条命令；命令里含 `fail` 的返回 1。校验命令按传上去的指纹回答。
    final class FakeSSH: DeployConnection, @unchecked Sendable {
        let lock = NSLock()
        var commands: [String] = []
        var uploads: [String] = []
        var sums: [String: String] = [:]
        var corrupt = false
        /// `df -Pk` 回答的可用 KB。nil = 回答看不懂的东西。
        var availableKB: Int64? = 50_000_000
        /// 含 `flaky` 的命令前几次失败，之后成功：模拟服务还在启动。
        var flakyFailures = 1

        func run(_ command: String, timeout: TimeInterval, output: @escaping @Sendable (String) -> Void) -> DeployCommandResult {
            lock.withLock { commands.append(command) }
            if command.contains("df -Pk") {
                guard let kb = lock.withLock({ availableKB }) else { return DeployCommandResult(status: 0, output: "?") }
                return DeployCommandResult(status: 0, output: """
                Filesystem     1024-blocks     Used Available Capacity Mounted on
                /dev/root         96000000 90000000 \(kb)      99% /
                """)
            }
            if command.contains("sha256sum") {
                let text = lock.withLock { sums.map { "\(corrupt ? "bad" : $0.value)  \($0.key)" }.joined(separator: "\n") }
                return DeployCommandResult(status: 0, output: text)
            }
            output("ran: \(command)\n")
            if command.contains("flaky") {
                let runs = lock.withLock { commands.filter { $0 == command }.count }
                return DeployCommandResult(status: runs <= lock.withLock({ flakyFailures }) ? 1 : 0)
            }
            return DeployCommandResult(status: command.contains("fail") ? 1 : 0)
        }

        func upload(local: String, remote: String, timeout: TimeInterval) -> DeployCommandResult {
            lock.withLock { uploads.append(remote) }
            return DeployCommandResult(status: 0)
        }

        func close() {}
    }

    private var base: String!
    private let fake = FakeSSH()

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("hub-deploy-\(UUID().uuidString)").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: base)
    }

    /// 步骤写成 "名字@phase"，比如 "cp@prepare"；不写 @ 就是 AI 漏标了 phase。
    private static func step(_ text: String) -> PublishPlan.Step {
        let parts = text.split(separator: "@", maxSplits: 1).map(String.init)
        return .init(title: parts[0], command: parts[0], phase: parts.count > 1 ? PublishPlan.Step.Phase(rawValue: parts[1]) : nil)
    }

    private func makeSession(deploy: [String], rollback: [String] = []) throws -> PublishSession {
        let sandbox = SandboxRun(id: "run1", baseDirectory: base)
        try sandbox.create()
        try FileManager.default.createDirectory(atPath: sandbox.out + "/bin", withIntermediateDirectories: true)
        try "x".write(toFile: sandbox.out + "/bin/app", atomically: true, encoding: .utf8)
        let artifact = PublishArtifact(path: "bin/app", size: 1, sha256: "abc123")
        fake.sums = ["bin/app": "abc123"]
        let plan = PublishPlan(
            summary: "s", build: [.init(title: "b", command: "make")], artifacts: ["bin/app"],
            deploy: deploy.map(Self.step),
            rollback: rollback.map(Self.step)
        )
        let fake = self.fake
        let session = PublishSession.readyToDeploy(plan: plan, artifacts: [artifact], sandbox: sandbox, connector: { _ in fake })
        session.verifyRetryPause = 0
        return session
    }

    private func target(_ role: ServerRole) -> DeployTarget {
        DeployTarget(
            server: PublishServer(name: "kr", host: "10.0.0.8", user: "ubuntu", role: role),
            identity: SSHIdentity(name: "k", publicKey: "ssh-ed25519 AAAA", fingerprint: "f", keyType: "ed25519"),
            secret: SSHIdentitySecret(privateKey: "", passphrase: nil),
            remotePath: "/srv/app", healthCheckURL: ""
        )
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等不到状态变化", file: file, line: line)
    }

    private func failure(_ session: PublishSession) -> PublishSession.DeployFailure? {
        if case .deployFailed(let failure) = session.stage { return failure }
        return nil
    }

    private func waitForEnd(_ session: PublishSession) async {
        await waitUntil {
            if session.stage == .deployed { return true }
            if case .deployFailed = session.stage { return true }
            return false
        }
    }

    /// 生产机也一口气跑完，中途不停下来等人。
    func testProductionRunsAllStepsWithoutStopping() async throws {
        let session = try makeSession(deploy: ["backup@prepare", "swap@switch", "check@verify", "rm-upload@cleanup"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
        XCTAssertEqual(fake.uploads, ["/srv/app/.vf-upload/run1/bin/app"])
        XCTAssertTrue(fake.commands.contains { $0.contains("df -Pk") }, "上传前要查磁盘")
        XCTAssertEqual(Array(fake.commands.suffix(4)), ["backup", "swap", "check", "rm-upload"])
        XCTAssertEqual(session.deploySteps.map(\.status), [0, 0, 0, 0])
    }

    /// 上次的真实情况：第 3 步备份写爆磁盘。替换之前失败 → 线上没动，不回滚，可以重新上线。
    func testFailureBeforeSwitchLeavesLiveUntouched() async throws {
        let session = try makeSession(deploy: ["check@prepare", "backup-fail@prepare", "swap@switch"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .untouched)
        XCTAssertFalse(fake.commands.contains("swap"))
        XCTAssertFalse(fake.commands.contains("undo"), "线上没动就不该回滚")
        XCTAssertTrue(session.canRedeploy)
    }

    /// 替换之后失败 → 自动回滚，不用人点。
    func testFailureAfterSwitchRollsBackAutomatically() async throws {
        let session = try makeSession(deploy: ["backup@prepare", "swap@switch", "check-fail@verify", "rm@cleanup"],
                                      rollback: ["restore", "restart"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .rolledBack)
        XCTAssertFalse(fake.commands.contains("rm"))
        XCTAssertEqual(Array(fake.commands.suffix(2)), ["restore", "restart"])
        XCTAssertEqual(session.deploySteps.filter(\.rollback).count, 2)
        XCTAssertTrue(session.canRedeploy, "回滚干净了可以再上一次")
    }

    /// 服务重启后要一会儿才起来：检查第一次没过、重试一次过了，就算上线成功，不回滚。
    func testVerifyRetriesWhileServiceStarts() async throws {
        let session = try makeSession(deploy: ["swap@switch", "http-flaky@verify"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
        XCTAssertEqual(fake.commands.filter { $0 == "http-flaky" }.count, 2)
        XCTAssertFalse(fake.commands.contains("undo"))
        XCTAssertEqual(session.deploySteps.filter { !$0.rollback }.count, 2, "重试不另记一行，界面上一步对一行")
    }

    /// 一直不过：重试用完才回滚，回滚每步只跑一次。
    func testVerifyGivesUpAfterRetries() async throws {
        let session = try makeSession(deploy: ["swap@switch", "check-fail@verify"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .rolledBack)
        XCTAssertEqual(fake.commands.filter { $0 == "check-fail" }.count, DeployRules.verifyRetries + 1)
        XCTAssertEqual(fake.commands.filter { $0 == "undo" }.count, 1)
    }

    /// 只有 verify 重试：准备步骤失败直接停。
    func testPrepareFailureIsNotRetried() async throws {
        let session = try makeSession(deploy: ["backup-flaky@prepare", "swap@switch"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .untouched)
        XCTAssertEqual(fake.commands.filter { $0 == "backup-flaky" }.count, 1)
    }

    func testRollbackFailureIsReportedAsBroken() async throws {
        let session = try makeSession(deploy: ["swap-fail@switch"], rollback: ["restore-fail", "restart"])
        session.deploy(to: target(.staging))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .rollbackFailed)
        XCTAssertFalse(fake.commands.contains("restart"), "回滚失败就停，别再往下乱跑")
        XCTAssertFalse(session.canRedeploy)
        XCTAssertTrue(PublishSession.describe(failure(session)!).contains("需要人上去看"))
    }

    func testTouchedWithoutRollbackSteps() async throws {
        let session = try makeSession(deploy: ["swap-fail@switch"])
        session.deploy(to: target(.staging))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .touchedNoRollback)
    }

    /// 收尾失败不影响上线结果，只记警告。
    func testCleanupFailureStillDeployed() async throws {
        let session = try makeSession(deploy: ["swap@switch", "rm-fail@cleanup"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
        XCTAssertEqual(session.deployWarnings.count, 1)
        XCTAssertFalse(fake.commands.contains("undo"))
    }

    /// AI 漏标 phase 的步骤按 switch 对待：失败要回滚。
    func testMissingPhaseCountsAsSwitch() async throws {
        let session = try makeSession(deploy: ["mystery-fail"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .rolledBack)
        XCTAssertTrue(fake.commands.contains("undo"))
    }

    /// 磁盘不够在上传之前就拦下，一步部署都不跑。
    func testDiskTooFullStopsBeforeUpload() async throws {
        fake.availableKB = 100_000 // 100MB
        let session = try makeSession(deploy: ["swap@switch"], rollback: ["undo"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .untouched)
        XCTAssertTrue(failure(session)?.reason.contains("磁盘不够") ?? false)
        XCTAssertTrue(fake.uploads.isEmpty)
        XCTAssertFalse(fake.commands.contains("swap"))
    }

    /// df 的输出看不懂时不挡上线。
    func testUnreadableDiskProbeDoesNotBlock() async throws {
        fake.availableKB = nil
        let session = try makeSession(deploy: ["swap@switch"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
    }

    func testChecksumMismatchStopsBeforeAnyStep() async throws {
        let session = try makeSession(deploy: ["swap@switch"])
        fake.corrupt = true
        session.deploy(to: target(.staging))
        await waitForEnd(session)
        XCTAssertEqual(failure(session)?.live, .untouched)
        XCTAssertFalse(fake.commands.contains("swap"))
    }

    /// 重新上线复用同一份产物：再传一次、再跑一遍，不重新打包。
    func testRedeployReusesArtifacts() async throws {
        let session = try makeSession(deploy: ["backup-fail@prepare", "swap@switch"])
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertTrue(session.canRedeploy)
        session.redeploy()
        await waitForEnd(session)
        XCTAssertEqual(fake.uploads.count, 2)
        XCTAssertEqual(session.deploySteps.count, 1, "每次上线的步骤记录重新开始")
    }

    func testParsesDiskFree() {
        let df = """
        Filesystem     1024-blocks     Used Available Capacity Mounted on
        /dev/root         96143680 96039104    104576     100% /
        """
        XCTAssertEqual(DeployRules.availableBytes(fromDF: df), 104_576 * 1024)
        XCTAssertNil(DeployRules.availableBytes(fromDF: "df: /x: No such file"))
        XCTAssertTrue(DeployRules.diskProbe("/data/code/erp-admin").hasPrefix("p='/data/code/erp-admin';"))
    }

    func testPlanDecodesPhaseAndToleratesJunk() throws {
        let json = #"{"summary":"s","build":[{"title":"b","command":"make"}],"deploy":[{"title":"a","command":"x","phase":"switch"},{"title":"b","command":"y","phase":"backup"},{"title":"c","command":"z"}]}"#
        let plan = try XCTUnwrap(PublishPlan.extract(from: json))
        XCTAssertEqual(plan.deploy.map(\.phase), [.switch, nil, nil])
        XCTAssertEqual(plan.deploy.map(\.effectivePhase), [.switch, .switch, .switch])
    }

    /// record.json 的 stage 写成上线结论之后，「打过包」「上线成功」照样认得出来。
    func testRunSummaryReadsDeployStages() throws {
        let runs = base + "/runs"
        for (id, stage) in [("a", "deployed"), ("b", "notDeployed")] {
            try FileManager.default.createDirectory(atPath: runs + "/" + id, withIntermediateDirectories: true)
            let json = #"{"project":"p\#(id)","commit":"c","stage":"\#(stage)","startedAt":"2026-11-30T00:00:00Z"}"#
            try json.write(toFile: runs + "/\(id)/record.json", atomically: true, encoding: .utf8)
        }
        let latest = PublishRunSummary.latestByProject(directory: runs)
        XCTAssertEqual(latest["pa"]?.built, true)
        XCTAssertEqual(latest["pa"]?.deployed, true)
        XCTAssertEqual(latest["pb"]?.built, true)
        XCTAssertEqual(latest["pb"]?.deployed, false)
    }

    func testDangerPatterns() {
        for command in ["rm -rf /srv/app/old", "docker compose down -v", "systemctl stop nginx", "find . -name x -delete", "crontab -r", "DROP TABLE users"] {
            XCTAssertTrue(DeployRules.isDangerous(command), command)
        }
        for command in ["docker compose up -d --build", "systemctl restart app", "cp -r a b", "rm /tmp/x.tar"] {
            XCTAssertFalse(DeployRules.isDangerous(command), command)
        }
    }

    /// 一键发布不再让人逐条审计划，App 替人把关：干净的计划直接跑，可疑的才停。
    func testAutoRunHolds() {
        func plan(build: [String] = ["go build -o out/app ."], deploy: [String], rollback: [String] = ["mv bak app"],
                  blockers: [String] = []) -> PublishPlan {
            PublishPlan(summary: "", build: build.map(Self.step), artifacts: ["app"],
                        deploy: deploy.map(Self.step), rollback: rollback.map(Self.step), blockers: blockers)
        }
        XCTAssertEqual(plan(deploy: ["cp app bak@prepare", "docker cp app c:/app@switch", "curl -m 10 x@verify"]).autoRunHolds(), [],
                       "本机编译、服务器只换文件：不用停")

        let holds = plan(deploy: ["docker compose up -d --build@switch", "cp x y", "rm -rf /data/tmp@cleanup"]).autoRunHolds()
        XCTAssertTrue(holds.contains { $0.contains("在服务器上编译") })
        XCTAssertTrue(holds.contains { $0.contains("第 2 步没标会不会动线上") })
        XCTAssertTrue(holds.contains { $0.contains("第 3 步有危险命令") })

        XCTAssertTrue(plan(deploy: ["mv new app@switch"], rollback: []).autoRunHolds().contains("会替换线上，但计划里没有回滚步骤"))
        XCTAssertTrue(plan(deploy: ["x@prepare"], blockers: ["不知道改没改前端"]).autoRunHolds().first!.hasPrefix("AI 认为发不了"))
        XCTAssertTrue(plan(deploy: []).autoRunHolds().contains("计划里没有部署步骤"))
    }

    /// 计划按要求最后删上传目录，这一条不能算危险，否则写对了的计划每次都被拦。
    func testUploadCleanupIsNotDangerous() {
        let upload = "/data/code/erp-admin/.vf-upload/93039295"
        for command in ["sudo rm -rf \(upload)", "rm -rf \(upload)/", "rm -rf '\(upload)'", "set -e; sudo -n rm -rf \(upload); echo ok"] {
            XCTAssertFalse(DeployRules.isDangerous(command, uploadDirectory: upload), command)
            XCTAssertTrue(DeployRules.isDangerous(command), "不知道上传目录时照旧算危险：\(command)")
        }
        for command in ["rm -rf \(upload) /data", "rm -rf \(upload)/../..", "rm -rf /data/code/erp-admin/.vf-upload", "rm -rf \(upload)0"] {
            XCTAssertTrue(DeployRules.isDangerous(command, uploadDirectory: upload), command)
        }
        XCTAssertTrue(DeployRules.isUploadCleanup("sudo rm -rf \(upload)", uploadDirectory: upload))
        XCTAssertFalse(DeployRules.isUploadCleanup("sudo rm -rf \(upload); docker restart x", uploadDirectory: upload))
        XCTAssertFalse(DeployRules.isUploadCleanup("sudo rm -rf \(upload)", uploadDirectory: nil))
    }

    /// hj_v2.167.0 那次 AI 一个 phase 都没标：预检、替换、重启、检查、清理。
    func testInferPhasesWhenModelOmitsThem() {
        let upload = "/data/code/erp-admin/.vf-upload/93039295"
        let deploy = [
            "set -e; sudo -n true; [ \"$(uname -m)\" = x86_64 ]; test -s $U/gva-server; sudo docker exec gva-server test -f $B; df -Pk /",
            "set -e; chmod 755 $U/gva-server; mkdir -p $U/rollback; sudo docker cp gva-server:$B $U/rollback/server.pre",
            "set -e; TS=$(date +%s); sudo docker exec gva-server cp -p $B $B.bak.$TS",
            "sudo docker cp \(upload)/gva-server gva-server:$B",
            "sudo docker restart gva-server",
            "set -e; sleep 15; curl -s -m 10 localhost:8888/",
            "sudo rm -rf \(upload)",
        ].map { PublishPlan.Step(title: "t", command: $0) }
        let raw = PublishPlan(summary: "s", build: [Self.step("go build -o out/app .")], artifacts: ["gva-server"],
                              deploy: deploy, rollback: [Self.step("sudo docker restart gva-server")])
        XCTAssertFalse(raw.autoRunHolds(uploadDirectory: upload).isEmpty)

        let (plan, note) = raw.inferringPhases(uploadDirectory: upload)
        XCTAssertEqual(plan.deploy.map(\.phase), [.prepare, .switch, .switch, .switch, .switch, .switch, .cleanup])
        XCTAssertNotNil(note)
        XCTAssertEqual(plan.autoRunHolds(uploadDirectory: upload), [], "推断之后可以直接跑")

        // 标了的不动；全都认不出会动线上时不推断，留给人看。
        let marked = PublishPlan(summary: "s", build: [], artifacts: [], deploy: [Self.step("curl x@verify")], rollback: [])
        XCTAssertNil(marked.inferringPhases(uploadDirectory: upload).note)
        let opaque = PublishPlan(summary: "s", build: [], artifacts: [], deploy: [Self.step("./deploy.sh")], rollback: [])
        XCTAssertNil(opaque.inferringPhases(uploadDirectory: upload).note)
        XCTAssertNil(opaque.inferringPhases(uploadDirectory: upload).plan.deploy[0].phase)
    }

    func testServerBuildPatterns() {
        for command in ["sudo docker compose build server", "docker compose up -d --build", "cd server && go build .",
                        "npm ci", "npm run build", "pnpm install", "docker build -t x ."] {
            XCTAssertTrue(DeployRules.buildsOnServer(command), command)
        }
        for command in ["sudo docker cp /up/gva-server gva-server:/srv", "sudo docker restart gva-server",
                        "tar -xzf web-dist.tar.gz", "sudo docker compose ps"] {
            XCTAssertFalse(DeployRules.buildsOnServer(command), command)
        }
    }

    func testQuote() {
        XCTAssertEqual(DeployRules.quote("/srv/it's"), "'/srv/it'\\''s'")
    }

    // MARK: - GitHub 部署历史

    /// 只记参数的假 gh：写状态的请求返回空，建部署返回 id 42。
    private func fakeGH() throws -> (GitHubTool, URL) {
        let bin = URL(fileURLWithPath: base).appendingPathComponent("gh-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        echo "$@" >> '\(bin.path)/calls.log'
        for a in "$@"; do case "$a" in */statuses) echo '{}'; exit 0;; esac; done
        echo '{"id": 42}'
        """
        let gh = bin.appendingPathComponent("gh")
        try script.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return (GitHubTool(path: bin.path + ":/usr/bin:/bin"), bin.appendingPathComponent("calls.log"))
    }

    private func snapshot(tag: String?) -> CheckoutSnapshot {
        CheckoutSnapshot(
            branch: "release", commit: String(repeating: "a", count: 40), subject: "s", committedAt: nil, changeCount: 0,
            upstream: nil, unpushed: 0, unpulled: 0, onlineBranch: nil, aheadOfOnline: 0, behindOnline: 0,
            tag: tag, commitsSinceTag: 0, fileVersion: nil, remoteCheckedAt: nil
        )
    }

    /// 上线开始在 GitHub 记一条部署，结束写上结论。
    func testDeployRecordsGitHubDeployment() async throws {
        let session = try makeSession(deploy: ["swap@switch", "check@verify"])
        let (gh, log) = try fakeGH()
        session.setSnapshotForTesting(snapshot(tag: "v1.2.0"))
        session.githubLog = .init(repoSlug: "acme-dev/app", gh: gh)
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
        await waitUntil { session.log.contains { $0.text == "已记到 GitHub 部署历史" } }
        let calls = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertTrue(calls.contains("api -X POST repos/acme-dev/app/deployments --input"), calls)
        XCTAssertTrue(calls.contains("api -X POST repos/acme-dev/app/deployments/42/statuses --input"), calls)
    }

    /// GitHub 记不上不影响上线。
    func testGitHubFailureDoesNotBlockDeploy() async throws {
        let session = try makeSession(deploy: ["swap@switch"])
        session.setSnapshotForTesting(snapshot(tag: nil))
        session.githubLog = .init(repoSlug: "acme-dev/app", gh: GitHubTool(path: "/nonexistent"))
        session.deploy(to: target(.production))
        await waitForEnd(session)
        XCTAssertEqual(session.stage, .deployed)
        await waitUntil { session.log.contains { $0.text.hasPrefix("没能记到 GitHub 部署历史") } }
    }
}
