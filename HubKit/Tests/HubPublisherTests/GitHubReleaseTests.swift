import Foundation
import XCTest
@testable import HubPublisher

/// 一个放假 gh 的目录。真 gh 一次都不许碰：它会联网、会动用户的登录状态。
private struct FakeGH {
    let bin: URL

    init() throws {
        bin = FileManager.default.temporaryDirectory.appendingPathComponent("fake-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    /// 只有假 gh 所在目录 + 系统目录，确保找不到 /usr/local/bin 里的真 gh。
    var tool: GitHubTool { GitHubTool(path: bin.path + ":/usr/bin:/bin") }

    var log: String { (try? String(contentsOf: bin.appendingPathComponent("calls.log"), encoding: .utf8)) ?? "" }

    /// body 里拿得到 $@；每次调用都记一行参数，方便断言调了什么。
    func install(_ body: String) throws {
        let path = bin.appendingPathComponent("gh").path
        let script = "#!/bin/sh\necho \"$@\" >> '\(bin.path)/calls.log'\n\(body)\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func remove() { try? FileManager.default.removeItem(at: bin) }
}

private let loggedInStatus = """
github.com
  ✓ Logged in to github.com account other-bot (keyring)
  - Active account: false
  - Git operations protocol: https
  - Token: gho_************************************

  ✓ Logged in to github.com account anjiacm (keyring)
  - Active account: true
  - Git operations protocol: https
  - Token: gho_************************************
  - Token scopes: 'gist', 'read:org', 'repo', 'workflow'
"""

private func prJSON(
    _ number: Int, state: String = "OPEN", base: String = "release", mergeable: String = "MERGEABLE",
    mergeState: String = "CLEAN", draft: Bool = false, checks: String = "[]"
) -> String {
    """
    {"number":\(number),"title":"PR \(number) 标题","state":"\(state)","baseRefName":"\(base)",\
    "headRefName":"feat/x\(number)","mergeable":"\(mergeable)","mergeStateStatus":"\(mergeState)",\
    "isDraft":\(draft),"statusCheckRollup":\(checks),"url":"https://github.com/o/r/pull/\(number)"}
    """
}

final class GitHubCLITests: XCTestCase {

    private var gh: FakeGH!

    override func setUpWithError() throws { gh = try FakeGH() }
    override func tearDown() { gh.remove() }

    func testRepoSlugAcceptsEveryRemoteSpelling() {
        let cases: [(String, String?)] = [
            ("git@github.com:acme-dev/erp-admin.git", "acme-dev/erp-admin"),
            ("ssh://git@github.com/acme-dev/erp-admin.git", "acme-dev/erp-admin"),
            ("https://github.com/acme-dev/erp-admin.git", "acme-dev/erp-admin"),
            ("https://x-access-token@github.com/o/r", "o/r"),
            ("https://github.com/o/r/", "o/r"),
            ("https://gitlab.com/o/r.git", nil),
            ("git@gitlab.com:o/r.git", nil),
            ("/srv/repos/r.git", nil),
            ("https://github.com/o/r/extra", nil),
            ("https://github.com/-o/r", nil),
        ]
        for (url, expected) in cases {
            XCTAssertEqual(GitHubCLI.parseRepoSlug(remoteURL: url), expected, url)
        }
    }

    func testRepoSlugReadsOrigin() throws {
        let fixture = try GitFixture()
        defer { fixture.remove() }
        let work = try fixture.makeRepository()
        XCTAssertNil(GitHubCLI.repoSlug(repository: work), "本地裸仓不是 GitHub")
        try fixture.git(work, "remote", "set-url", "origin", "git@github.com:o/r.git")
        XCTAssertEqual(GitHubCLI.repoSlug(repository: work), "o/r")
    }

    func testAuthWhenGhIsMissing() {
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/r", gh: gh.tool), .notInstalled)
    }

    func testAuthLoggedOut() throws {
        try gh.install("""
        echo 'You are not logged into any GitHub hosts. To log in, run: gh auth login' >&2
        exit 1
        """)
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/r", gh: gh.tool), .loggedOut)
    }

    func testExpiredTokenCountsAsLoggedOut() throws {
        try gh.install("""
        cat >&2 <<'EOF'
        github.com
          X Failed to log in to github.com account anjiacm (keyring)
          - Active account: true
          - The token in keyring is invalid.
        EOF
        exit 1
        """)
        XCTAssertEqual(GitHubCLI.auth(repoSlug: nil, gh: gh.tool), .loggedOut)
    }

    func testAuthPicksActiveAccountAndChecksPush() throws {
        try gh.install("""
        case "$1" in
          auth) cat <<'EOF'
        \(loggedInStatus)
        EOF
          ;;
          api) [ "$2" = "repos/o/r" ] && echo true || echo false ;;
        esac
        """)
        XCTAssertEqual(GitHubCLI.auth(repoSlug: nil, gh: gh.tool), .loggedIn(login: "anjiacm"))
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/r", gh: gh.tool), .loggedIn(login: "anjiacm"))
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/other", gh: gh.tool), .noPushAccess(login: "anjiacm", repo: "o/other"))
        XCTAssertTrue(gh.log.contains("api repos/o/r --jq .permissions.push"))
    }

    func testAuthTreatsInvisibleRepoAsNoAccessButNetworkErrorAsUnknown() throws {
        try gh.install("""
        case "$1" in
          auth) echo '  ✓ Logged in to github.com account anjiacm (keyring)'; echo '  - Active account: true' ;;
          api) if [ "$2" = "repos/o/hidden" ]; then echo 'gh: Not Found (HTTP 404)' >&2; else echo 'error connecting to api.github.com' >&2; fi; exit 1 ;;
        esac
        """)
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/hidden", gh: gh.tool), .noPushAccess(login: "anjiacm", repo: "o/hidden"))
        XCTAssertEqual(GitHubCLI.auth(repoSlug: "o/r", gh: gh.tool), .loggedIn(login: "anjiacm"), "没答案不等于没权限")
    }

    func testWebLoginShowsCodeOpensBrowserAndWaits() throws {
        // 模拟 gh 在非终端下的行为：打印码和网址，等「授权」完成后退出。
        let gate = gh.bin.appendingPathComponent("approved").path
        try gh.install("""
        echo '! First copy your one-time code: AB12-CD34' >&2
        echo 'Open this URL to continue in your web browser: https://github.com/login/device' >&2
        while [ ! -f '\(gate)' ]; do sleep 0.05; done
        echo '✓ Authentication complete.' >&2
        """)
        let opened = OpenedURLs()
        let result = GitHubCLI.beginWebLogin(gh: gh.tool, codeTimeout: 10) { opened.add($0) }
        let login = try result.get()
        XCTAssertEqual(login.code, "AB12-CD34")
        XCTAssertEqual(login.verificationURL.absoluteString, "https://github.com/login/device")
        XCTAssertEqual(opened.all, [URL(string: "https://github.com/login/device")!])
        XCTAssertTrue(gh.log.contains("auth login --hostname github.com --git-protocol https --web"))

        FileManager.default.createFile(atPath: gate, contents: nil)
        XCTAssertTrue(login.wait())
        XCTAssertTrue(login.wait(), "可以多次 wait")
    }

    func testWebLoginLeavesBrowserToGhWhenItAsksForEnter() throws {
        try gh.install("""
        printf '\\033[33m!\\033[0m First copy your one-time code: \\033[1mWXYZ-9876\\033[0m\\n' >&2
        printf 'Press Enter to open https://github.com/login/device in your browser... ' >&2
        read line
        exit 0
        """)
        let opened = OpenedURLs()
        let login = try GitHubCLI.beginWebLogin(gh: gh.tool, codeTimeout: 10) { opened.add($0) }.get()
        XCTAssertEqual(login.code, "WXYZ-9876", "颜色码要剥掉")
        XCTAssertTrue(login.wait(), "stdin 里备好的回车让它走下去")
        XCTAssertEqual(opened.all, [])
    }

    func testWebLoginFailsFastWhenGhExitsWithoutCode() throws {
        try gh.install("echo 'error: something broke' >&2; exit 1")
        let started = Date()
        let result = GitHubCLI.beginWebLogin(gh: gh.tool, codeTimeout: 20) { _ in }
        guard case .failure(let error) = result else { return XCTFail("应当失败") }
        XCTAssertTrue(error.message.contains("something broke"), error.message)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "进程退了就别等满超时")
    }

    func testWebLoginCancel() throws {
        try gh.install("echo 'First copy your one-time code: AAAA-BBBB' >&2; sleep 30")
        let login = try XCTUnwrap(GitHubCLI.startWebLogin(gh: gh.tool) { _ in })
        login.cancel()
        XCTAssertFalse(login.wait())
    }
}

private final class OpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ url: URL) { lock.withLock { urls.append(url) } }
    var all: [URL] { lock.withLock { urls } }
}

