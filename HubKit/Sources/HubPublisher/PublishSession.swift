import Foundation
import Observation

/// 一个仓库的一次发布：导出源码 → AI 出计划 → 人确认 → 沙盒里打包。
///
/// 部署还没接上，所以走到产物为止。
@Observable
@MainActor
public final class PublishSession {

    public enum Stage: Equatable, Sendable {
        case idle
        case exporting
        case planning
        case awaitingApproval
        case building
        case succeeded
        case failed(String)
        case cancelled

        public var isRunning: Bool {
            switch self {
            case .exporting, .planning, .building: return true
            default: return false
            }
        }
    }

    public struct LogLine: Identifiable, Equatable, Sendable {
        public enum Kind: Sendable { case info, message, command, tool, output, error }
        public var id: Int
        public var kind: Kind
        public var text: String
    }

    public struct Request: Sendable {
        public var projectName: String
        public var sourcePath: String
        public var snapshot: CheckoutSnapshot
        public var config: ProjectPublishConfig
        public var targetDescription: String
        public var engine: AgentEngine
        public var binary: String
        public var runtimeDirectory: String
        public var apiKey: String
        public var model: String?
        /// nil = 默认位置。测试用。
        public var baseDirectory: String?
        /// 运行记录写到哪。nil = 不写（测试和演示）。
        public var recordsDirectory: String?

        public init(
            projectName: String, sourcePath: String, snapshot: CheckoutSnapshot,
            config: ProjectPublishConfig, targetDescription: String,
            engine: AgentEngine, binary: String, runtimeDirectory: String,
            apiKey: String, model: String? = nil, baseDirectory: String? = nil,
            recordsDirectory: String? = nil
        ) {
            self.projectName = projectName
            self.sourcePath = sourcePath
            self.snapshot = snapshot
            self.config = config
            self.targetDescription = targetDescription
            self.engine = engine
            self.binary = binary
            self.runtimeDirectory = runtimeDirectory
            self.apiKey = apiKey
            self.model = model
            self.baseDirectory = baseDirectory
            self.recordsDirectory = recordsDirectory
        }
    }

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
        stage == .succeeded ? sandbox?.out : nil
    }

    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var sandbox: SandboxRun?
    @ObservationIgnored private var runner: AgentPhaseRunner?
    @ObservationIgnored private var context: PublishPrompts.Context?
    @ObservationIgnored private var nextLineID = 0
    @ObservationIgnored private var record: PublishRecord?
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
        append(.info, "导出提交 \(request.snapshot.shortCommit) 的源码")

        let token = generation
        Task.detached { [weak self] in
            var failure: String?
            do {
                try sandbox.create()
                failure = SourceExporter.export(
                    repository: request.sourcePath, commit: request.snapshot.commit, to: sandbox.workspace
                )
            } catch {
                failure = "创建运行目录失败：\(error)"
            }
            let warnings = SourceExporter.warnings(inWorkspace: sandbox.workspace)
            await self?.exported(token: token, failure: failure, warnings: warnings)
        }
    }

    /// 人确认计划之后才打包。
    public func approve() {
        guard stage == .awaitingApproval, let plan, plan.canBuild,
              let context, let sandbox, let request, let runner else { return }
        stage = .building
        append(.info, "计划已确认，开始打包")
        runPhase(.build, prompt: PublishPrompts.build(context, plan: plan), timeout: Self.buildTimeout,
                 sandbox: sandbox, request: request, runner: runner)
    }

    public func cancel() {
        guard stage.isRunning else { return }
        append(.info, "正在取消…")
        runner?.cancel()
    }

    /// 回到初始状态并删掉运行目录（源码副本和产物）。
    public func discard() {
        guard !stage.isRunning else { return }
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

    private func exported(token: Int, failure: String?, warnings: [String]) {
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
            version: snapshot.versionSummary,
            workspace: sandbox.workspace,
            out: sandbox.out,
            tools: tools,
            targetDescription: request.targetDescription,
            remotePath: request.config.remotePath,
            healthCheckURL: request.config.healthCheckURL,
            notes: request.config.notes,
            warnings: warnings
        )
        self.context = context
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
            guard let plan = PublishPlan.extract(from: text) else {
                return finish(.failed("AI 的回答里没有可用的计划，日志里有它的原话。"))
            }
            self.plan = plan
            record?.write(plan: plan)
            stage = .awaitingApproval
            append(.info, plan.canBuild ? "计划写好了，等你确认" : "AI 认为现在发不了，原因见计划")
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
        case .deploy:
            break
        }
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

    private func append(_ kind: LogLine.Kind, _ text: String) {
        nextLineID += 1
        log.append(LogLine(id: nextLineID, kind: kind, text: text))
        record?.append(kind: kind, text: text)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }
}
