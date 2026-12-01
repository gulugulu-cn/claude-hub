import Foundation
import HubProbe
import HubProjects

// 一键发布里确定性的那一半：查 gh 登录、预检 / 合并 PR、fetch、打标签、切工作区。
// 这些事 AI 不碰 —— 用的是用户自己的 gh / git 身份，做错了撤不回。
//
// 所有函数都是同步阻塞的，调用方负责放到后台线程。

// MARK: - 命令行参数校验

/// 进命令行的东西一律先过这里。
///
/// 参数是数组传的，不经过 shell，所以怕的不是注入命令，而是**注入选项**：
/// 一个叫 `--upload-pack=...` 的「分支名」或「标签名」会被 git 当成选项。
enum ReleaseInput {
    /// 标签名 / 分支名：只认常见字符，不许以 `-` 或 `.` 开头，不许 `..`、`.lock` 结尾。
    /// 比 git 自己的 check-ref-format 更严 —— 宁可拒掉怪名字，也不放过一个选项。
    static func isSafeRefName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 200,
              let first = name.first, first != "-", first != ".", first != "/",
              !name.contains(".."), !name.contains("//"), !name.hasSuffix("/"),
              !name.hasSuffix("."), !name.hasSuffix(".lock") else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
                || "._-/+".unicodeScalars.contains(scalar)
        }
    }

    static func isCommit(_ sha: String) -> Bool {
        sha.count >= 7 && sha.count <= 64 && sha.allSatisfy { $0.isHexDigit && $0.isASCII }
    }

    /// owner/repo。GitHub 自己的规则就是字母数字和 `-_.`。
    static func isRepoSlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.first != "-" && part.first != "." && part.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0))
            }
        }
    }
}

// MARK: - 错误

public enum ReleaseError: Error, Equatable, Sendable {
    /// 参数没过校验，根本没去跑命令。
    case invalidInput(String)
    /// git / gh 跑了但失败，带上它自己的说法。
    case commandFailed(String)
    case tagExists(String)
    case dirtyWorkingTree

    public var message: String {
        switch self {
        case .invalidInput(let text): text
        case .commandFailed(let text): text
        case .tagExists(let name): "标签 \(name) 已经存在，不会覆盖"
        case .dirtyWorkingTree: "工作区有没提交的改动，不能切到发布的提交。先提交或暂存（git stash）再发布"
        }
    }
}

// MARK: - git

/// 跑 git 的方式。
///
/// 读操作（列标签、看日志）不读用户和系统配置：`tag.sort`、`log.showSignature`
/// 这类配置会改输出格式，解析就错了。
///
/// 写操作（fetch / 打标签 / push / checkout）**必须**用用户的配置：标签要署名
/// （user.name / email 在全局配置里），push 要凭据 —— 这台机器的 https 凭据助手
/// `osxkeychain` 是 Xcode 的**系统级** gitconfig 给的，GIT_CONFIG_NOSYSTEM=1 一开
/// push 就会去要密码。所以写操作两样都不关。
public struct GitRunner: Sendable {
    /// 追加的环境变量。测试用它塞一个临时的全局配置（署名），不碰真实的 ~/.gitconfig。
    public var extraEnvironment: [String: String]

    public init(extraEnvironment: [String: String] = [:]) {
        self.extraEnvironment = extraEnvironment
    }

    public static let user = GitRunner()

    func read(_ repository: String, _ arguments: [String], timeout: TimeInterval = 30) -> Shell.Result {
        Shell.run(
            "/usr/bin/git", ["-C", repository] + arguments, timeout: timeout,
            environment: [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
                "LANG": "C",
            ].merging(extraEnvironment) { _, new in new }
        )
    }