final class PRBatchTests: XCTestCase {

    private var gh: FakeGH!

    override func setUpWithError() throws { gh = try FakeGH() }
    override func tearDown() { gh.remove() }

    func testInspectReportsEachProblem() throws {
        let failing = #"[{"__typename":"CheckRun","conclusion":"SUCCESS"},{"__typename":"CheckRun","conclusion":"FAILURE"}]"#
        let cancelled = #"[{"__typename":"CheckRun","conclusion":"CANCELLED"},{"__typename":"StatusContext","state":"SUCCESS"}]"#
        let statusError = #"[{"__typename":"StatusContext","state":"ERROR"}]"#
        try gh.install("""
        case "$3" in
          1) cat <<'EOF'
        \(prJSON(1, checks: cancelled))
        EOF
        ;;
          2) cat <<'EOF'
        \(prJSON(2, state: "MERGED"))
        EOF
        ;;
          3) cat <<'EOF'
        \(prJSON(3, base: "main"))
        EOF
        ;;
          4) cat <<'EOF'
        \(prJSON(4, mergeable: "CONFLICTING", mergeState: "DIRTY"))
        EOF
        ;;
          5) cat <<'EOF'
        \(prJSON(5, checks: failing))
        EOF
        ;;
          6) cat <<'EOF'
        \(prJSON(6, mergeState: "DRAFT", draft: true))
        EOF
        ;;
          7) cat <<'EOF'
        \(prJSON(7, checks: statusError))
        EOF
        ;;
          8) cat <<'EOF'
        \(prJSON(8, mergeState: "BLOCKED"))
        EOF
        ;;
          *) echo 'GraphQL: Could not resolve to a PullRequest with the number of 9. (repository.pullRequest)' >&2; exit 1 ;;
        esac
        """)
        let checks = PRBatch.inspect(
            numbers: [1, 2, 3, 4, 5, 6, 7, 8, 9], repoSlug: "o/r", base: "release", gh: gh.tool, retryDelay: 0
        )
        XCTAssertEqual(checks.map(\.number), [1, 2, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertNil(checks[0].problem, "CANCELLED 不算 CI 失败")
        XCTAssertEqual(checks[0].info?.title, "PR 1 标题")
        XCTAssertEqual(checks[0].info?.headRefName, "feat/x1")
        XCTAssertNil(checks[1].problem, "已合进目标分支的不挡发布")
        XCTAssertTrue(checks[1].alreadyMerged)
        XCTAssertFalse(checks[0].alreadyMerged)
        XCTAssertEqual(checks[2].problem, "目标分支是 main，不是 release")
        XCTAssertEqual(checks[3].problem, "有冲突")
        XCTAssertEqual(checks[4].problem, "CI 失败")
        XCTAssertEqual(checks[5].problem, "是草稿")
        XCTAssertEqual(checks[6].problem, "CI 失败")
        XCTAssertEqual(checks[7].problem?.contains("分支保护"), true)
        XCTAssertNil(checks[8].info)
        XCTAssertEqual(checks[8].problem?.hasPrefix("读不到："), true, checks[8].problem ?? "")
        XCTAssertTrue(checks[8].problem?.contains("Could not resolve") == true)
        XCTAssertTrue(gh.log.contains("pr view 1 --repo o/r --json \(PRBatch.viewFields)"))
    }

    /// GitHub 懒算 mergeable：第一次问是 UNKNOWN，再问就有了。
    func testInspectRetriesUnknownMergeable() throws {
        let counter = gh.bin.appendingPathComponent("count").path
        try gh.install("""
        n=$(cat '\(counter)' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '\(counter)'
        if [ "$3" = 1 ] && [ $n -ge 3 ]; then cat <<'EOF'
        \(prJSON(1))
        EOF
        else cat <<'EOF'
        \(prJSON(Int(1), mergeable: "UNKNOWN", mergeState: "UNKNOWN"))
        EOF
        fi
        """)
        let first = PRBatch.inspect(numbers: [1], repoSlug: "o/r", base: "release", gh: gh.tool, retries: 3, retryDelay: 0)
        XCTAssertNil(first[0].problem)
        XCTAssertEqual(first[0].info?.mergeable, "MERGEABLE")

        // 一直 UNKNOWN（号不是 1）：问满次数后说稍后再试。
        let stuck = PRBatch.inspect(numbers: [2], repoSlug: "o/r", base: "release", gh: gh.tool, retries: 2, retryDelay: 0)
        XCTAssertEqual(stuck[0].problem, "GitHub 还在计算能不能合并，稍后再试")
    }

    func testInspectRejectsBadSlugWithoutRunningGh() throws {
        try gh.install("exit 0")
        let checks = PRBatch.inspect(numbers: [1], repoSlug: "--upload-pack=x", base: "", gh: gh.tool)
        XCTAssertNotNil(checks[0].problem)
        XCTAssertEqual(gh.log, "")
    }

    func testMergedIntoOtherBranchStillBlocks() {
        let info = PRBatch.parseView(prJSON(5, state: "MERGED", base: "main"))!
        XCTAssertEqual(PRBatch.problem(info, expectedBase: "release"), "已合并到 main，不是 release")
    }

    func testParseViewReadsMergeCommit() {
        let json = String(prJSON(5, state: "MERGED").dropLast())
            + ",\"mergeCommit\":{\"oid\":\"1596fc3acd2c784de9b91585c63a31ed8b1210db\"}}"
        XCTAssertEqual(PRBatch.parseView(json)?.mergeCommit, "1596fc3acd2c784de9b91585c63a31ed8b1210db")
        XCTAssertNil(PRBatch.parseView(prJSON(6))?.mergeCommit, "没合并时 gh 给 null 或不给")
        XCTAssertNil(PRBatch.parseView(String(prJSON(7).dropLast()) + ",\"mergeCommit\":null}")?.mergeCommit)
    }

    /// 已经合过的号：先查状态，MERGED 就跳过，接着合后面的。
    func testMergeSkipsAlreadyMerged() throws {
        try gh.install("""
        if [ "$1" = view ] || [ "$2" = view ]; then
          if [ "$3" = 332 ]; then echo '{"state":"MERGED"}'; else echo '{"state":"OPEN"}'; fi; exit 0
        fi
        if [ "$3" = 332 ]; then echo 'X Pull request o/r#332 was already merged' >&2; exit 1; fi
        echo "✓ Merged pull request o/r#$3"
        """)
        let result = PRBatch.merge(numbers: [332, 333], repoSlug: "o/r", gh: gh.tool)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.merged, [333])
        XCTAssertEqual(result.skipped, [332])
        XCTAssertFalse(gh.log.contains("pr merge 332"), "已合并的不再调 gh pr merge")
    }

    func testMergeStopsAtFirstFailure() throws {
        try gh.install("""
        if [ "$3" = 12 ]; then echo 'X Pull request o/r#12 is not mergeable: the merge commit cannot be cleanly created.' >&2; exit 1; fi
        echo "✓ Merged pull request o/r#$3"
        """)
        let result = PRBatch.merge(numbers: [11, 12, 13], repoSlug: "o/r", gh: gh.tool)
        XCTAssertEqual(result.merged, [11])
        XCTAssertEqual(result.failedNumber, 12)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.failure?.contains("not mergeable") == true, result.failure ?? "")
        XCTAssertTrue(gh.log.contains("pr merge 11 --repo o/r --merge"))
        XCTAssertFalse(gh.log.contains("pr merge 13"), "失败之后不再往下合")

        let all = PRBatch.merge(numbers: [21, 22], repoSlug: "o/r", gh: gh.tool)
        XCTAssertEqual(all, MergeResult(merged: [21, 22]))
    }
}

