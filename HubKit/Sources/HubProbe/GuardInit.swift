import Foundation
import HubCore

/// 执行 `hubagents init`：预览初稿，或在人点了「写入」之后把它写进项目的 `.hubagents/`。
///
/// 和 `GuardRunner` 一样走 `zsh -lc`（GUI app 的 PATH 里没有 node），工作目录就是项目根，
/// 不拼路径参数 —— 免掉路径里有空格、引号时的转义。
public enum GuardInit {

    public static let timeout: TimeInterval = 30

    /// - Parameter write: false = 只预览不写盘；true = 写入（`.hubagents/` 已存在时检查器拒绝）。
    public static func run(command: String, projectPath: String, write: Bool) -> Result<GuardDraft, GuardInitError> {
        guard FileManager.default.fileExists(atPath: projectPath) else {
            return .failure(GuardInitError(message: "项目目录不存在：\(projectPath)"))
        }
        let result = Shell.run(
            "/bin/zsh", ["-lc", "\(command) init\(write ? " --write" : "")"],
            timeout: timeout,
            currentDirectory: projectPath
        )
        if result.timedOut { return .failure(GuardInitError(message: "hubagents init 超过 \(Int(timeout)) 秒没有结束")) }
        guard result.status == 0 else {
            let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(GuardInitError(message: reason.isEmpty ? "hubagents init 退出码 \(result.status)" : reason))
        }
        do {
            return .success(try JSONDecoder().decode(GuardDraft.self, from: Data(result.stdout.utf8)))
        } catch {
            return .failure(GuardInitError(message: "hubagents init 的输出读不了：\(error.localizedDescription)"))
        }
    }
}

public struct GuardInitError: Error, Equatable, Sendable {
    public let message: String
}
