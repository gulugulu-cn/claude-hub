import Foundation
import HubCore
import Observation

/// 一个仓库的一次发布：导出源码 → AI 出计划 → 人确认一次 → 沙盒里打包 → 传产物 → 一口气跑完部署步骤。
@Observable
@MainActor
public final class PublishSession {

    /// 日志只留最近这么多行，长时间构建不能把内存吃光。
    static let logLimit = 1500
    static let planTimeout: TimeInterval = 15 * 60
    static let buildTimeout: TimeInterval = 90 * 60

    public private(set) var stage: Stage = .idle
    public private(set) var plan: PublishPlan?
    public private(set) var log: [LogLine] = []
    public private(set) var artifacts: [PublishArtifact] = []
    public private(set) var costUSD: Double = 0
    public private(set) var buildNotes = ""
    /// 这次发布的是哪个提交。界面上要一直看得到。
    public private(set) var snapshot: CheckoutSnapshot?
    public private(set) var toolchains: [ToolchainDetector.Toolchain] = []

    public var outputDirectory: String? {
        stage.hasArtifacts ? sandbox?.out : nil
    }

    /// 这次计划写进去的部署手册（名字 + 指纹前 12 位）。
    public private(set) var skillsUsed: [(name: String, sha: String)] = []
    public private(set) var deploySteps: [DeployStepRecord] = []
    public private(set) var deployServerName: String?
    /// 已经上线了，但收尾步骤（删临时文件之类）没做成。不影响上线结果，要让人知道。
    public private(set) var deployWarnings: [String] = []

    /// 这次要不要合 PR、打标签。进度条按它分段。
    public var mergesPullRequests: Bool { !(request?.release?.pullRequests.isEmpty ?? true) }
    public var tagsRelease: Bool { request?.release?.tagName != nil }
    /// 这次要打的标签（打包成功后才打）。
    public var plannedTag: String? { request?.release?.tagName }

    /// 计划出来后 App 自检没过的原因。非空时停在计划等人决定，空的话直接往下跑。
    public private(set) var holds: [String] = []
    /// 这次合进来的 PR。
    public private(set) var mergedPullRequests: [Int] = []
    /// 打包成功后打上的标签。
    public private(set) var releaseTag: String?

    public var canDeploy: Bool { stage == .succeeded && !(plan?.deploy.isEmpty ?? true) }

    /// 线上没动、或者已经回滚干净时，可以拿同一份产物再上一次，不用重新规划和打包。
    public var canRedeploy: Bool {
        guard case .deployFailed(let failure) = stage, deployTarget != nil, sandbox != nil else { return false }
        return failure.live == .untouched || failure.live == .rolledBack
    }

    /// 测试注入假的 SSH。
    @ObservationIgnored var connector: DeployConnector = SSHDeployConnection.connector
    /// verify 重试前等多久。测试里设成 0。
    @ObservationIgnored var verifyRetryPause: TimeInterval = DeployRules.verifyRetryPause
    /// 当前这一步 verify 已经重试了几次。换到下一步清零。
    @ObservationIgnored private var verifyRetriesUsed = 0
    @ObservationIgnored private var deployTarget: DeployTarget?
    /// 确认计划时就定下的上线目标，打包一成功就用它上线。
    @ObservationIgnored private var pendingTarget: DeployTarget?
    @ObservationIgnored private var rollingBack = false
    /// 第一条 switch 步骤开始执行之后为 true。失败时回不回滚全看它。
    @ObservationIgnored private var liveTouched = false
    /// 人点了取消：当前这一步跑完就停。
    @ObservationIgnored private var cancelRequested = false
    /// 回滚期间记着最初失败的原因，回滚完一起报。
    @ObservationIgnored private var failureReason = ""

    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var sandbox: SandboxRun?
    @ObservationIgnored private var runner: AgentPhaseRunner?
    @ObservationIgnored private var context: PublishPrompts.Context?
    /// 本次产物在服务器上的上传目录（出计划时定下）。
    public var uploadDirectory: String? { context?.uploadDirectory }
    @ObservationIgnored private var nextLineID = 0
    @ObservationIgnored private var record: PublishRecord?
    /// 部署历史记到哪。nil = 不记（不是 GitHub 仓库、测试、演示）。
    @ObservationIgnored var githubLog: GitHubLog?
    /// 这次上线在 GitHub 上建的那条部署记录；建好之前是还在跑的任务。
    @ObservationIgnored private var githubDeployment: Task<Int?, Never>?
    /// 每次开始都换一个。取消后旧进程迟到的输出靠它丢掉。
    @ObservationIgnored private var generation = 0

    public init() {}

