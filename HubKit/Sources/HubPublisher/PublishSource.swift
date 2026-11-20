import Foundation
import HubProbe
import HubProjects

/// 一个仓库，和它登记在项目列表里的各个检出（主目录 + worktree）。
///
/// worktree 在项目列表里各占一行，但它们是同一个项目的不同分支：
/// 发到哪台服务器、哪个目录是仓库的属性，所以发布配置按仓库存一份。
public struct PublishRepo: Identifiable, Equatable, Sendable {
    public struct Checkout: Identifiable, Equatable, Sendable {
        public var project: Project
        public var isMain: Bool
        public var id: String { project.id }
    }

    /// 发布配置的键：仓库主目录。
    public var id: String
    public var name: String
    /// 主目录在前。
    public var checkouts: [Checkout]

    public init(id: String, name: String, checkouts: [Checkout]) {
        self.id = id
        self.name = name
        self.checkouts = checkouts
    }
}

public enum RepoGrouping {

    /// 检出所属仓库的主目录。不是 git 仓库返回 nil。
    ///
    /// 只读 `.git`，不起进程：项目有几十个，每次打开页面都 fork 一遍太慢。
    /// worktree 的 `.git` 是一行文本，指向 `<主目录>/.git/worktrees/<名字>`。
    /// submodule 的 `.git` 也是文件，但指向 `.git/modules/`，按独立仓库算。
    static func mainDirectory(forCheckoutAt path: String) -> String? {
        let dotGit = path + "/.git"
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return path }
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
              let line = text.split(separator: "\n").first,
              line.hasPrefix("gitdir: ") else { return path }
        let gitDirectory = line.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespaces)
        guard gitDirectory.hasPrefix("/"),
              let range = gitDirectory.range(of: "/.git/worktrees/", options: .backwards) else { return path }
        return String(gitDirectory[..<range.lowerBound])
    }

    public static func group(_ projects: [Project]) -> [PublishRepo] {
        var buckets: [String: [PublishRepo.Checkout]] = [:]
        for project in projects {
            let path = ProjectKey.key(for: project)
            let main = mainDirectory(forCheckoutAt: path) ?? path
            // git 记的是真实路径，项目列表里登记的可能经过符号链接，两边都解开再比。
            buckets[canonical(main), default: []].append(
                .init(project: project, isMain: canonical(main) == canonical(path))
            )
        }
        return buckets.map { main, checkouts in
            let sorted = checkouts.sorted { first, second in
                if first.isMain != second.isMain { return first.isMain }
                return first.project.name.localizedStandardCompare(second.project.name) == .orderedAscending
            }
            // 主目录登记了就用登记的路径和名字；只登记了 worktree 时用仓库目录。
            let registered = sorted.first { $0.isMain }?.project
            return PublishRepo(
                id: registered.map(ProjectKey.key(for:)) ?? main,
                name: registered?.name ?? (main as NSString).lastPathComponent,
                checkouts: sorted
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

/// 一个检出此刻的 git 状态。发布导出的是 `commit`，所以这些要让人在发布前看清。
public struct CheckoutSnapshot: Equatable, Sendable {
    public struct FileVersion: Equatable, Sendable {
        public var file: String
        public var version: String
    }

    /// nil = 游离 HEAD。
    public var branch: String?
    public var commit: String
    public var subject: String
    public var committedAt: Date?
    /// 未提交的改动数。**这些不会进发布包。**
    public var changeCount: Int
    public var upstream: String?
    public var unpushed: Int
    public var unpulled: Int
    /// 远程默认分支，例如 `origin/release`。取不到时为 nil。
    public var onlineBranch: String?
    public var aheadOfOnline: Int
    public var behindOnline: Int
    public var tag: String?
    public var commitsSinceTag: Int
    public var fileVersion: FileVersion?
    /// 上次 fetch 的时间。上面和远程有关的数字都是那时的。
    public var remoteCheckedAt: Date?

    public var shortCommit: String { String(commit.prefix(7)) }

    /// 和线上分支的关系，一句话。
    public var onlineSummary: String {
        guard let onlineBranch else { return "找不到远程默认分支" }
        switch (aheadOfOnline, behindOnline) {
        case (0, 0): return "和 \(onlineBranch) 一致"
        case (let ahead, 0): return "比 \(onlineBranch) 多 \(ahead) 个提交，还没合并"
        case (0, let behind): return "已合并进 \(onlineBranch)，落后 \(behind) 个提交"
        case (let ahead, let behind): return "和 \(onlineBranch) 分叉：多 \(ahead) 个提交，落后 \(behind) 个"
        }
    }

    public var pushSummary: String {
        guard branch != nil else { return "游离 HEAD，没有分支" }
        guard let upstream else { return "没有推送到远程" }
        if unpushed > 0 { return "有 \(unpushed) 个提交还没推送到 \(upstream)" }
        if unpulled > 0 { return "比 \(upstream) 落后 \(unpulled) 个提交" }
        return "和 \(upstream) 一致"
    }

    public var versionSummary: String {
        var parts: [String] = []
        if let fileVersion { parts.append("\(fileVersion.file) \(fileVersion.version)") }
        if let tag {
            parts.append(commitsSinceTag == 0 ? "标签 \(tag)" : "最近标签 \(tag)（之后 \(commitsSinceTag) 个提交）")
        }
        return parts.isEmpty ? "没有标签，也没找到版本文件" : parts.joined(separator: " · ")
    }
}

public enum GitSnapshot {

    /// 不是 git 仓库、或还没有任何提交时返回 nil。
    public static func collect(at path: String) -> CheckoutSnapshot? {
        guard let status = git(path, ["status", "--porcelain=v2", "--branch"]),
              var snapshot = parseStatus(status), snapshot.commit != "(initial)" else { return nil }

        if let log = git(path, ["log", "-1", "--format=%s%x1f%ct"]) {
            let fields = log.trimmingCharacters(in: .newlines).split(separator: "\u{1f}", omittingEmptySubsequences: false)
            snapshot.subject = fields.first.map(String.init) ?? ""
            snapshot.committedAt = fields.last.flatMap { TimeInterval($0) }.map(Date.init(timeIntervalSince1970:))
        }
        if let online = onlineBranch(at: path) {
            snapshot.onlineBranch = online
            if let counts = git(path, ["rev-list", "--left-right", "--count", "\(online)...HEAD"]),
               let parsed = parseLeftRight(counts) {
                (snapshot.behindOnline, snapshot.aheadOfOnline) = parsed
            }
        }
        if let described = git(path, ["describe", "--tags", "--long"]),
           let parsed = parseDescribe(described) {
            (snapshot.tag, snapshot.commitsSinceTag) = parsed
        }
        snapshot.fileVersion = fileVersion(in: path)
        if let main = RepoGrouping.mainDirectory(forCheckoutAt: path) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: main + "/.git/FETCH_HEAD")
            snapshot.remoteCheckedAt = attributes?[.modificationDate] as? Date
        }
        return snapshot
    }

    /// 更新远程信息。走的是用户自己的 git 和凭证，和沙盒无关。
    public static func fetch(at path: String) -> String? {
        let result = Shell.run(
            "/usr/bin/git", ["-C", path, "fetch", "--prune", "origin"],
            timeout: 60,
            // 没有终端可以问密码，问了就是一直挂到超时。
            environment: ["GIT_TERMINAL_PROMPT": "0"]
        )
        if result.succeeded { return nil }
        if result.timedOut { return "等了 60 秒没有完成" }
        return result.stderr.split(separator: "\n").last.map(String.init) ?? "git fetch 失败"
    }

    private static func git(_ path: String, _ arguments: [String]) -> String? {
        let result = Shell.run("/usr/bin/git", ["-C", path] + arguments, timeout: 5)
        return result.succeeded ? result.stdout : nil
    }

    /// `origin/HEAD` 是 clone 时记下的远程默认分支。自己 `git init` 再推上去的仓库没有它。
    private static func onlineBranch(at path: String) -> String? {
        if let head = git(path, ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]) {
            let name = head.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return ["origin/main", "origin/master"].first {
            git(path, ["rev-parse", "--verify", "--quiet", "refs/remotes/\($0)"]) != nil
        }
    }

    static func parseStatus(_ output: String) -> CheckoutSnapshot? {
        var snapshot = CheckoutSnapshot(
            branch: nil, commit: "", subject: "", committedAt: nil, changeCount: 0,
            upstream: nil, unpushed: 0, unpulled: 0, onlineBranch: nil,
            aheadOfOnline: 0, behindOnline: 0, tag: nil, commitsSinceTag: 0,
            fileVersion: nil, remoteCheckedAt: nil
        )
        for line in output.split(separator: "\n") {
            if line.hasPrefix("# branch.oid ") {
                snapshot.commit = String(line.dropFirst("# branch.oid ".count))
            } else if line.hasPrefix("# branch.head ") {
                let value = String(line.dropFirst("# branch.head ".count))
                snapshot.branch = value == "(detached)" ? nil : value
            } else if line.hasPrefix("# branch.upstream ") {
                snapshot.upstream = String(line.dropFirst("# branch.upstream ".count))
            } else if line.hasPrefix("# branch.ab ") {
                for part in line.split(separator: " ") {
                    if part.hasPrefix("+") { snapshot.unpushed = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { snapshot.unpulled = Int(part.dropFirst()) ?? 0 }
                }
            } else if !line.hasPrefix("#") {
                snapshot.changeCount += 1
            }
        }
        return snapshot.commit.isEmpty ? nil : snapshot
    }

    /// `rev-list --left-right --count A...HEAD` 输出「A 独有 \t HEAD 独有」，即（落后，领先）。
    static func parseLeftRight(_ output: String) -> (behind: Int, ahead: Int)? {
        let parts = output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// `hj_v2.88.3-12-gabc1234`。标签名里可以有连字符，所以从右边拆。
    static func parseDescribe(_ output: String) -> (tag: String, distance: Int)? {
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count >= 3, parts[parts.count - 1].hasPrefix("g"),
              let distance = Int(parts[parts.count - 2]) else { return nil }
        return (parts.dropLast(2).joined(separator: "-"), distance)
    }

    /// 常见的版本文件。只看根目录，monorepo 的子包版本不猜。
    static func fileVersion(in directory: String) -> CheckoutSnapshot.FileVersion? {
        if let data = FileManager.default.contents(atPath: directory + "/package.json"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = object["version"] as? String, !version.isEmpty {
            return .init(file: "package.json", version: version)
        }
        if let text = try? String(contentsOfFile: directory + "/VERSION", encoding: .utf8),
           let line = text.split(separator: "\n").first {
            let version = line.trimmingCharacters(in: .whitespaces)
            if !version.isEmpty, version.count <= 40 { return .init(file: "VERSION", version: version) }
        }
        for file in ["Cargo.toml", "pyproject.toml"] {
            guard let text = try? String(contentsOfFile: directory + "/" + file, encoding: .utf8),
                  let match = text.firstMatch(of: /(?m)^version\s*=\s*"([^"]+)"/) else { continue }
            return .init(file: file, version: String(match.1))
        }
        return nil
    }
}
