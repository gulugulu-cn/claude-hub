import Foundation
import HubCore

/// 项目的检查器没有给 `directories` 时，Hub 自己从 git 读事实：
/// 每个目录有几个文件、几个还没提交、哪些目录被 .gitignore 藏着。
///
/// **只读事实，不下结论**：这里不判断哪个目录「该不该存在」—— 那是项目声明的事。
/// 所以给出的 `status` 只有 `nil`（普通目录）和 `ignored`（被忽略），没有 `stray`。
public enum GuardFacts {

    public static func collect(projectPath: String) -> [GuardDirectory] {
        let tracked = lines(git(["ls-files", "-co", "--exclude-standard", "-z"], projectPath))
        guard !tracked.isEmpty else { return [] }
        let untracked = Set(lines(git(["ls-files", "-o", "--exclude-standard", "-z"], projectPath)))
        // 改了没提交的已跟踪文件（工作区或暂存区相对 HEAD 有变化）。
        let modified = Set(lines(git(["diff", "HEAD", "--name-only", "-z"], projectPath)))
        let ignored = lines(git(["ls-files", "-o", "-i", "--exclude-standard", "--directory", "-z"], projectPath))
            .filter { $0.hasSuffix("/") }

        var files: [String: Int] = [:]
        var fresh: [String: Int] = [:]
        var changed: [String: Int] = [:]
        for rel in tracked {
            let parts = rel.split(separator: "/").map(String.init)
            guard parts.count > 1 else { continue }
            for i in 1..<parts.count { files[parts.prefix(i).joined(separator: "/"), default: 0] += 0 }
            let dir = parts.dropLast().joined(separator: "/")
            files[dir, default: 0] += 1
            if untracked.contains(rel) { fresh[dir, default: 0] += 1 }
            else if modified.contains(rel) { changed[dir, default: 0] += 1 }
        }
        var out = files.map {
            GuardDirectory(path: $0.key, status: nil, files: $0.value, untracked: fresh[$0.key] ?? 0, modified: changed[$0.key] ?? 0)
        }
        // 父目录已列为忽略的，子项不重复列（git 在目录里另有 .gitignore 时会两者都给）。
        let dirs = ignored.map { String($0.dropLast()) }
        for d in dirs where !dirs.contains(where: { d != $0 && d.hasPrefix($0 + "/") }) {
            out.append(GuardDirectory(path: d, status: "ignored", files: 0, untracked: 0))
        }
        return out.sorted { $0.path < $1.path }
    }

    private static func git(_ args: [String], _ cwd: String) -> String {
        let result = Shell.run("/usr/bin/git", args, timeout: 15, currentDirectory: cwd)
        return result.answered && result.succeeded ? result.stdout : ""
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    }
}