    /// 演示和截图用：直接摆出某个阶段的样子，不跑任何东西。
    public static func demo(
        stage: Stage,
        plan: PublishPlan? = nil,
        artifacts: [PublishArtifact] = [],
        snapshot: CheckoutSnapshot? = nil
    ) -> PublishSession {
        let session = PublishSession()
        session.stage = stage
        session.plan = plan
        session.artifacts = artifacts
        session.snapshot = snapshot
        return session
    }

    #if DEBUG
    /// 测试用：直接摆到「打包完成、可以上线」，产物在 `sandbox.out` 里。
    static func readyToDeploy(
        plan: PublishPlan, artifacts: [PublishArtifact], sandbox: SandboxRun,
        connector: @escaping DeployConnector, projectName: String = "demo"
    ) -> PublishSession {
        let session = PublishSession()
        session.plan = plan
        session.artifacts = artifacts
        session.sandbox = sandbox
        session.connector = connector
        session.stage = .succeeded
        return session
    }

    func setSnapshotForTesting(_ snapshot: CheckoutSnapshot) { self.snapshot = snapshot }
    #endif

    // MARK: - 操作

    public func start(_ request: Request) {
        guard !stage.isRunning else { return }
        discard()
        generation += 1
        self.request = request
        snapshot = request.snapshot
        stage = .exporting

        let detected = ToolchainDetector.detect(sourceDirectory: request.sourcePath)
        toolchains = detected
        let sandbox = SandboxRun(
            baseDirectory: request.baseDirectory,
            runtimeDirectories: [request.runtimeDirectory],
            toolchainDirectories: detected.map(\.root)
        )
        self.sandbox = sandbox
        let runner = AgentPhaseRunner()
        self.runner = runner
        record = request.recordsDirectory.flatMap {
            PublishRecord(directory: $0 + "/" + sandbox.id, request: request)
        }
        skillsUsed = request.skills.map { ($0.name, String($0.sha256.prefix(12))) }
        record?.write(skills: request.skills)
        githubLog = request.repoSlug.map { GitHubLog(repoSlug: $0) }

        if let release = request.release, !release.pullRequests.isEmpty {
            merge(release, request: request)
        } else {
            export(request)
        }
    }

    /// 按顺序合 PR，拉目标分支最新，把工作区切过去，再从合并后的提交导出。
    private func merge(_ release: ReleaseSteps, request: Request) {
        stage = .merging
        let list = release.pullRequests.map { "#\($0)" }.joined(separator: "、")
        append(.info, "合并 PR \(list)")
        let token = generation
        Task.detached { [weak self] in
            let merged = PRBatch.merge(numbers: release.pullRequests, repoSlug: release.repoSlug)
            var failure: String?
            var snapshot: CheckoutSnapshot?
            if let problem = merged.failure {
                failure = problem
            } else {
                switch ReleaseTagger.fetch(repository: request.sourcePath, branch: release.branch) {
                case .failure(let error):
                    failure = "PR 已合并，但拉取 \(release.branch) 失败：\(error.message)"
                case .success(let sha):
                    if case .failure(let error) = ReleaseTagger.checkout(repository: request.sourcePath, commit: sha) {
                        failure = "PR 已合并，但切换到 \(release.branch) 最新提交失败：\(error.message)"
                    } else {
                        snapshot = GitSnapshot.collect(at: request.sourcePath)
                    }
                }
            }
            await self?.merged(token: token, numbers: merged.merged, skipped: merged.skipped, failure: failure, snapshot: snapshot)
        }
    }

    private func merged(token: Int, numbers: [Int], skipped: [Int], failure: String?, snapshot: CheckoutSnapshot?) {
        guard token == generation, var request else { return }
        mergedPullRequests = numbers + skipped
        if !numbers.isEmpty { append(.info, "已合并 " + numbers.map { "#\($0)" }.joined(separator: "、")) }
        if !skipped.isEmpty { append(.info, skipped.map { "#\($0)" }.joined(separator: "、") + " 之前就合过了，跳过") }
        if let failure {
            // 合并撤不回。写清楚哪些已经进去了，后面的一个都不做。
            let done = numbers.isEmpty ? "一个都没合" : "已合并的 " + numbers.map { "#\($0)" }.joined(separator: "、") + " 撤不回"
            return finish(.failed("\(failure)（\(done)，后面的没做，线上没动）"))
        }
        guard let snapshot else { return finish(.failed("合并后读不到工作区状态")) }
        request.snapshot = snapshot
        self.request = request
        self.snapshot = snapshot
        record?.write(commit: snapshot.commit)
        export(request)
    }