    @discardableResult
    func write(_ repository: String, _ arguments: [String], timeout: TimeInterval = 120) -> Shell.Result {
        Shell.run(
            "/usr/bin/git", ["-C", repository] + arguments, timeout: timeout,
            environment: [
                // 凭据助手可能是 `gh auth git-credential`，GUI 的 PATH 里找不到 gh。
                "PATH": NewProjectCommand.guiPATH,
                // 没凭据时宁可立刻失败，也不要在后台等一个没人看得见的密码提示。
                "GIT_TERMINAL_PROMPT": "0",
                "GIT_ASKPASS": "",
                "SSH_ASKPASS": "",
                "LANG": "C",
            ].merging(extraEnvironment) { _, new in new }
        )
    }
}

/// git / gh 命令失败时，取输出最后几行拼成给人看的错误。
func releaseFailure(_ what: String, _ result: Shell.Result) -> ReleaseError {
    if !result.answered { return .commandFailed("\(what)：\(result.diagnostic)") }
    let detail = (result.stderr + "\n" + result.stdout)
        .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .suffix(3).joined(separator: "；")
    return .commandFailed(detail.isEmpty ? "\(what)（退出码 \(result.status)）" : "\(what)：\(detail)")
}

// MARK: - gh

/// 去哪找 gh、怎么跑它。可注入：测试把一个假 gh 放在 PATH 最前面。
public struct GitHubTool: Sendable {
    /// 找 gh 用的 PATH。GUI 拿不到终端的 PATH，默认用 `guiPATH`。
    public var path: String

    public init(path: String) { self.path = path }

    public static let `default` = GitHubTool(path: NewProjectCommand.guiPATH)

    /// gh 的绝对路径。nil = 没装。
    public var executable: String? {
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/gh"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    var environment: [String: String] {
        [
            "PATH": path,
            // 任何时候都不许 gh 停下来问问题：后台没人能回答。
            "GH_PROMPT_DISABLED": "1",
            "GH_NO_UPDATE_NOTIFIER": "1",
            "GH_SPINNER_DISABLED": "1",
            "NO_COLOR": "1",
        ]
    }

    func run(_ arguments: [String], timeout: TimeInterval = 30) -> Shell.Result? {
        guard let executable else { return nil }
        return Shell.run(executable, arguments, timeout: timeout, environment: environment)
    }
}

public enum GitHubAuth: Equatable, Sendable {
    /// 在 guiPATH 上找不到 gh。
    case notInstalled
    case loggedOut
    case loggedIn(login: String)
    case noPushAccess(login: String, repo: String)
}

public enum GitHubCLI {

    public typealias WebLogin = HubPublisher.WebLogin

