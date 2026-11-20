import Foundation

/// 一次发布留在磁盘上的记录：发的是什么、AI 的计划、它跑过的每条命令和输出、结果。
///
/// 写在沙盒外面，沙盒里的 AI 改不到。App 关了、会话清理了，记录还在 ——
/// 「上次发布时它到底跑了什么」必须事后能查。
final class PublishRecord {
    static var defaultDirectory: String {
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