final class ReleaseTaggerTests: XCTestCase {

    private var fixture: GitFixture!
    /// 打标签要署名。给一份临时全局配置，不依赖、也不碰这台机器的 ~/.gitconfig。
    private var git: GitRunner!

    override func setUpWithError() throws {
        fixture = try GitFixture()
        let config = fixture.path("gitconfig")
        try "[user]\n\tname = t\n\temail = t@t\n[tag]\n\tgpgSign = false\n"
            .write(toFile: config, atomically: true, encoding: .utf8)
        git = GitRunner(extraEnvironment: ["GIT_CONFIG_GLOBAL": config])
    }

    override func tearDown() { fixture.remove() }

    func testParsePRNumbers() {
        XCTAssertEqual(ReleaseTagger.parsePRNumbers("321, 322 #323"), [321, 322, 323])
        XCTAssertEqual(ReleaseTagger.parsePRNumbers("322，321、322\n#321"), [322, 321])
        XCTAssertEqual(
            ReleaseTagger.parsePRNumbers("https://github.com/org-2024/repo9/pull/55 和 https://github.com/o/r/pull/56/files"),
            [55, 56], "owner / 仓库名里的数字不算"
        )
        XCTAssertEqual(ReleaseTagger.parsePRNumbers("PR#7 pr 8，合 #9."), [7, 8, 9])
        XCTAssertEqual(ReleaseTagger.parsePRNumbers("0, -3, abc4, v2.161.0, 99999999999999999999999"), [])
        XCTAssertEqual(ReleaseTagger.parsePRNumbers(""), [])
    }

