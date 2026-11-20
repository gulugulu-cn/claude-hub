import CryptoKit
import Foundation

/// 「允许 Hub 执行这个项目的检查命令」的确认记录。
///
/// 规范检查会执行项目仓库里写的命令：guard.json 的 report、`.hubagents/project.yaml` 里的扩展命令。
/// 打开 Hub 就自动执行任意仓库里的命令，等于「clone 一个仓库、登记进来，它就能在你机器上跑代码」。
/// 所以第一次执行前要人点一下；命令（声明文件内容）变了要重新确认。
///
/// 确认按「声明内容的指纹」记，而不是按项目记：改了 report 命令就是一条新命令。
@MainActor
public final class GuardTrustStore {
    private let url: URL?
    private var approved: [String: String] = [:] // 项目路径 → 指纹

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/claude-hub/guard-trust.json")
    }

    /// - Parameter url: nil = 不落盘（测试用）。
    public init(url: URL? = GuardTrustStore.defaultURL) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            approved = saved
        }
    }

    public func isTrusted(path: String, fingerprint: String) -> Bool {
        approved[path] == fingerprint
    }

    public func approve(path: String, fingerprint: String) {
        approved[path] = fingerprint
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(approved).write(to: url, options: .atomic)
    }

    /// 会被执行的东西的指纹：guard.json 原文（或合成的 hubagents 命令）+ `.hubagents/project.yaml` 原文
    /// （扩展命令写在那里）。任何一个变了都要重新确认。
    public nonisolated static func fingerprint(projectPath: String, report: String) -> String {
        let root = URL(fileURLWithPath: projectPath)
        var hasher = SHA256()
        hasher.update(data: Data(report.utf8))
        for rel in [".claude/guard.json", ".hubagents/project.yaml"] {
            hasher.update(data: Data("\n--\(rel)--\n".utf8))
            if let data = try? Data(contentsOf: root.appendingPathComponent(rel)) { hasher.update(data: data) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