    /// `git remote get-url origin` → owner/repo。不是 github.com 的远程返回 nil。
    public static func repoSlug(repository: String, git: GitRunner = .user) -> String? {
        let result = git.read(repository, ["remote", "get-url", "origin"], timeout: 10)
        guard result.succeeded else { return nil }
        return parseRepoSlug(remoteURL: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 认这几种写法：`git@github.com:o/r.git`、`ssh://git@github.com/o/r`、
    /// `https://[user@]github.com/o/r(.git)`。
    public static func parseRepoSlug(remoteURL: String) -> String? {
        var rest = remoteURL
        if let scheme = rest.range(of: "://") {
            rest = String(rest[scheme.upperBound...])
            if let slash = rest.firstIndex(of: "/") {
                var host = String(rest[..<slash])
                if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
                if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
                guard host.lowercased() == "github.com" else { return nil }
                rest = String(rest[rest.index(after: slash)...])
            } else { return nil }
        } else if let colon = rest.firstIndex(of: ":") {
            // scp 写法：[user@]github.com:o/r
            var host = String(rest[..<colon])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            guard host.lowercased() == "github.com" else { return nil }
            rest = String(rest[rest.index(after: colon)...])
        } else {
            return nil
        }
        while rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(4) }
        return ReleaseInput.isRepoSlug(rest) ? rest : nil
    }

    /// gh 登录状态；给了仓库就顺带查有没有 push 权限。
    ///
    /// 查权限那一步要是网络不通、读不到答案，按「已登录」返回 —— 这里没有答案
    /// 不等于没有权限，真没权限的话合并那一步会带着 GitHub 的原话失败。
    /// 只有 GitHub 明确说了 `push: false` 或 404（私有仓看不见）才算没权限。
    public static func auth(repoSlug: String?, gh: GitHubTool = .default) -> GitHubAuth {
        guard let status = gh.run(["auth", "status", "--hostname", "github.com"], timeout: 15) else {
            return .notInstalled
        }
        guard let login = parseAuthStatus(status.stdout + "\n" + status.stderr) else { return .loggedOut }
        guard let repoSlug, ReleaseInput.isRepoSlug(repoSlug) else { return .loggedIn(login: login) }

        let permission = gh.run(["api", "repos/\(repoSlug)", "--jq", ".permissions.push"], timeout: 20)
        let answer = permission?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if permission?.succeeded == true, answer == "false" {
            return .noPushAccess(login: login, repo: repoSlug)
        }
        if let permission, permission.answered, !permission.succeeded,
           (permission.stderr + permission.stdout).contains("HTTP 404") {
            return .noPushAccess(login: login, repo: repoSlug)
        }
        return .loggedIn(login: login)
    }

    /// `gh auth status` 文本 → github.com 上生效的账号。
    ///
    /// 「X Failed to log in to github.com account foo」（token 过期）不算登录。
    public static func parseAuthStatus(_ text: String) -> String? {
        let accounts = GitAccountParser.parse(text).filter { $0.host == "github.com" }
        return (accounts.first(where: \.active) ?? accounts.first)?.login
    }

    /// 浏览器登录。
    ///
    /// 后台跑 `gh auth login --web`，等它打印一次性验证码后立刻返回，
    /// 让界面把码显示出来；gh 继续在后台等用户在浏览器里点授权，`wait()` 等它结束。
    /// token 由 gh 自己存进钥匙串，App 不读也不存。
    ///
    /// gh 发现 stdin 不是终端时不会自己开浏览器，只打印网址（「Open this URL…」），
    /// 那就由我们开；万一它要的是回车（「Press Enter…」），stdin 里已经备好了一个。
    public static func startWebLogin(
        gh: GitHubTool = .default,
        openBrowser: @escaping @Sendable (URL) -> Void = { url in
            _ = Shell.run("/usr/bin/open", [url.absoluteString], timeout: 10)
        }
    ) -> WebLogin? {
        try? beginWebLogin(gh: gh, openBrowser: openBrowser).get()
    }

    /// 同 `startWebLogin`，失败时带上原因（没装 gh / gh 自己报的错）。
    public static func beginWebLogin(
        gh: GitHubTool = .default,
        codeTimeout: TimeInterval = 30,
        loginTimeout: TimeInterval = 900,
        openBrowser: @escaping @Sendable (URL) -> Void = { url in
            _ = Shell.run("/usr/bin/open", [url.absoluteString], timeout: 10)
        }
    ) -> Result<WebLogin, ReleaseError> {
        guard let executable = gh.executable else {
            return .failure(.commandFailed("没找到 gh。先在终端装：brew install gh"))
        }
        var environment = ProcessInfo.processInfo.environment
        environment.merge(gh.environment) { _, new in new }
        let login = WebLogin(spec: .init(
            executable: executable,
            arguments: ["auth", "login", "--hostname", "github.com", "--git-protocol", "https", "--web"],
            environment: environment,
            timeout: loginTimeout,
            standardInput: Data("\n".utf8)
        ))
        login.start()

        guard login.codeArrived.wait(timeout: .now() + codeTimeout) == .success,
              let code = login.snapshot.code else {
            login.cancel()
            let tail = login.snapshot.text.split(separator: "\n").suffix(3).joined(separator: "；")
            return .failure(.commandFailed(tail.isEmpty ? "gh 没给出验证码" : "gh 没给出验证码：\(tail)"))
        }
        // 验证码和「Press Enter to open…」是两行，后一行常常晚几十毫秒才到。
        // 拿到码就判断会以为 gh 不开浏览器，我们再开一次，浏览器弹两个页面。多等一会儿再看。
        let settle = Date().addingTimeInterval(1)
        while Date() < settle, !login.snapshot.text.contains("Press Enter") {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let snapshot = login.snapshot
        let url = snapshot.url ?? URL(string: "https://github.com/login/device")!
        login.finishSetup(code: code, url: url)
        if !snapshot.text.contains("Press Enter") { openBrowser(url) }
        return .success(login)
    }
}

/// 一次进行中的 `gh auth login --web`。
public final class WebLogin: @unchecked Sendable {
    /// 要用户在 GitHub 页面里填的一次性验证码，形如 `ABCD-1234`。
    public private(set) var code: String = ""
    public private(set) var verificationURL = URL(string: "https://github.com/login/device")!

    private var process: StreamingProcess!
    private let lock = NSLock()
    private var buffer = ""
    private var parsedCode: String?
    private var parsedURL: URL?
    private var termination: StreamingProcess.Termination?
    fileprivate let codeArrived = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    fileprivate init(spec: StreamingProcess.Spec) {
        // 输出回调要拿到 self，只能等存储属性都就位之后再建进程。
        process = StreamingProcess(spec) { [weak self] _, data in self?.consume(data) }
    }

    fileprivate struct Snapshot { var text: String; var code: String?; var url: URL? }
    fileprivate var snapshot: Snapshot {
        lock.withLock { Snapshot(text: buffer, code: parsedCode, url: parsedURL) }
    }

    fileprivate func finishSetup(code: String, url: URL) {
        self.code = code
        self.verificationURL = url
    }

    fileprivate func start() {
        let process = self.process!
        Thread.detachNewThread { [self] in
            let result = process.run()
            lock.withLock { termination = result }
            // 没等到验证码进程就退了：别让 startWebLogin 干等到超时。
            codeArrived.signal()
            finished.signal()
        }
    }

    private func consume(_ data: Data) {
        let arrived: Bool = lock.withLock {
            let hadCode = parsedCode != nil
            buffer += Self.stripANSI(String(decoding: data, as: UTF8.self))
            if parsedCode == nil { parsedCode = Self.parseCode(buffer) }
            if parsedURL == nil { parsedURL = Self.parseURL(buffer) }
            return !hadCode && parsedCode != nil
        }
        if arrived { codeArrived.signal() }
    }

    /// 等用户在浏览器里授权完、gh 退出。成功登录返回 true。
    public func wait() -> Bool {
        finished.wait()
        finished.signal()   // 允许多次 wait
        return lock.withLock { termination?.succeeded ?? false }
    }

    public func cancel() { process.cancel() }

    /// gh 原话：「! First copy your one-time code: ABCD-1234」。
    static func parseCode(_ text: String) -> String? {
        guard let range = text.range(of: #"one-time code:\s*([A-Z0-9]{4}-[A-Z0-9]{4})"#, options: .regularExpression)
        else { return nil }
        return String(text[range].suffix(9))
    }

    static func parseURL(_ text: String) -> URL? {
        guard let range = text.range(of: #"https://github\.com/login/device\S*"#, options: .regularExpression)
        else { return nil }
        return URL(string: String(text[range]))
    }

    static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    }
}

// MARK: - PR

public struct PullRequestInfo: Equatable, Sendable {
    public var number: Int
    public var title: String
    /// OPEN / CLOSED / MERGED
    public var state: String
    public var baseRefName: String
    public var headRefName: String
    /// MERGEABLE / CONFLICTING / UNKNOWN
    public var mergeable: String
    /// CLEAN / BLOCKED / BEHIND / DIRTY / UNSTABLE / …
    public var mergeStateStatus: String
    public var isDraft: Bool
    public var checksFailed: Bool
    public var url: String
    /// 合并后在目标分支上的那个提交。没合并时为 nil。用来判断这个 PR 是不是已经在线上。
    public var mergeCommit: String?

    public init(
        number: Int, title: String, state: String, baseRefName: String, headRefName: String,
        mergeable: String, mergeStateStatus: String, isDraft: Bool, checksFailed: Bool, url: String,
        mergeCommit: String? = nil
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.baseRefName = baseRefName
        self.headRefName = headRefName
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.isDraft = isDraft
        self.checksFailed = checksFailed
        self.url = url
        self.mergeCommit = mergeCommit
    }
}

/// 一个 PR 的预检结果。
public struct PRCheck: Equatable, Sendable, Identifiable {
    public var number: Int
    /// 读不到时为 nil。
    public var info: PullRequestInfo?
    /// nil = 可以合；否则是给人看的原因。
    public var problem: String?

    public var passed: Bool { problem == nil }
    public var id: Int { number }
    /// 已经合进目标分支了：不用再合，发布照常走（拉最新代码再发）。
    public var alreadyMerged: Bool { problem == nil && info?.state == "MERGED" }

    public init(number: Int, info: PullRequestInfo?, problem: String?) {
        self.number = number
        self.info = info
        self.problem = problem
    }
}

public struct MergeResult: Equatable, Sendable {
    /// 按顺序已经合进去的。**合了就撤不回**，界面上要写清楚。
    public var merged: [Int]
    /// 第一个失败的 PR 和原因。nil = 全合了。
    public var failedNumber: Int?
    public var failure: String?
    /// 之前就合过了、这次跳过的。
    public var skipped: [Int]

    public var succeeded: Bool { failedNumber == nil }

    public init(merged: [Int], failedNumber: Int? = nil, failure: String? = nil, skipped: [Int] = []) {
        self.merged = merged
        self.failedNumber = failedNumber
        self.failure = failure
        self.skipped = skipped
    }
}

public enum PRBatch {

    static let viewFields = "number,title,state,baseRefName,headRefName,mergeable,mergeStateStatus,isDraft,statusCheckRollup,url,mergeCommit"

    /// 逐个 `gh pr view` 预检。
    ///
    /// GitHub 的 mergeable 是懒算的：刚推过、刚合过别的 PR 之后第一次问常常是 UNKNOWN。
    /// 隔一会儿再问几次；还是 UNKNOWN 才告诉人稍后再试。
    public static func inspect(
        numbers: [Int], repoSlug: String, base expectedBase: String,
        gh: GitHubTool = .default, retries: Int = 3, retryDelay: TimeInterval = 2
    ) -> [PRCheck] {
        guard ReleaseInput.isRepoSlug(repoSlug) else {
            return numbers.map { PRCheck(number: $0, info: nil, problem: "仓库名不合法：\(repoSlug)") }
        }
        return numbers.map { number in
            guard number > 0 else { return PRCheck(number: number, info: nil, problem: "PR 号不合法") }
            var attempt = 0
            while true {
                guard let result = gh.run(
                    ["pr", "view", String(number), "--repo", repoSlug, "--json", viewFields], timeout: 30
                ) else {
                    return PRCheck(number: number, info: nil, problem: "没找到 gh。先在终端装：brew install gh")
                }
                guard result.succeeded, let info = parseView(result.stdout) else {
                    let reason = releaseFailure("读不到", result).message
                    return PRCheck(number: number, info: nil, problem: reason)
                }
                if info.mergeable == "UNKNOWN", info.state == "OPEN", attempt < retries {
                    attempt += 1
                    if retryDelay > 0 { Thread.sleep(forTimeInterval: retryDelay) }
                    continue
                }
                return PRCheck(number: number, info: info, problem: problem(info, expectedBase: expectedBase))
            }
        }
    }

    /// 哪条过不去就说哪条，按「最该先知道的」排。
    static func problem(_ info: PullRequestInfo, expectedBase: String) -> String? {
        switch info.state {
        case "MERGED":
            // 合进的就是要发的分支：不挡。上一次发布失败要重发时，人自然会再填一遍这个号。
            if expectedBase.isEmpty || info.baseRefName == expectedBase { return nil }
            return "已合并到 \(info.baseRefName)，不是 \(expectedBase)"
        case "CLOSED": return "已经关掉了"
        default: break
        }
        if info.isDraft { return "是草稿" }
        if !expectedBase.isEmpty, info.baseRefName != expectedBase {
            return "目标分支是 \(info.baseRefName)，不是 \(expectedBase)"
        }
        if info.mergeable == "CONFLICTING" || info.mergeStateStatus == "DIRTY" { return "有冲突" }
        if info.checksFailed { return "CI 失败" }
        if info.mergeable == "UNKNOWN" { return "GitHub 还在计算能不能合并，稍后再试" }
        if info.mergeStateStatus == "BLOCKED" { return "被分支保护拦着（缺审批或必需的检查没过）" }
        return nil
    }

    private struct View: Decodable {
        var number: Int
        var title: String
        var state: String
        var baseRefName: String
        var headRefName: String
        var mergeable: String?
        var mergeStateStatus: String?
        var isDraft: Bool?
        var statusCheckRollup: [Check]?
        var url: String
        var mergeCommit: Commit?

        struct Commit: Decodable {
            var oid: String
        }

        /// CheckRun 用 conclusion，老式的 StatusContext 用 state。
        struct Check: Decodable {
            var conclusion: String?
            var state: String?
        }
    }

    /// CANCELLED 不算失败：新推送会取消旧的 run，那不代表代码有问题。
    private static let failedConclusions: Set<String> = ["FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED"]
    private static let failedStates: Set<String> = ["FAILURE", "ERROR"]

    static func parseView(_ json: String) -> PullRequestInfo? {
        guard let view = try? JSONDecoder().decode(View.self, from: Data(json.utf8)) else { return nil }
        let failed = (view.statusCheckRollup ?? []).contains { check in
            failedConclusions.contains(check.conclusion ?? "") || failedStates.contains(check.state ?? "")
        }
        return PullRequestInfo(
            number: view.number, title: view.title, state: view.state,
            baseRefName: view.baseRefName, headRefName: view.headRefName,
            mergeable: view.mergeable ?? "UNKNOWN", mergeStateStatus: view.mergeStateStatus ?? "UNKNOWN",
            isDraft: view.isDraft ?? false, checksFailed: failed, url: view.url,
            mergeCommit: view.mergeCommit?.oid
        )
    }

    /// 按顺序 `gh pr merge --merge`，第一个失败就停。
    ///
    /// 用 merge commit 而不是 squash：发布说明靠「Merge pull request #N」这行认 PR，
    /// 现有仓库也一直是这么合的。
    public static func merge(numbers: [Int], repoSlug: String, gh: GitHubTool = .default) -> MergeResult {
        guard ReleaseInput.isRepoSlug(repoSlug) else {
            return MergeResult(merged: [], failedNumber: numbers.first ?? 0, failure: "仓库名不合法：\(repoSlug)")
        }
        var merged: [Int] = []
        var skipped: [Int] = []
        for number in numbers {
            guard number > 0 else {
                return MergeResult(merged: merged, failedNumber: number, failure: "PR 号不合法")
            }
            // 先看一眼：已合并的 gh pr merge 也会返回成功，不先查就会在日志里写成「这次合并了」。
            if state(of: number, repoSlug: repoSlug, gh: gh) == "MERGED" {
                skipped.append(number)
                continue
            }
            guard let result = gh.run(
                ["pr", "merge", String(number), "--repo", repoSlug, "--merge"], timeout: 120
            ) else {
                return MergeResult(merged: merged, failedNumber: number, failure: "没找到 gh")
            }
            guard result.succeeded else {
                // 预检之后、点发布之前别人合了，或者本来就是填了个已合并的号：不算失败，跳过。
                if state(of: number, repoSlug: repoSlug, gh: gh) == "MERGED" {
                    skipped.append(number)
                    continue
                }
                return MergeResult(merged: merged, failedNumber: number, failure: releaseFailure("合并失败", result).message,
                                   skipped: skipped)
            }
            merged.append(number)
        }
        return MergeResult(merged: merged, skipped: skipped)
    }

    private static func state(of number: Int, repoSlug: String, gh: GitHubTool) -> String? {
        guard let result = gh.run(["pr", "view", String(number), "--repo", repoSlug, "--json", "state"], timeout: 30),
              result.succeeded,
              let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
        else { return nil }
        return object["state"] as? String
    }
}