    private func export(_ request: Request) {
        guard let sandbox else { return }
        stage = .exporting
        append(.info, "导出提交 \(request.snapshot.shortCommit) 的源码")

        let token = generation
        Task.detached { [weak self] in
            var failure: String?
            do {
                try sandbox.create()
                // 冻结的手册放进 input/：AI 只读，事后也能对着记录里的指纹查。
                if !request.skills.isEmpty {
                    let directory = sandbox.input + "/skills"
                    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                    for skill in request.skills {
                        try skill.text.write(toFile: directory + "/\(skill.name).md", atomically: true, encoding: .utf8)
                    }
                }
                failure = SourceExporter.export(
                    repository: request.sourcePath, commit: request.snapshot.commit, to: sandbox.workspace
                )
            } catch {
                failure = "创建运行目录失败：\(error)"
            }
            let warnings = SourceExporter.warnings(inWorkspace: sandbox.workspace)
            let changes = failure == nil
                ? SourceExporter.changes(repository: request.sourcePath, commit: request.snapshot.commit) : nil
            await self?.exported(token: token, failure: failure, warnings: warnings, changes: changes)
        }
    }

    /// 人确认计划：这是整个发布里唯一要人点的一下。之后打包、传产物、部署、检查一口气跑完。
    /// `target` 为 nil（没配部署目标，或计划里没有部署步骤）时只打包。
    public func approve(deployTo target: DeployTarget? = nil) {
        guard stage == .awaitingApproval, let plan, plan.canBuild,
              let context, let sandbox, let request, let runner else { return }
        pendingTarget = plan.deploy.isEmpty ? nil : target
        stage = .building
        append(.info, pendingTarget.map { "计划已确认，打包后直接上线到 \($0.server.name)" } ?? "计划已确认，开始打包")
        runPhase(.build, prompt: PublishPrompts.build(context, plan: plan), timeout: Self.buildTimeout,
                 sandbox: sandbox, request: request, runner: runner)
    }

    public func cancel() {
        guard stage.isRunning else { return }
        switch stage {
        case .deploying:
            // 一条命令跑到一半掐掉，服务器上留下什么谁也说不清。等它跑完再停，改过线上就回滚。
            cancelRequested = true
            append(.info, "正在取消：当前这一步跑完就停")
        case .rollingBack:
            append(.info, "回滚中不能取消，回滚停在一半线上会更乱")
        default:
            append(.info, "正在取消…")
            runner?.cancel()
        }
    }

    /// 回到初始状态并删掉运行目录（源码副本和产物）。
    public func discard() {
        guard !stage.isRunning else { return }
        deployTarget = nil
        pendingTarget = nil
        deploySteps = []
        deployServerName = nil
        deployWarnings = []
        holds = []
        mergedPullRequests = []
        releaseTag = nil
        rollingBack = false
        liveTouched = false
        cancelRequested = false
        failureReason = ""
        skillsUsed = []
        if let sandbox {
            ProcessSweeper.sweep(under: sandbox.root)
            try? sandbox.remove()
        }
        sandbox = nil
        runner = nil
        request = nil
        context = nil
        record = nil
        plan = nil
        log = []
        artifacts = []
        costUSD = 0
        buildNotes = ""
        snapshot = nil
        toolchains = []
        stage = .idle
    }

    // MARK: - 阶段

    private func exported(token: Int, failure: String?, warnings: [String], changes: ChangeSummary?) {
        guard token == generation, let request, let sandbox, let runner else { return }
        if let failure {
            finish(.failed(failure))
            return
        }
        for warning in warnings { append(.error, warning) }

        var tools = toolchains.map(\.name)
        tools.append("/opt/homebrew/bin 和 /usr/local/bin 里装好的工具")
        let snapshot = request.snapshot
        let context = PublishPrompts.Context(
            projectName: request.projectName,
            branch: snapshot.branch ?? "游离 HEAD",
            commit: snapshot.shortCommit,
            version: request.release?.tagName.map {
                "\($0)（这次要发的版本。打包成功后 App 会打这个标签，备份名和产物名用它）"
            } ?? snapshot.versionSummary,
            workspace: sandbox.workspace,
            out: sandbox.out,
            tools: tools,
            targetDescription: request.targetDescription,
            remotePath: request.config.remotePath,
            healthCheckURL: request.config.healthCheckURL,
            notes: request.config.notes,
            warnings: warnings,
            skills: request.skills,
            serverMemory: request.serverMemory.map { ($0.alias, $0.text) },
            history: request.history,
            uploadDirectory: request.config.remotePath.hasPrefix("/")
                ? DeployTarget.uploadDirectory(remotePath: request.config.remotePath, runID: sandbox.id) : nil,
            changes: changes
        )
        self.context = context
        if let changes {
            let tops = changes.byTopDirectory.map { "\($0.0) \($0.1)" }.joined(separator: "、")
            append(.info, "和上一个标签 \(changes.previousTag) 比改了 \(changes.files.count) 个文件\(tops.isEmpty ? "" : "：\(tops)")")
        }
        stage = .planning
        append(.info, "AI 正在读代码、写计划（只读，不执行命令）")
        runPhase(.plan, prompt: PublishPrompts.plan(context), timeout: Self.planTimeout,
                 sandbox: sandbox, request: request, runner: runner)
    }

