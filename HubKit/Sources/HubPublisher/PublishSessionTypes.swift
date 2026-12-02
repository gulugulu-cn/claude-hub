import Foundation
import HubCore

// PublishSession 用到的结构：阶段、请求、日志行、部署结果。状态机本身在 PublishSession.swift。

extension PublishSession {
    /// 上线没成功时，线上处在什么状态。界面上的结论和按钮全看它：
    /// 「失败」本身不说明问题，人真正要知道的是线上还好不好。
    public enum LiveState: Equatable, Sendable {
        /// 在第一条 switch 步骤之前就停了：线上还是原来的版本。
        case untouched
        /// 改过线上，已经自动回滚，回滚每一步都成功。
        case rolledBack
        /// 改过线上，回滚也失败了：线上可能处在中间状态。
        case rollbackFailed
        /// 改过线上，但计划里没有回滚步骤。
        case touchedNoRollback

        /// 进 `record.json` 的 stage。
        var recordStage: String {
            switch self {
            case .untouched: return "notDeployed"
            case .rolledBack: return "rolledBack"
            case .rollbackFailed: return "rollbackFailed"
            case .touchedNoRollback: return "touchedNoRollback"
            }
        }
    }

    public struct DeployFailure: Equatable, Sendable {
        /// 哪一步、为什么失败。
        public var reason: String
        public var live: LiveState
        /// 回滚的结果，没回滚是 nil。
        public var rollbackDetail: String?

        public init(reason: String, live: LiveState, rollbackDetail: String? = nil) {
            self.reason = reason
            self.live = live
            self.rollbackDetail = rollbackDetail
        }
    }

    public enum Stage: Equatable, Sendable {
        case idle
        /// 合 PR、拉最新、把工作区切到合并后的提交。
        case merging
        case exporting
        case planning
        case awaitingApproval
        case building
        /// 打包完成。计划里有部署步骤、确认时选了目标的话，马上接着上线，不停在这里。
        case succeeded
        case failed(String)
        case cancelled
        /// 上线中。-1 = 正在检查磁盘、传产物；等于步骤数 = 健康检查。
        case deploying(Int)
        /// 自动回滚中。
        case rollingBack(Int)
        case deployed
        case deployFailed(DeployFailure)
        /// 打包成功后打版本标签、推到远程。
        case tagging

        public var isRunning: Bool {
            switch self {
            case .merging, .exporting, .planning, .building, .tagging, .deploying, .rollingBack: return true
            default: return false
            }
        }

        /// 打包已经成功，产物还在。
        public var hasArtifacts: Bool {
            switch self {
            case .succeeded, .tagging, .deploying, .rollingBack, .deployed, .deployFailed: return true
            default: return false
            }
        }
    }

    /// 发布前后 App 自己做的 git 活。AI 不碰：合 PR 要用人的 GitHub 身份，沙盒里也没网。
    public struct ReleaseSteps: Sendable {
        /// owner/repo。
        public var repoSlug: String
        /// 按这个顺序合。空 = 不合，直接发当前检出的提交。
        public var pullRequests: [Int]
        /// 合完之后拉这个分支的最新提交来发，例如 release。
        public var branch: String
        /// 打包成功后打的标签。nil = 不打。
        public var tagName: String?
        public var tagMessage: String

        public init(repoSlug: String, pullRequests: [Int], branch: String, tagName: String?, tagMessage: String) {
            self.repoSlug = repoSlug
            self.pullRequests = pullRequests
            self.branch = branch
            self.tagName = tagName
            self.tagMessage = tagMessage
        }
    }

    /// 部署历史往哪个 GitHub 仓库记。测试换成假 gh。
    struct GitHubLog: Sendable {
        var repoSlug: String
        var gh: GitHubTool = .default
    }

    /// 目标服务器的运维知识库，进计划提示词。
    public struct ServerMemory: Sendable {
        public var alias: String
        public var text: String
        public init(alias: String, text: String) {
            self.alias = alias
            self.text = text
        }
    }

    /// 上线跑过的一步，进记录。
    public struct DeployStepRecord: Equatable, Sendable {
        public var title: String
        public var command: String
        public var status: Int32
        public var seconds: Double
        public var rollback: Bool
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
        /// 人勾选的部署手册，已经冻结。
        public var skills: [SkillCatalog.Snapshot]
        public var serverMemory: ServerMemory?
        public var history: [ServerMaintenance.HistoryEntry]
        /// 合 PR / 打标签。nil = 都不做。
        public var release: ReleaseSteps?
        /// 计划出来后不等人确认，过了 App 自检就直接打包并上线到这里。nil = 停在计划等人点。
        public var autoDeployTo: DeployTarget?
        /// owner/repo。有的话部署历史记到这个仓库的 GitHub Deployments、标签建 Release。nil = 只记本机。
        public var repoSlug: String?

        public init(
            projectName: String, sourcePath: String, snapshot: CheckoutSnapshot,
            config: ProjectPublishConfig, targetDescription: String,
            engine: AgentEngine, binary: String, runtimeDirectory: String,
            apiKey: String, model: String? = nil, baseDirectory: String? = nil,
            recordsDirectory: String? = nil,
            skills: [SkillCatalog.Snapshot] = [],
            serverMemory: ServerMemory? = nil,
            history: [ServerMaintenance.HistoryEntry] = [],
            release: ReleaseSteps? = nil,
            autoDeployTo: DeployTarget? = nil,
            repoSlug: String? = nil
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
            self.skills = skills
            self.serverMemory = serverMemory
            self.history = history
            self.release = release
            self.autoDeployTo = autoDeployTo
            self.repoSlug = repoSlug
        }
    }
}