    func testNextTagFromFormat() {
        let tags = ["hj_v2.161.0", "hj_v2.164.0", "hj_v2.99.0", "hj_v2.165.1", "v1.0.0", "hj_v2.x.0"]
        // 165 这个号已经被手动补丁版本 165.1 用过了，再给 165.0 就成了先有 .1 后有 .0。
        XCTAssertEqual(ReleaseTagger.nextTag(format: "hj_v2.{n}.0", existing: tags), "hj_v2.166.0")
        XCTAssertEqual(ReleaseTagger.nextTag(format: "rel-{n}", existing: tags), "rel-1", "一个都没有从 1 开始")
        XCTAssertNil(ReleaseTagger.nextTag(format: "", existing: tags))
        XCTAssertNotNil(ReleaseTagger.formatProblem("v{n}.{n}"))
        XCTAssertNotNil(ReleaseTagger.formatProblem("v1.0"))
        XCTAssertNotNil(ReleaseTagger.formatProblem("-v{n}"))
        XCTAssertNotNil(ReleaseTagger.formatProblem("v {n}"))
        XCTAssertNil(ReleaseTagger.formatProblem("hj_v2.{n}.0"))
    }

    func testSuggestFormat() {
        XCTAssertEqual(ReleaseTagger.suggestFormat(newestFirst: ["hj_v2.163.0", "hj_v2.162.0", "hj_v2.161.0"]), "hj_v2.{n}.0")
        XCTAssertEqual(ReleaseTagger.suggestFormat(newestFirst: ["v1.2.3"]), "v1.2.{n}")
        XCTAssertEqual(ReleaseTagger.suggestFormat(newestFirst: ["v1.3.0", "nightly", "v1.2.0"]), "v1.{n}.0")
        XCTAssertNil(ReleaseTagger.suggestFormat(newestFirst: ["latest"]))
        XCTAssertNil(ReleaseTagger.suggestFormat(newestFirst: []))
    }