    private func runPhase(
        _ phase: PublishPhase,
        prompt: String,
        timeout: TimeInterval,
        sandbox: SandboxRun,
        request: Request,
        runner: AgentPhaseRunner
    ) {
        let token = generation
        let launch = AgentPhaseRunner.Launch(
            engine: request.engine, binary: request.binary, apiKey: request.apiKey, model: request.model
        )
        Task.detached { [weak self] in
            let outcome = runner.run(sandbox, launch: launch, phase: phase, prompt: prompt, timeout: timeout) { event in
                // 主队列是先进先出的，日志顺序不会乱；各起一个 Task 就不保证了。
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.received(event, token: token) }
                }
            }
            let artifacts = phase == .build ? PublishArtifact.list(in: sandbox.out) : []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.phaseEnded(phase, outcome: outcome, artifacts: artifacts, token: token)
                }
            }
        }
    }

    private func received(_ event: AgentEvent, token: Int) {
        guard token == generation else { return }
        // 路径里的沙盒前缀对人没用，去掉之后「Read web/README.md」才一眼看得懂。
        let prefix = (sandbox?.workspace ?? "\u{0}") + "/"
        switch event {
        case .message(let text): append(.message, text)
        case .command(let text): append(.command, text.replacingOccurrences(of: prefix, with: ""))
        case .tool(let text): append(.tool, text.replacingOccurrences(of: prefix, with: ""))
        case .output(let text): append(.output, text)
        case .error(let text): append(.error, text)
        case .finished: break
        }
    }

    private func phaseEnded(
        _ phase: PublishPhase,
        outcome: AgentPhaseRunner.Outcome,
        artifacts: [PublishArtifact],
        token: Int
    ) {
        guard token == generation else { return }
        costUSD += outcome.costUSD ?? 0

        if outcome.cancelled { return finish(.cancelled) }
        if outcome.authFailed { return finish(.failed("API Key 被拒绝了，到「AI 引擎」页检查。")) }
        if let error = outcome.setupError { return finish(.failed(error)) }
        if outcome.timedOut { return finish(.failed(phase == .plan ? "写计划超时了。" : "打包超时了。")) }
        guard let text = outcome.finalText, !outcome.reportedError else {
            let detail = outcome.errors.last ?? outcome.finalText ?? "CLI 没有给出结果就退出了"
            return finish(.failed("AI 没有完成：\(detail)"))
        }

        switch phase {
        case .plan:
            guard let extracted = PublishPlan.extract(from: text) else {
                return finish(.failed("AI 的回答里没有可用的计划，日志里有它的原话。"))
            }
            let (plan, inferred) = extracted.inferringPhases(uploadDirectory: context?.uploadDirectory)
            if let inferred { append(.info, inferred) }
            self.plan = plan
            record?.write(plan: plan)
            stage = .awaitingApproval
            guard let target = request?.autoDeployTo else {
                append(.info, plan.canBuild ? "计划写好了，等你确认" : "AI 认为现在发不了，原因见计划")
                return
            }
            holds = plan.autoRunHolds(uploadDirectory: context?.uploadDirectory)
            if holds.isEmpty {
                append(.info, "计划写好了，自检通过，开始打包")
                approve(deployTo: target)
            } else {
                append(.error, "计划需要你看一眼：" + holds.joined(separator: "；"))
            }
        case .build:
            self.artifacts = artifacts
            let report = PublishPlan.extractBuildReport(from: text)
            buildNotes = report?.notes ?? ""
            // 以产物目录为准，不以 AI 的说法为准。
            if artifacts.isEmpty {
                return finish(.failed("打包结束了，但产物目录是空的。\(buildNotes)"))
            }
            if report?.succeeded == false {
                return finish(.failed("AI 报告打包失败：\(buildNotes)"))
            }
            finish(.succeeded)
            if let tag = request?.release?.tagName {
                return tagRelease(tag)
            }
            deployPending()
        case .deploy:
            break
        }
    }

    private func deployPending() {
        guard let target = pendingTarget else { return }
        pendingTarget = nil
        deploy(to: target)
    }

    /// 打包成功才打标签：标签代表「这个版本能构建」，打包失败的提交不该占一个版本号。
    private func tagRelease(_ tag: String) {
        guard let request, let snapshot else { return }
        stage = .tagging
        append(.info, "打标签 \(tag) 并推到远程")
        let token = generation
        let given = request.release?.tagMessage ?? ""
        let previousTag = request.snapshot.tag
        let github = githubLog
        Task.detached { [weak self] in
            // 没填 PR 也要打标签时，说明里写上一个标签以来合进来的 PR，和手打的标签一个样子。
            let prs = ReleaseTagger.mergedPRs(repository: request.sourcePath, from: previousTag, to: snapshot.commit)
            var message = given
            if message.isEmpty {
                message = prs.isEmpty ? tag : ReleaseTagger.tagMessage(prs)
            }
            let result = ReleaseTagger.tag(
                repository: request.sourcePath, name: tag, commit: snapshot.commit, message: message
            )
            let failure: String? = if case .failure(let error) = result { error.message } else { nil }
            // 版本里有什么写进 Release：GitHub 上谁都能翻到，不用回来问发布的人。建不成不影响发布。
            var releaseNote: String?
            if failure == nil, let github {
                let notes = Self.releaseNotes(prs, previousTag: previousTag)
                switch GitHubDeployments.createRelease(repoSlug: github.repoSlug, tag: tag, notes: notes, gh: github.gh) {
                case .success(true): releaseNote = "已在 GitHub 建 Release \(tag)"
                case .success(false): releaseNote = "GitHub 上已经有 Release \(tag)，没动它"
                case .failure(let error): releaseNote = "没能建 GitHub Release（不影响发布）：\(error.message)"
                }
            }
            await self?.tagged(tag, failure: failure, releaseNote: releaseNote, token: token)
        }
    }

    /// Release 的说明：这个版本包含哪些 PR。
    nonisolated static func releaseNotes(_ prs: [MergedPR], previousTag: String?) -> String {
        var lines = prs.map { "- #\($0.number) \($0.title)" }
        if lines.isEmpty { lines = ["- 没有找到合进来的 PR"] }
        if let previousTag { lines.append("\n相比 \(previousTag)。由 Hub 发布器打标签。") } else { lines.append("\n由 Hub 发布器打标签。") }
        return lines.joined(separator: "\n")
    }

    private func tagged(_ tag: String, failure: String?, releaseNote: String? = nil, token: Int) {
        guard token == generation else { return }
        if let failure {
            pendingTarget = nil
            return finish(.failed("打标签 \(tag) 失败：\(failure)（产物已打好，线上没动）"))
        }
        releaseTag = tag
        record?.write(tag: tag)
        snapshot?.tag = tag
        snapshot?.commitsSinceTag = 0
        stage = .succeeded
        append(.info, "已打标签 \(tag)")
        if let releaseNote { append(.info, releaseNote) }
        deployPending()
    }

    private func finish(_ final: Stage) {
        stage = final
        switch final {
        case .succeeded: append(.info, "打包完成，\(artifacts.count) 个产物")
        case .failed(let reason): append(.error, reason)
        case .cancelled: append(.info, "已取消")
        default: break
        }
        record?.finish(stage: final, artifacts: artifacts, costUSD: costUSD)
    }

    // MARK: - 上线

    /// 上线：检查磁盘、传产物，然后不停顿地跑完计划里的部署步骤。
    /// 打包成功后由 `approve(deployTo:)` 自动调用；线上没动或已回滚时也可以再调一次重新上线。
    public func deploy(to target: DeployTarget) {
        guard canDeploy || canRedeploy, let sandbox else { return }
        deployTarget = target
        deployServerName = target.server.name
        deploySteps = []
        deployWarnings = []
        rollingBack = false
        liveTouched = false
        cancelRequested = false
        failureReason = ""
        let upload = DeployTarget.uploadDirectory(remotePath: target.remotePath, runID: sandbox.id)
        stage = .deploying(-1)
        append(.info, "上线到 \(target.server.name)：检查磁盘，再把 \(artifacts.count) 个产物传到 \(upload)")
        startGitHubDeployment(target)
        let token = generation
        let artifacts = self.artifacts
        let connector = self.connector
        let out = sandbox.out
        Task.detached { [weak self] in
            let failure = Self.upload(artifacts, from: out, to: upload, target: target, connector: connector)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.uploaded(failure: failure, token: token) }
            }
        }
    }

    /// 同一份产物再上一次。
    public func redeploy() {
        guard canRedeploy, let target = deployTarget else { return }
        append(.info, "重新上线")
        deploy(to: target)
    }

    nonisolated private static func upload(
        _ artifacts: [PublishArtifact], from out: String, to upload: String,
        target: DeployTarget, connector: DeployConnector
    ) -> String? {
        let connection: DeployConnection
        do {
            connection = try connector(target)
        } catch {
            return "连不上 \(target.server.name)：\(error)"
        }
        defer { connection.close() }
        // 磁盘由 App 自己查，不指望 AI 写的预检：上次 AI 的预检只把 df 打印出来，100% 了照样往下走，
        // 备份写到一半把盘写爆。产物要传一份、备份一份、新旧并存一份，再留 1GB 给数据库和日志。
        let total = artifacts.reduce(Int64(0)) { $0 + $1.size }
        let needed = total * 3 + DeployRules.diskHeadroom
        let probe = connection.run(DeployRules.diskProbe(target.remotePath), timeout: 60) { _ in }
        if let available = DeployRules.availableBytes(fromDF: probe.output), available < needed {
            return "服务器磁盘不够：\(target.remotePath) 所在分区只剩 \(DeployRules.size(available))，"
                + "这次至少要 \(DeployRules.size(needed))（产物 ×3 + 1GB 余量）。先清理服务器再上线"
        }
        let directories = Set(artifacts.map { (upload + "/" + $0.path as NSString).deletingLastPathComponent })
        let mkdir = "mkdir -p -- " + directories.sorted().map(DeployRules.quote).joined(separator: " ")
        let made = connection.run(mkdir, timeout: 60) { _ in }
        guard made.succeeded else { return "在服务器上建上传目录失败：\(made.output)" }
        for artifact in artifacts {
            let result = connection.upload(
                local: out + "/" + artifact.path, remote: upload + "/" + artifact.path, timeout: DeployRules.uploadTimeout
            )
            guard result.succeeded else { return "上传 \(artifact.path) 失败：\(result.output)" }
        }
        // 传完逐个对指纹：传了一半、传错文件都在这里拦下。
        let files = artifacts.map { DeployRules.quote($0.path) }.joined(separator: " ")
        let verify = connection.run(
            "cd \(DeployRules.quote(upload)) && (sha256sum -- \(files) 2>/dev/null || shasum -a 256 -- \(files))",
            timeout: 120
        ) { _ in }
        guard verify.succeeded else { return "上传后校验失败：\(verify.output)" }
        var remote: [String: String] = [:]
        for line in verify.output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            remote[parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " *"))] = String(parts[0])
        }
        for artifact in artifacts where remote[artifact.path] != artifact.sha256 {
            return "\(artifact.path) 传到服务器后指纹对不上"
        }
        return nil
    }

    private func uploaded(failure: String?, token: Int) {
        guard token == generation else { return }
        if let failure { return failed(failure) }
        append(.info, "产物已上传并校验")
        advance(to: 0)
    }

    private var currentSteps: [PublishPlan.Step] {
        (rollingBack ? plan?.rollback : plan?.deploy) ?? []
    }

    private func advance(to index: Int) {
        let steps = currentSteps
        if !rollingBack, cancelRequested {
            return failed(index < steps.count ? "你取消了上线，第 \(index + 1) 步和后面的步骤没有执行" : "你取消了上线，健康检查没有做")
        }
        if index >= steps.count {
            if rollingBack {
                return finishDeploy(.deployFailed(DeployFailure(
                    reason: failureReason, live: .rolledBack,
                    rollbackDetail: "回滚 \(steps.count) 步全部成功，线上是原来的版本"
                )))
            }
            return checkHealth()
        }
        runStep(index)
    }

    private func runStep(_ index: Int) {
        guard let target = deployTarget, index < currentSteps.count else { return }
        let step = currentSteps[index]
        let isRollback = rollingBack
        if !isRollback, step.effectivePhase == .switch || step.effectivePhase == .verify {
            liveTouched = true
        }
        stage = isRollback ? .rollingBack(index) : .deploying(index)
        append(.info, "\(isRollback ? "回滚" : "第") \(index + 1)/\(currentSteps.count) 步：\(step.title)")
        append(.command, step.command)
        let token = generation
        let connector = self.connector
        Task.detached { [weak self] in
            let started = Date()
            let result: DeployCommandResult
            do {
                let connection = try connector(target)
                result = connection.run(step.command, timeout: DeployRules.stepTimeout) { chunk in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.stepOutput(chunk, token: token) }
                    }
                }
                connection.close()
            } catch {
                result = DeployCommandResult(status: -1, output: "连不上 \(target.server.name)：\(error)")
            }
            let seconds = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.stepEnded(index, step: step, result: result, seconds: seconds, rollback: isRollback, token: token)
                }
            }
        }
    }

    private func stepOutput(_ chunk: String, token: Int) {
        guard token == generation else { return }
        for line in chunk.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            append(.output, String(line))
        }
    }

    private func stepEnded(
        _ index: Int, step: PublishPlan.Step, result: DeployCommandResult,
        seconds: Double, rollback: Bool, token: Int
    ) {
        guard token == generation else { return }
        // 检查没过先别下结论：服务可能还在启动。重试的那几次不记进 deploySteps，界面上一步只对应一行。
        if !result.succeeded, !rollback, step.effectivePhase == .verify, verifyRetriesUsed < DeployRules.verifyRetries {
            verifyRetriesUsed += 1
            let pause = verifyRetryPause
            append(.info, "第 \(index + 1) 步没通过，服务可能还在启动，\(Int(pause)) 秒后重试（\(verifyRetriesUsed)/\(DeployRules.verifyRetries)）")
            DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, token == self.generation else { return }
                    // 等的时候人点了取消：交给 advance，按「线上动过就回滚」处理。
                    self.advance(to: index)
                }
            }
            return
        }
        verifyRetriesUsed = 0
        deploySteps.append(DeployStepRecord(
            title: step.title, command: step.command, status: result.status, seconds: seconds, rollback: rollback
        ))
        guard result.succeeded else {
            let why = result.timedOut ? "超时" : "退出码 \(result.status)"
            if result.status == -1, !result.output.isEmpty { append(.error, result.output) }
            if rollback {
                return finishDeploy(.deployFailed(DeployFailure(
                    reason: failureReason, live: .rollbackFailed,
                    rollbackDetail: "回滚第 \(index + 1) 步失败（\(why)）：\(step.title)"
                )))
            }
            // 收尾失败（比如删上传目录）不影响已经上线的结果，记一条警告接着走。
            if step.effectivePhase == .cleanup {
                let warning = "第 \(index + 1) 步没做成（\(why)）：\(step.title)"
                deployWarnings.append(warning)
                append(.error, warning)
                return advance(to: index + 1)
            }
            return failed("第 \(index + 1) 步失败（\(why)）：\(step.title)")
        }
        advance(to: index + 1)
    }

    /// 上线没成功。线上动过就自动回滚，没动过就停下说清楚。
    private func failed(_ reason: String) {
        guard liveTouched else {
            return finishDeploy(.deployFailed(DeployFailure(reason: reason, live: .untouched)))
        }
        guard let rollback = plan?.rollback, !rollback.isEmpty else {
            return finishDeploy(.deployFailed(DeployFailure(reason: reason, live: .touchedNoRollback)))
        }
        failureReason = reason
        rollingBack = true
        append(.error, reason)
        append(.info, "线上已经改动过，开始自动回滚（\(rollback.count) 步）")
        advance(to: 0)
    }

    private func checkHealth() {
        guard let target = deployTarget else { return }
        let url = target.healthCheckURL.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return finishDeploy(.deployed) }
        stage = .deploying(currentSteps.count)
        append(.info, "健康检查 \(url)")
        let token = generation
        Task.detached { [weak self] in
            let health = DeployRules.checkHealth(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, token == self.generation else { return }
                    self.append(health.ok ? .info : .error, "健康检查：\(health.detail)")
                    if health.ok {
                        self.finishDeploy(.deployed, health: health.detail)
                    } else {
                        self.failed("部署步骤都跑完了，但健康检查没通过：\(health.detail)")
                    }
                }
            }
        }
    }

    private func finishDeploy(_ final: Stage, health: String? = nil) {
        rollingBack = false
        cancelRequested = false
        stage = final
        let result: String
        let recordStage: String
        switch final {
        case .deployed:
            result = "成功" + (health.map { "：健康检查 \($0)" } ?? "")
                + (deployWarnings.isEmpty ? "" : "；" + deployWarnings.joined(separator: "；"))
            recordStage = "deployed"
            append(.info, "上线完成")
        case .deployFailed(let failure):
            result = "失败：" + Self.describe(failure)
            recordStage = failure.live.recordStage
            append(.error, Self.describe(failure))
        default:
            return
        }
        HubLog.publish.info("\(request?.projectName ?? "发布") 上线到 \(deployServerName ?? "?")：\(recordStage)，\(result)")
        record?.write(deploy: deploySteps, server: deployServerName ?? "", result: result, stage: recordStage)
        writeHistory(result: result)
        finishGitHubDeployment(final, result: result)
    }

    /// 这次发的版本，给人看的名字：有标签用标签，没有用短提交号。
    private var versionLabel: String? {
        if let releaseTag { return releaseTag }
        if let tag = snapshot?.tag, snapshot?.commitsSinceTag == 0 { return tag }
        return snapshot.map { String($0.commit.prefix(7)) }
    }

    /// 上线一开始就在 GitHub 记一条「进行中」：中途 App 被关掉，别人也能看到有人发过、没发完。
    private func startGitHubDeployment(_ target: DeployTarget) {
        githubDeployment = nil
        guard let github = githubLog, let snapshot, !snapshot.commit.isEmpty else { return }
        // ref 用标签（GitHub 上直接显示版本号），没打标签就用提交。
        let ref = releaseTag ?? (snapshot.commitsSinceTag == 0 ? snapshot.tag : nil) ?? snapshot.commit
        let environment = target.server.name
        let prs = mergedPullRequests.isEmpty ? "" : "，PR " + mergedPullRequests.map { "#\($0)" }.joined(separator: " ")
        let description = "\(versionLabel ?? ref) 上线到 \(environment)\(prs)"
        let token = generation
        githubDeployment = Task.detached { [weak self] in
            let result = GitHubDeployments.start(
                repoSlug: github.repoSlug, ref: ref, environment: environment, description: description, gh: github.gh
            )
            await MainActor.run {
                guard let self, token == self.generation else { return }
                switch result {
                case .success(let id): self.record?.write(githubDeployment: id)
                case .failure(let error): self.append(.info, "没能记到 GitHub 部署历史（不影响上线）：\(error.message)")
                }
            }
            if case .success(let id) = result { return id }
            return nil
        }
    }

    private func finishGitHubDeployment(_ final: Stage, result: String) {
        guard let github = githubLog, let pending = githubDeployment else { return }
        githubDeployment = nil
        let outcome: GitHubDeployments.Outcome
        switch final {
        case .deployed: outcome = .success
        case .deployFailed(let failure):
            switch failure.live {
            case .untouched, .rolledBack: outcome = .failure
            case .rollbackFailed, .touchedNoRollback: outcome = .error
            }
        default: return
        }
        let description = GitHubDeployments.marker + (versionLabel.map { "\($0) " } ?? "") + result
        let token = generation
        Task.detached { [weak self] in
            guard let id = await pending.value else { return }
            let written = GitHubDeployments.finish(
                repoSlug: github.repoSlug, id: id, outcome: outcome, description: description, gh: github.gh
            )
            await MainActor.run {
                guard let self, token == self.generation else { return }
                switch written {
                case .success: self.append(.info, "已记到 GitHub 部署历史")
                case .failure(let error): self.append(.info, "没能把结果写到 GitHub 部署历史：\(error.message)")
                }
            }
        }
    }

    /// 一句话说清楚：哪里失败了，线上现在怎么样。日志、记录、运维历史都用它。
    public static func describe(_ failure: DeployFailure) -> String {
        let live: String
        switch failure.live {
        case .untouched: live = "线上没动，还是原来的版本"
        case .rolledBack: live = failure.rollbackDetail ?? "已自动回滚，线上是原来的版本"
        case .rollbackFailed: live = (failure.rollbackDetail ?? "回滚失败") + "，线上可能处在中间状态，需要人上去看"
        case .touchedNoRollback: live = "线上已经被改动，计划里没有回滚步骤，需要人上去看"
        }
        return "\(failure.reason)。\(live)"
    }

    /// 往 server-maintenance 的 `memory/{alias}.md` 回写一行。写不了就在日志里说，不影响上线结果。
    private func writeHistory(result: String) {
        guard let target = deployTarget, let maintenance = target.maintenance,
              let alias = target.server.maintenanceAlias, let request else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let action = "\(request.projectName) 部署 \(request.snapshot.shortCommit)（发布器上线，\(deploySteps.filter { !$0.rollback }.count) 步）"
        switch maintenance.appendHistory(alias: alias, date: formatter.string(from: Date()), action: action, result: result) {
        case .success: append(.info, "已记到 server-maintenance/memory/\(alias).md 的操作历史")
        case .failure(let error): append(.error, "没能回写 server-maintenance 的操作历史：\(error)")
        }
    }

    private func append(_ kind: LogLine.Kind, _ text: String) {
        // 出错的那几行同时进 Hub 日志：别人发来诊断包时，不用再翻每次运行的 events.log 才知道哪里坏了。
        if kind == .error { HubLog.publish.error("\(request?.projectName ?? "发布"): \(text)") }
        nextLineID += 1
        log.append(LogLine(id: nextLineID, kind: kind, text: text))
        record?.append(kind: kind, text: text)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }
}
