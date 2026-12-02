import Foundation

/// 一次发布留在磁盘上的记录：发的是什么、AI 的计划、它跑过的每条命令和输出、结果。
///
/// 写在沙盒外面，沙盒里的 AI 改不到。App 关了、会话清理了，记录还在 ——
/// 「上次发布时它到底跑了什么」必须事后能查。
public final class PublishRecord {
    public static var defaultDirectory: String {
        NSHomeDirectory() + "/Library/Application Support/claude-hub/publisher/runs"
    }

    private let directory: String
    private var summary: [String: Any]
    private var handle: FileHandle?
    private let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    init?(directory: String, request: PublishSession.Request) {
        self.directory = directory
        let manager = FileManager.default
        do {
            // 日志里有源码片段和构建输出，只给自己看。
            try manager.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }
        let logPath = directory + "/events.log"
        manager.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = FileHandle(forWritingAtPath: logPath)
        summary = [
            "project": request.projectName,
            "source": request.sourcePath,
            "branch": request.snapshot.branch ?? "",
            "commit": request.snapshot.commit,
            "engine": request.engine.rawValue,
            "startedAt": stamp.string(from: Date()),
            "stage": "running",
        ]
        writeSummary()
    }

    func append(kind: PublishSession.LogLine.Kind, text: String) {
        let line = "\(stamp.string(from: Date())) [\(kind)] \(text)\n"
        try? handle?.write(contentsOf: Data(line.utf8))
    }

    func write(plan: PublishPlan) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(plan) else { return }
        write(data, to: "plan.json")
    }

    /// 合并 PR 之后真正发的提交不是开始时那个：不改的话「线上版本」会指向合并前的旧提交。
    func write(commit: String) {
        summary["commit"] = commit
        writeSummary()
    }

    /// GitHub 上对应的部署记录 id，事后能对上。
    func write(githubDeployment id: Int) {
        summary["githubDeployment"] = id
        writeSummary()
    }

    func write(tag: String) {
        summary["tag"] = tag
        writeSummary()
    }

    func write(skills: [SkillCatalog.Snapshot]) {
        guard !skills.isEmpty else { return }
        summary["skills"] = skills.map { ["name": $0.name, "path": $0.path, "sha256": $0.sha256] }
        writeSummary()
    }

    /// `stage` 是上线的结论（deployed / notDeployed / rolledBack / rollbackFailed / touchedNoRollback），
    /// 覆盖掉打包时写的 succeeded：只看 stage 就要能知道线上现在是什么状态。
    func write(deploy steps: [PublishSession.DeployStepRecord], server: String, result: String, stage: String) {
        summary["stage"] = stage
        summary["deploy"] = [
            "server": server,
            "result": result,
            "finishedAt": stamp.string(from: Date()),
            "steps": steps.map {
                ["title": $0.title, "command": $0.command, "exit": Int($0.status),
                 "seconds": ($0.seconds * 10).rounded() / 10, "rollback": $0.rollback] as [String: Any]
            },
        ] as [String: Any]
        writeSummary()
    }

    func finish(stage: PublishSession.Stage, artifacts: [PublishArtifact], costUSD: Double) {
        switch stage {
        case .succeeded: summary["stage"] = "succeeded"
        case .failed(let reason):
            summary["stage"] = "failed"
            summary["reason"] = reason
        case .cancelled: summary["stage"] = "cancelled"
        default: summary["stage"] = "\(stage)"
        }
        summary["finishedAt"] = stamp.string(from: Date())
        summary["costUSD"] = costUSD
        summary["artifacts"] = artifacts.map { ["path": $0.path, "size": $0.size, "sha256": $0.sha256] }
        writeSummary()
    }

    private func writeSummary() {
        guard let data = try? JSONSerialization.data(
            withJSONObject: summary, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return }
        write(data, to: "record.json")
    }

    private func write(_ data: Data, to name: String) {
        let path = directory + "/" + name
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}

/// 最近一次发布的结论，从磁盘上的 `record.json` 读。App 重启后车间靠它显示「上次打包 / 上线」。
public struct PublishRunSummary: Equatable, Sendable {
    public var project: String
    public var commit: String
    /// 这次打的标签。旧记录没有。
    public var tag: String?
    public var startedAt: Date?
    /// running / succeeded / failed / cancelled，上线之后换成上线的结论：
    /// deployed / notDeployed / rolledBack / rollbackFailed / touchedNoRollback
    public var stage: String
    public var deployServer: String?
    public var deployResult: String?
    public var deployedAt: Date?

    static let builtStages: Set<String> = [
        "succeeded", "deployed", "notDeployed", "rolledBack", "rollbackFailed", "touchedNoRollback",
    ]

    public var built: Bool { Self.builtStages.contains(stage) }
    /// 旧记录没有上线结论的 stage，只能看 result 的前缀。
    public var deployed: Bool { stage == "deployed" || deployResult?.hasPrefix("成功") == true }

    /// 每个项目最近的一次。键是记录里的项目名。
    public static func latestByProject(directory: String = PublishRecord.defaultDirectory) -> [String: PublishRunSummary] {
        newestByProject(all(directory: directory))
    }

    /// 每个项目最近一次**上线成功**的记录：线上现在跑的就是它。
    /// 之后失败、回滚、没上线的都不算 —— 那些没改变线上。
    public static func lastDeployedByProject(directory: String = PublishRecord.defaultDirectory) -> [String: PublishRunSummary] {
        newestByProject(all(directory: directory).filter { $0.stage == "deployed" })
    }

    /// 这个项目在本机上线过的记录（有上线结论的），新的在前。GitHub 读不到时部署历史用它。
    public static func deployHistory(
        project: String, limit: Int = 30, directory: String = PublishRecord.defaultDirectory
    ) -> [PublishRunSummary] {
        all(directory: directory)
            .filter { $0.project == project && $0.deployResult != nil }
            .sorted { ($0.deployedAt ?? $0.startedAt ?? .distantPast) > ($1.deployedAt ?? $1.startedAt ?? .distantPast) }
            .prefix(limit).map { $0 }
    }

    private static func newestByProject(_ summaries: [PublishRunSummary]) -> [String: PublishRunSummary] {
        var result: [String: PublishRunSummary] = [:]
        for summary in summaries {
            if let existing = result[summary.project],
               (existing.startedAt ?? .distantPast) >= (summary.startedAt ?? .distantPast) { continue }
            result[summary.project] = summary
        }
        return result
    }

    private static func all(directory: String) -> [PublishRunSummary] {
        let manager = FileManager.default
        let stamp = ISO8601DateFormatter()
        var result: [PublishRunSummary] = []
        for name in (try? manager.contentsOfDirectory(atPath: directory)) ?? [] {
            guard let data = manager.contents(atPath: directory + "/" + name + "/record.json"),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let project = object["project"] as? String else { continue }
            let deploy = object["deploy"] as? [String: Any]
            let summary = PublishRunSummary(
                project: project,
                commit: object["commit"] as? String ?? "",
                tag: object["tag"] as? String,
                startedAt: (object["startedAt"] as? String).flatMap(stamp.date(from:)),
                stage: object["stage"] as? String ?? "",
                deployServer: deploy?["server"] as? String,
                deployResult: deploy?["result"] as? String,
                deployedAt: (deploy?["finishedAt"] as? String).flatMap(stamp.date(from:))
            )
            result.append(summary)
        }
        return result
    }
}