    func testNextTagAndSuggestionReadRealTags() throws {
        let work = try fixture.makeRepository()
        XCTAssertEqual(ReleaseTagger.nextTag(format: "hj_v2.{n}.0", repository: work, git: git), "hj_v2.1.0")
        XCTAssertNil(ReleaseTagger.suggestFormat(repository: work, git: git))
        try fixture.git(work, "tag", "-a", "hj_v2.161.0", "-m", "a")
        try fixture.git(work, "tag", "-a", "hj_v2.162.0", "-m", "b")
        XCTAssertEqual(ReleaseTagger.nextTag(format: "hj_v2.{n}.0", repository: work, git: git), "hj_v2.163.0")
        XCTAssertEqual(ReleaseTagger.suggestFormat(repository: work, git: git), "hj_v2.{n}.0")
    }

    /// 「这个 PR 是不是已经在线上」靠 merge-base --is-ancestor：早于或等于线上那个提交才算。
    func testIncludedInDeployedCommit() throws {
        let work = try fixture.makeRepository()
        let deployed = try fixture.git(work, "rev-parse", "HEAD")
        try fixture.git(work, "commit", "-q", "--allow-empty", "-m", "later")
        let later = try fixture.git(work, "rev-parse", "HEAD")
        XCTAssertEqual(ReleaseTagger.isIncluded(deployed, in: deployed, repository: work, git: git), true, "同一个提交算已上线")
        XCTAssertEqual(ReleaseTagger.isIncluded(deployed, in: later, repository: work, git: git), true)
        XCTAssertEqual(ReleaseTagger.isIncluded(later, in: deployed, repository: work, git: git), false)
        XCTAssertNil(
            ReleaseTagger.isIncluded(String(repeating: "a", count: 40), in: deployed, repository: work, git: git),
            "本地没有的提交是「不知道」，不能当成没上线或已上线"
        )
        XCTAssertNil(ReleaseTagger.isIncluded("--all", in: deployed, repository: work, git: git))
        XCTAssertEqual(ReleaseTagger.commitsAhead(of: deployed, head: later, repository: work, git: git), 1)
        XCTAssertEqual(ReleaseTagger.commitsAhead(of: later, head: later, repository: work, git: git), 0)
    }

    func testMergedPRsBetweenTags() throws {
        let work = try fixture.makeRepository()
        try fixture.git(work, "tag", "-a", "v1", "-m", "v1")
        for (number, branch, title) in [(321, "feat/a", "加 A"), (322, "feat/pc-todo-dismiss", "PC 待办可关闭")] {
            try fixture.git(work, "checkout", "-q", "-b", branch, "main")
            try fixture.write(branch, to: "\(number).txt", in: work)
            try fixture.git(work, "add", ".")
            try fixture.git(work, "commit", "-m", "work on \(number)")
            try fixture.git(work, "checkout", "-q", "main")
            try fixture.git(work, "merge", "--no-ff", branch, "-m",
                            "Merge pull request #\(number) from acme-dev/\(branch)\n\n\(title)")
        }
        // squash 合的 + 没有 PR 的直接提交
        try fixture.write("s", to: "s.txt", in: work)
        try fixture.git(work, "add", ".")
        try fixture.git(work, "commit", "-m", "修登录页 (#323)")
        try fixture.write("d", to: "d.txt", in: work)
        try fixture.git(work, "add", ".")
        try fixture.git(work, "commit", "-m", "chore: bump")
        let head = try fixture.git(work, "rev-parse", "HEAD")

        let prs = ReleaseTagger.mergedPRs(repository: work, from: "v1", to: head, git: git)
        XCTAssertEqual(prs, [
            MergedPR(number: 321, title: "加 A"),
            MergedPR(number: 322, title: "PC 待办可关闭"),
            MergedPR(number: 323, title: "修登录页"),
        ], "旧的在前；分支上的普通提交不算")
        XCTAssertEqual(ReleaseTagger.tagMessage(prs), "PR#321 加 A；PR#322 PC 待办可关闭；PR#323 修登录页")
        XCTAssertEqual(ReleaseTagger.mergedPRs(repository: work, from: nil, to: head, git: git).count, 3)
        XCTAssertEqual(ReleaseTagger.mergedPRs(repository: work, from: "--all", to: head, git: git), [])
    }

    func testMergeWithoutBodyFallsBackToBranch() {
        let log = "Merge pull request #9 from o/feat/x\u{1F}\n\u{1E}\n"
        XCTAssertEqual(ReleaseTagger.parseLog(log), [MergedPR(number: 9, title: "o/feat/x")])
    }

