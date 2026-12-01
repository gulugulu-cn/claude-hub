import Foundation
import HubProbe
import HubProjects

// 发布的版本标签：按格式算下一个号、写标签说明、打标签并推到远程。合并 PR 见 GitHubRelease.swift。

public struct MergedPR: Equatable, Sendable {
    public var number: Int
    public var title: String

    public init(number: Int, title: String) {
        self.number = number
        self.title = title
    }
}

public enum ReleaseTagger {

    /// 「321, 322 #323」、PR 链接混着写都行。去重，保持输入顺序。
    public static func parsePRNumbers(_ text: String) -> [Int] {
        // 先把链接里的号拿走再删掉链接：owner / 仓库名里的数字（foo-2024）不能当 PR 号。
        // 单独的号可以带「#」或「PR」前缀（标签说明里就是「PR#321」）；粘在别的字后面的不认。
        let pattern = #"https?://\S*?/pull/(\d+)\S*|(?<![A-Za-z0-9_\-./#])(?:[Pp][Rr]\s*)?#?(\d+)(?![A-Za-z0-9_\-/])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        var seen = Set<Int>()
        var numbers: [Int] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            let group = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard group.location != NSNotFound,
                  let number = Int(nsText.substring(with: group)), number > 0,
                  seen.insert(number).inserted else { continue }
            numbers.append(number)
        }
        return numbers
    }

    /// 标签格式是否能用。nil = 能用。
    public static func formatProblem(_ format: String) -> String? {
        let parts = format.components(separatedBy: "{n}")
        guard parts.count == 2 else { return "格式里要有且只有一个 {n}" }
        guard ReleaseInput.isSafeRefName(parts[0] + "1" + parts[1]) else {
            return "格式里只能用字母、数字和 . _ - / +"
        }
        return nil
    }

    /// 按格式（如 `hj_v2.{n}.0`）找已有标签里最大的 n，返回 n+1 的标签名。
    /// 空格式返回 nil；一个都没对上就从 1 开始。
    public static func nextTag(format: String, repository: String, git: GitRunner = .user) -> String? {
        guard !format.isEmpty, formatProblem(format) == nil else { return nil }
        let result = git.read(repository, ["tag", "-l"])
        guard result.succeeded else { return nil }
        return nextTag(format: format, existing: result.stdout.split(separator: "\n").map(String.init))
    }

    /// 发布页要的标签信息：按格式算出的下一个、格式对得上的最大那个（「上一个」），以及已有的全部标签（校验人改过的名字）。
    public struct TagState: Equatable, Sendable {
        public var next: String?
        public var latest: String?
        public var existing: Set<String>

        /// 人改过的标签名有什么问题。nil = 可以用。
        public func problem(with name: String) -> String? {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return "标签不能空着" }
            if !ReleaseInput.isSafeRefName(trimmed) { return "标签里只能用字母、数字和 . _ - / +" }
            if existing.contains(trimmed) { return "\(trimmed) 已经有了，换一个" }
            return nil
        }
    }

    /// `includeRemote`：再问一次远程有哪些标签。别人在别的机器上打了新标签、本地还没 fetch 时，
    /// 只看本地会算出一个远程已经有了的号，打标签那一步才失败。远程问不到（没网、没凭据）就只用本地的。
    public static func tagState(
        format: String, repository: String, includeRemote: Bool = true, git: GitRunner = .user
    ) -> TagState? {
        guard !format.isEmpty, formatProblem(format) == nil else { return nil }
        let result = git.read(repository, ["tag", "-l"])
        guard result.succeeded else { return nil }
        var tags = result.stdout.split(separator: "\n").map(String.init)
        if includeRemote {
            tags += remoteTags(repository: repository, git: git).filter { !tags.contains($0) }
        }
        return tagState(format: format, existing: tags)
    }

    /// 指向这个提交的标签。用来把「线上跑的是 534ebb5」说成「线上是 hj_v2.169.0」。
    public static func tags(pointingAt commit: String, repository: String, git: GitRunner = .user) -> [String] {
        guard ReleaseInput.isSafeRefName(commit) else { return [] }
        let result = git.read(repository, ["tag", "--points-at", commit])
        guard result.succeeded else { return [] }
        return result.stdout.split(separator: "\n").map(String.init)
    }

    /// `commit` 是否已经包含在 `deployed` 里（相等也算）。
    /// nil = 判断不了：本地没有这个提交（还没 fetch）或者参数不像提交号。不能把「不知道」当成「没上线」。
    public static func isIncluded(_ commit: String, in deployed: String, repository: String, git: GitRunner = .user) -> Bool? {
        guard ReleaseInput.isSafeRefName(commit), ReleaseInput.isSafeRefName(deployed) else { return nil }
        let result = git.read(repository, ["merge-base", "--is-ancestor", commit, deployed])
        guard result.launched, !result.timedOut else { return nil }
        switch result.status {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    /// `deployed` 之后 `head` 上还有几个提交没上线。读不到时为 nil。
    public static func commitsAhead(of deployed: String, head: String, repository: String, git: GitRunner = .user) -> Int? {
        guard ReleaseInput.isSafeRefName(head), ReleaseInput.isSafeRefName(deployed) else { return nil }
        let result = git.read(repository, ["rev-list", "--count", "\(deployed)..\(head)"])
        guard result.succeeded else { return nil }
        return Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `git ls-remote --tags origin` 里的标签名。要联网、要凭据，走用户配置。
    static func remoteTags(repository: String, git: GitRunner) -> [String] {
        let result = git.write(repository, ["ls-remote", "--tags", "--refs", "origin"], timeout: 15)
        guard result.succeeded else { return [] }
        return parseRemoteTags(result.stdout)
    }

    static func parseRemoteTags(_ output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            guard let ref = line.split(separator: "\t").last, ref.hasPrefix("refs/tags/") else { return nil }
            return String(ref.dropFirst("refs/tags/".count))
        }
    }

    static func tagState(format: String, existing tags: [String]) -> TagState {
        TagState(next: nextTag(format: format, existing: tags), latest: latestTag(format: format, existing: tags),
                 existing: Set(tags))
    }

    /// 同一系列里版本最高的标签：前缀相同、后面是点分数字的都算。
    ///
    /// 格式是 `hj_v2.{n}.0`，但有人会手动打 `hj_v2.169.1` 这种补丁版本。
    /// 只认 `.0` 结尾的会把它漏掉：「上一个」显示 169.0，人以为远程没读到。
    public static func latestTag(format: String, existing tags: [String]) -> String? {
        family(format: format, tags: tags).max { $0.version.lexicographicallyPrecedes($1.version) }?.tag
    }

    /// 下一个号：系列里第一段数字最大的那个加一。有 hj_v2.170.1、没有 hj_v2.170.0 时也要跳到 171。
    static func nextTag(format: String, existing tags: [String]) -> String? {
        let parts = format.components(separatedBy: "{n}")
        guard parts.count == 2 else { return nil }
        let highest = family(format: format, tags: tags).compactMap(\.version.first).max()
        let next = highest.map { $0 + 1 } ?? 1
        let name = parts[0] + String(next) + parts[1]
        return ReleaseInput.isSafeRefName(name) ? name : nil
    }

    /// 格式 `{n}` 之前的前缀相同、后面是点分数字的标签，连同解析出的各段数字。
    private static func family(format: String, tags: [String]) -> [(tag: String, version: [Int])] {
        let parts = format.components(separatedBy: "{n}")
        guard parts.count == 2 else { return [] }
        let prefix = parts[0]
        return tags.compactMap { tag in
            guard tag.hasPrefix(prefix) else { return nil }
            let rest = tag.dropFirst(prefix.count)
            let pieces = rest.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = pieces.compactMap { Int($0) }
            guard !pieces.isEmpty, numbers.count == pieces.count else { return nil }
            return (tag, numbers)
        }
    }

    /// 从已有标签猜一个格式，给设置页预填。
    ///
    /// 取最新创建的标签，和它「长得一样」（数字以外部分相同）的上一个标签比，
    /// 最后一个变过的数字段就是 {n}：`hj_v2.163.0` / `hj_v2.162.0` → `hj_v2.{n}.0`。
    /// 没有可比的就取最后一个数字段：`v1.2.3` → `v1.2.{n}`。
    public static func suggestFormat(repository: String, git: GitRunner = .user) -> String? {
        let result = git.read(repository, ["tag", "-l", "--sort=-creatordate"])
        guard result.succeeded else { return nil }
        return suggestFormat(newestFirst: result.stdout.split(separator: "\n").map(String.init))
    }

    static func suggestFormat(newestFirst tags: [String]) -> String? {
        guard let latest = tags.first(where: { !numericRuns($0).isEmpty }) else { return nil }
        let runs = numericRuns(latest)
        let skeleton = Self.skeleton(latest)
        var position = runs.count - 1
        if let previous = tags.dropFirst().first(where: { $0 != latest && Self.skeleton($0) == skeleton }) {
            let other = numericRuns(previous)
            if let last = runs.indices.last(where: { runs[$0].value != other[$0].value }) { position = last }
        }
        let range = runs[position].range
        return String(latest[..<range.lowerBound]) + "{n}" + String(latest[range.upperBound...])
    }

    private static func numericRuns(_ text: String) -> [(range: Range<String.Index>, value: String)] {
        var runs: [(Range<String.Index>, String)] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isASCII, text[index].isNumber else { index = text.index(after: index); continue }
            let start = index
            while index < text.endIndex, text[index].isASCII, text[index].isNumber { index = text.index(after: index) }
            runs.append((start..<index, String(text[start..<index])))
        }
        return runs
    }

    private static func skeleton(_ text: String) -> String {
        text.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression)
    }

    /// 上一个标签到本次提交之间合进来的 PR，旧的在前。
    ///
    /// 沿 first-parent 走：发布分支上的每个 PR 是一个合并提交
    /// （「Merge pull request #322 from owner/branch」，标题在正文第一行）；
    /// squash 合的是普通提交，标题末尾带「(#322)」—— 两种都认。
    /// 没有上一个标签时只看最近 100 个提交，免得把整段历史当成这一版的内容。
    public static func mergedPRs(
        repository: String, from previousTag: String?, to commit: String, git: GitRunner = .user
    ) -> [MergedPR] {
        guard ReleaseInput.isCommit(commit) || ReleaseInput.isSafeRefName(commit) else { return [] }
        var arguments = ["log", "--first-parent", "--format=%s%x1f%b%x1e"]
        if let previousTag {
            guard ReleaseInput.isSafeRefName(previousTag) else { return [] }
            arguments.append("refs/tags/\(previousTag)..\(commit)")
        } else {
            arguments += ["-n", "100", commit]
        }
        arguments.append("--")
        let result = git.read(repository, arguments)
        guard result.succeeded else { return [] }
        return parseLog(result.stdout)
    }

    static func parseLog(_ text: String) -> [MergedPR] {
        var prs: [MergedPR] = []
        var seen = Set<Int>()
        for record in text.components(separatedBy: "\u{1E}") {
            let fields = record.components(separatedBy: "\u{1F}")
            let subject = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = fields.count > 1 ? fields[1] : ""
            guard let pr = parseCommit(subject: subject, body: body), seen.insert(pr.number).inserted else { continue }
            prs.append(pr)
        }
        return prs.reversed()
    }

    private static func parseCommit(subject: String, body: String) -> MergedPR? {
        let ns = subject as NSString
        let whole = NSRange(location: 0, length: ns.length)
        if let regex = try? NSRegularExpression(pattern: #"^Merge pull request #(\d+) from (\S+)"#),
           let match = regex.firstMatch(in: subject, range: whole),
           let number = Int(ns.substring(with: match.range(at: 1))) {
            let title = body.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return MergedPR(number: number, title: title ?? ns.substring(with: match.range(at: 2)))
        }
        if let regex = try? NSRegularExpression(pattern: #"^(.*\S)\s*\(#(\d+)\)$"#),
           let match = regex.firstMatch(in: subject, range: whole),
           let number = Int(ns.substring(with: match.range(at: 2))) {
            return MergedPR(number: number, title: ns.substring(with: match.range(at: 1)))
        }
        return nil
    }

    /// 标签说明：「PR#321 标题；PR#322 标题」，和现有仓库的写法一致。
    public static func tagMessage(_ prs: [MergedPR]) -> String {
        prs.map { "PR#\($0.number) \($0.title)" }.joined(separator: "；")
    }

    /// fetch origin（连同标签），返回 origin/<branch> 的完整提交号。
    ///
    /// 显式写 refspec：单分支克隆的 origin 默认只跟一个分支，`git fetch origin` 不会更新别的。
    public static func fetch(repository: String, branch: String, git: GitRunner = .user) -> Result<String, ReleaseError> {
        guard ReleaseInput.isSafeRefName(branch) else { return .failure(.invalidInput("分支名不合法：\(branch)")) }
        let fetch = git.write(repository, [
            "fetch", "--tags", "origin", "+refs/heads/\(branch):refs/remotes/origin/\(branch)",
        ], timeout: 180)
        guard fetch.succeeded else { return .failure(releaseFailure("拉取 origin 失败", fetch)) }
        let sha = git.read(repository, ["rev-parse", "--verify", "refs/remotes/origin/\(branch)^{commit}"])
        let value = sha.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sha.succeeded, ReleaseInput.isCommit(value) else {
            return .failure(releaseFailure("找不到 origin/\(branch)", sha))
        }
        return .success(value)
    }

    /// 在 commit 上打附注标签并推到 origin。本地或远程已有同名标签就拒绝。
    ///
    /// 推送失败会把刚打的本地标签删掉：否则下次重试会因为「标签已存在」卡住，
    /// 而这个标签其实从没发出去过。
    public static func tag(
        repository: String, name: String, commit: String, message: String, git: GitRunner = .user
    ) -> Result<Void, ReleaseError> {
        guard ReleaseInput.isSafeRefName(name) else { return .failure(.invalidInput("标签名不合法：\(name)")) }
        guard ReleaseInput.isCommit(commit) else { return .failure(.invalidInput("提交号不合法：\(commit)")) }
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : message

        if git.read(repository, ["rev-parse", "-q", "--verify", "refs/tags/\(name)"]).succeeded {
            return .failure(.tagExists(name))
        }
        let remote = git.write(repository, ["ls-remote", "--tags", "origin", "refs/tags/\(name)"], timeout: 60)
        guard remote.succeeded else { return .failure(releaseFailure("查远程标签失败", remote)) }
        if !remote.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.tagExists(name))
        }

        let create = git.write(repository, ["tag", "-a", name, commit, "-m", message], timeout: 30)
        guard create.succeeded else { return .failure(releaseFailure("打标签失败", create)) }

        let push = git.write(repository, ["push", "origin", "refs/tags/\(name)"], timeout: 120)
        guard push.succeeded else {
            git.write(repository, ["tag", "-d", name], timeout: 10)
            return .failure(releaseFailure("推送标签失败", push))
        }
        return .success(())
    }

    /// 工作区切到 commit（分离 HEAD）。有没提交的改动就不切。
    ///
    /// 未跟踪文件不算「脏」：它们不挡 checkout；真会被覆盖的话 git 自己会拒绝并说明。
    public static func checkout(repository: String, commit: String, git: GitRunner = .user) -> Result<Void, ReleaseError> {
        guard ReleaseInput.isCommit(commit) else { return .failure(.invalidInput("提交号不合法：\(commit)")) }
        let status = git.write(repository, ["status", "--porcelain", "--untracked-files=no"], timeout: 30)
        guard status.succeeded else { return .failure(releaseFailure("读工作区状态失败", status)) }
        guard status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.dirtyWorkingTree)
        }
        let checkout = git.write(repository, ["checkout", "--detach", commit], timeout: 60)
        guard checkout.succeeded else { return .failure(releaseFailure("切换提交失败", checkout)) }
        return .success(())
    }
}