    /// fetch → 打标签 → 推送，全程走本地裸仓，不碰网络。
    func testFetchTagAndPush() throws {
        let work = try fixture.makeRepository()
        // 别人往远程推了一个新提交。
        let other = fixture.path("other")
        try fixture.git(fixture.root.path, "clone", fixture.path("app-remote.git"), other)
        try fixture.write("new", to: "new.txt", in: other)
        try fixture.git(other, "add", ".")
        try fixture.git(other, "commit", "-m", "remote change")
        try fixture.git(other, "push", "origin", "HEAD:main")
        let remoteHead = try fixture.git(other, "rev-parse", "HEAD")

        let sha = try ReleaseTagger.fetch(repository: work, branch: "main", git: git).get()
        XCTAssertEqual(sha, remoteHead)

        try ReleaseTagger.tag(repository: work, name: "hj_v2.1.0", commit: sha, message: "PR#1 第一", git: git).get()
        let remoteTags = try fixture.git(fixture.path("app-remote.git"), "tag", "-l", "-n1")
        XCTAssertTrue(remoteTags.contains("hj_v2.1.0"))
        XCTAssertTrue(remoteTags.contains("PR#1 第一"))
        XCTAssertEqual(try fixture.git(work, "cat-file", "-t", "hj_v2.1.0"), "tag", "要附注标签")
        XCTAssertEqual(try fixture.git(work, "rev-parse", "hj_v2.1.0^{commit}"), sha)

        XCTAssertEqual(
            ReleaseTagger.tag(repository: work, name: "hj_v2.1.0", commit: sha, message: "x", git: git).failureValue,
            .tagExists("hj_v2.1.0")
        )
        // 远程有、本地没有（别人打的）也要拒。
        try fixture.git(other, "fetch", "--tags")
        try fixture.git(other, "tag", "-a", "hj_v2.2.0", "-m", "x")
        try fixture.git(other, "push", "origin", "hj_v2.2.0")
        XCTAssertEqual(
            ReleaseTagger.tag(repository: work, name: "hj_v2.2.0", commit: sha, message: "x", git: git).failureValue,
            .tagExists("hj_v2.2.0")
        )

        // fetch 带回远程的标签，下一个版本号就算得对。
        _ = try ReleaseTagger.fetch(repository: work, branch: "main", git: git).get()
        XCTAssertEqual(ReleaseTagger.nextTag(format: "hj_v2.{n}.0", repository: work, git: git), "hj_v2.3.0")
    }

    func testFailedPushRemovesLocalTag() throws {
        let work = try fixture.makeRepository()
        let sha = try fixture.git(work, "rev-parse", "HEAD")
        // ls-remote 能过、push 被拒：用远程的 pre-receive 钩子拒收。
        let hook = fixture.path("app-remote.git") + "/hooks/pre-receive"
        try "#!/bin/sh\necho 'denied by hook' >&2\nexit 1\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)

        let result = ReleaseTagger.tag(repository: work, name: "v9", commit: sha, message: "m", git: git)
        guard case .failure(.commandFailed(let message)) = result else { return XCTFail("应当推送失败") }
        XCTAssertTrue(message.contains("推送标签失败"), message)
        XCTAssertThrowsError(try fixture.git(work, "rev-parse", "-q", "--verify", "refs/tags/v9"), "本地标签要删掉")
    }

    func testRejectsUnsafeInput() throws {
        let work = try fixture.makeRepository()
        let sha = try fixture.git(work, "rev-parse", "HEAD")
        for bad in ["--force", "-d", "a..b", "a b", "x.lock", "", "a;rm"] {
            XCTAssertEqual(
                ReleaseTagger.tag(repository: work, name: bad, commit: sha, message: "m", git: git).failureValue,
                .invalidInput("标签名不合法：\(bad)"), bad
            )
        }
        XCTAssertNotNil(ReleaseTagger.tag(repository: work, name: "v1", commit: "--all", message: "m", git: git).failureValue)
        XCTAssertNotNil(ReleaseTagger.fetch(repository: work, branch: "--upload-pack=touch /tmp/x", git: git).failureValue)
        XCTAssertNotNil(ReleaseTagger.checkout(repository: work, commit: "-f", git: git).failureValue)
        XCTAssertTrue(ReleaseInput.isSafeRefName("feat/pc-todo-dismiss"))
        XCTAssertTrue(ReleaseInput.isSafeRefName("hj_v2.164.0"))
    }

    func testCheckoutOnlyWhenClean() throws {
        let work = try fixture.makeRepository()
        let first = try fixture.git(work, "rev-parse", "HEAD")
        try fixture.write("two", to: "hello.txt", in: work)
        try fixture.git(work, "commit", "-am", "two")

        try fixture.write("dirty", to: "hello.txt", in: work)
        XCTAssertEqual(ReleaseTagger.checkout(repository: work, commit: first, git: git).failureValue, .dirtyWorkingTree)
        try fixture.git(work, "checkout", "--", "hello.txt")

        try fixture.write("untracked", to: "scratch.txt", in: work)
        try ReleaseTagger.checkout(repository: work, commit: first, git: git).get()
        XCTAssertEqual(try fixture.git(work, "rev-parse", "HEAD"), first)
        XCTAssertEqual(try fixture.git(work, "rev-parse", "--abbrev-ref", "HEAD"), "HEAD", "分离 HEAD")
    }

    func testConfigWithoutTagFormatStillDecodes() throws {
        let old = #"{"engine":"claude","buildMode":"local","remotePath":"/srv/app","healthCheckURL":"","notes":"","skills":["a"]}"#
        let config = try JSONDecoder().decode(ProjectPublishConfig.self, from: Data(old.utf8))
        XCTAssertEqual(config.tagFormat, "")
        XCTAssertEqual(config.skills, ["a"])

        var updated = config
        updated.tagFormat = "hj_v2.{n}.0"
        let roundTrip = try JSONDecoder().decode(ProjectPublishConfig.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(roundTrip.tagFormat, "hj_v2.{n}.0")
    }

    /// 「上一个」是格式对得上的最大号，不是当前提交 describe 出来的那个；人改的名字要校验。
    func testTagStateLatestAndValidation() {
        let tags = ["hj_v2.164.0", "hj_v2.166.0", "hj_v2.99.0", "v1.0.0", "hj_v2.165.0"]
        let state = ReleaseTagger.tagState(format: "hj_v2.{n}.0", existing: tags)
        XCTAssertEqual(state.next, "hj_v2.167.0")
        XCTAssertEqual(state.latest, "hj_v2.166.0")
        XCTAssertNil(state.problem(with: "hj_v2.167.0"))
        XCTAssertNil(state.problem(with: "hj_v2.167.1-hotfix"))
        XCTAssertEqual(state.problem(with: "hj_v2.166.0"), "hj_v2.166.0 已经有了，换一个")
        XCTAssertEqual(state.problem(with: "  "), "标签不能空着")
        XCTAssertNotNil(state.problem(with: "bad tag;rm"))
        XCTAssertNil(ReleaseTagger.tagState(format: "v{n}", existing: []).latest)
    }

    /// 手动打的补丁版本 hj_v2.169.1 也算：「上一个」是它，下一个仍是 170.0；有 170.1 没有 170.0 时跳到 171。
    func testPatchTagsCountInFamily() {
        let state = ReleaseTagger.tagState(format: "hj_v2.{n}.0", existing: ["hj_v2.168.0", "hj_v2.169.0", "hj_v2.169.1", "hj_v2.99.3", "v1.0.0", "hj_v2.170-rc"])
        XCTAssertEqual(state.latest, "hj_v2.169.1")
        XCTAssertEqual(state.next, "hj_v2.170.0")
        XCTAssertEqual(ReleaseTagger.tagState(format: "hj_v2.{n}.0", existing: ["hj_v2.170.1"]).next, "hj_v2.171.0")
    }

    /// 远程的标签也算进来：别人在别的机器上打了 hj_v2.170.0、本地没 fetch，下一个也得是 171。
    func testRemoteTagsCountTowardNext() {
        let remote = ReleaseTagger.parseRemoteTags("""
        3d35228ff05814d41dc16f8f3e5280aad6f00571\trefs/tags/hj_v2.169.0
        ab4ee7d000000000000000000000000000000000\trefs/tags/hj_v2.170.0
        """)
        XCTAssertEqual(remote, ["hj_v2.169.0", "hj_v2.170.0"])
        let state = ReleaseTagger.tagState(format: "hj_v2.{n}.0", existing: ["hj_v2.169.0"] + remote)
        XCTAssertEqual(state.next, "hj_v2.171.0")
        XCTAssertEqual(state.problem(with: "hj_v2.170.0"), "hj_v2.170.0 已经有了，换一个")
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

final class GitHubDeploymentsTests: XCTestCase {
    private var gh: FakeGH!

    override func setUpWithError() throws { gh = try FakeGH() }
    override func tearDown() { gh.remove() }

    static let listJSON = """
    {"data":{"repository":{"deployments":{"nodes":[
      {"databaseId":3,"environment":"prod-kr","commitOid":"cccccccccccccccccccccccccccccccccccccccc","createdAt":"2026-12-01T08:00:00Z",
       "description":"Hub：v1.3.0 上线到 prod-kr","ref":{"name":"v1.3.0"},"creator":{"login":"bob"},
       "latestStatus":{"state":"FAILURE","description":"Hub：v1.3.0 失败：第 2 步失败。已自动回滚","createdAt":"2026-12-01T08:05:00Z"}},
      {"databaseId":2,"environment":"prod-kr","commitOid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","createdAt":"2026-11-30T08:00:00Z",
       "description":"Hub：v1.2.0 上线到 prod-kr","ref":{"name":"v1.2.0"},"creator":{"login":"alice"},
       "latestStatus":{"state":"SUCCESS","description":"","createdAt":"2026-11-30T08:03:00Z"}},
      {"databaseId":1,"environment":"prod-kr","commitOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","createdAt":"2026-11-20T08:00:00Z",
       "description":"deploy","ref":null,"creator":{"login":"ci"},"latestStatus":{"state":"INACTIVE","description":"","createdAt":"2026-11-30T08:03:00Z"}},
      {"databaseId":0,"environment":"staging","commitOid":"dddddddddddddddddddddddddddddddddddddddd","createdAt":"2026-12-01T09:00:00Z",
       "description":"Hub：x","ref":{"name":"v1.3.0"},"creator":null,"latestStatus":null}
    ]}}}}
    """

    func testParseListAndPickLive() throws {
        let entries = try XCTUnwrap(GitHubDeployments.parseList(Self.listJSON))
        XCTAssertEqual(entries.map(\.id), [3, 2, 1, 0])
        XCTAssertEqual(entries[0].state, "FAILURE")
        XCTAssertEqual(entries[0].detail, "v1.3.0 失败：第 2 步失败。已自动回滚", "状态说明比创建时的新，去掉 Hub 前缀")
        XCTAssertEqual(entries[1].detail, "v1.2.0 上线到 prod-kr", "状态说明为空退回创建时的")
        XCTAssertEqual(entries[2].ref, "aaaaaaa", "标签删了用短提交号")
        XCTAssertFalse(entries[2].fromHub)
        XCTAssertNil(entries[3].state)

        let live = GitHubDeployments.liveByEnvironment(entries)
        XCTAssertEqual(live["prod-kr"]?.ref, "v1.2.0", "失败的不算，取最新一次成功")
        XCTAssertNil(live["staging"], "还没结论的不算线上")
    }

    func testListRunsGraphQLWithSplitSlug() throws {
        try gh.install("echo '\(Self.listJSON.replacingOccurrences(of: "\n", with: ""))'")
        let entries = try GitHubDeployments.list(repoSlug: "acme-dev/app", gh: gh.tool).get()
        XCTAssertEqual(entries.count, 4)
        XCTAssertTrue(gh.log.contains("owner=acme-dev"))
        XCTAssertTrue(gh.log.contains("name=app"))
    }

    func testRejectsBadInputWithoutRunningGh() throws {
        try gh.install("exit 0")
        XCTAssertThrowsError(try GitHubDeployments.start(repoSlug: "bad", ref: "v1", environment: "e", description: "d", gh: gh.tool).get())
        XCTAssertThrowsError(try GitHubDeployments.start(repoSlug: "a/b", ref: "--upload-pack=x", environment: "e", description: "d", gh: gh.tool).get())
        XCTAssertEqual(gh.log, "")
    }

    func testStartSendsBodyThroughInputFile() throws {
        // 把 --input 指向的文件内容也记下来，看请求体对不对。
        try gh.install("""
        while [ $# -gt 0 ]; do [ "$1" = "--input" ] && cat "$2" >> '\(gh.bin.path)/body.json'; shift; done
        echo '{"id": 7}'
        """)
        let id = try GitHubDeployments.start(repoSlug: "a/b", ref: "v1.0.0", environment: "prod-kr", description: "v1.0.0 上线", gh: gh.tool).get()
        XCTAssertEqual(id, 7)
        let body = try String(contentsOf: gh.bin.appendingPathComponent("body.json"), encoding: .utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(object["ref"] as? String, "v1.0.0")
        XCTAssertEqual(object["environment"] as? String, "prod-kr")
        XCTAssertEqual(object["auto_merge"] as? Bool, false)
        XCTAssertEqual((object["required_contexts"] as? [Any])?.count, 0, "CI 没全绿也要能记")
        XCTAssertEqual(object["description"] as? String, "Hub：v1.0.0 上线")
    }

    func testReleaseNotOverwrittenWhenExists() throws {
        try gh.install("exit 0")
        XCTAssertEqual(try GitHubDeployments.createRelease(repoSlug: "a/b", tag: "v1", notes: "n", gh: gh.tool).get(), false)
        XCTAssertFalse(gh.log.contains("release create"))
    }

    func testReleaseCreatedWhenMissing() throws {
        try gh.install("case \"$1 $2\" in 'release view') exit 1;; esac; exit 0")
        XCTAssertEqual(try GitHubDeployments.createRelease(repoSlug: "a/b", tag: "v1", notes: "n", gh: gh.tool).get(), true)
        XCTAssertTrue(gh.log.contains("release create v1 --repo a/b --title v1 --notes-file"))
        XCTAssertTrue(gh.log.contains("--verify-tag"))
    }

    func testClipKeepsDescriptionUnder140() {
        XCTAssertEqual(GitHubDeployments.clip(String(repeating: "长", count: 200)).count, 140)
        XCTAssertEqual(GitHubDeployments.clip("a\nb"), "a b")
    }
}
