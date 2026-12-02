import HubCore
import HubProbe
import XCTest
@testable import HubUI

/// 岛上会话行的右键菜单：别名、隐藏、结束。
///
/// 起因是用户在岛上找「删除 / 重命名会话」找不到 —— 会话行上原来只有
/// 跳转和 Finder 两个按钮，右键什么也不出。
@MainActor
final class SessionMenuTests: XCTestCase {

    private func session(
        _ id: String, name: String? = "zhouxiuhang-5b", status: SessionStatus = .idle,
        startedAt: Date? = nil, version: String? = nil
    ) -> AgentSession {
        AgentSession(
            sessionId: id, pid: 4242, cwd: "/tmp/p", name: name,
            status: status, rawStatus: status.rawValue, kind: .interactive,
            version: version, startedAt: startedAt
        )
    }

    // MARK: - 别名

    /// **别名只换名字，身份和状态一个字段都不能动。**
    ///
    /// 套别名是在 SessionStore 刷新时整份重建 AgentSession；漏拷一个字段
    /// （比如 status）不会报错，只会让被改过名的会话在岛上永远显示成空闲。
    func testAliasOnlyChangesName() {
        let original = AgentSession(
            sessionId: "a", pid: 7, cwd: "/x", name: "old", status: .waiting,
            rawStatus: "waiting", kind: .bg, waitingFor: "input needed", jobId: "j",
            version: "2.1.334", startedAt: Date(timeIntervalSince1970: 1),
            statusUpdatedAt: Date(timeIntervalSince1970: 2),
            updatedAt: Date(timeIntervalSince1970: 3)
        )
        let renamed = SessionPrefsStore.applyAliases(["a": "我的会话"], to: [original])[0]
        XCTAssertEqual(renamed.name, "我的会话")
        XCTAssertEqual(renamed, original.renamed("我的会话"))
        XCTAssertEqual(renamed.status, .waiting)
        XCTAssertEqual(renamed.waitingFor, "input needed")
        XCTAssertEqual(renamed.updatedAt, original.updatedAt)
    }

    /// 输入框清空再点确定 = 不要别名了，不是"起一个叫空白的名字"。
    func testBlankAliasClears() {
        let prefs = SessionPrefsStore(url: nil)
        prefs.setAlias("  我的  ", for: "a")
        XCTAssertEqual(prefs.aliases["a"], "我的")
        prefs.setAlias("   ", for: "a")
        XCTAssertNil(prefs.aliases["a"])
    }

    /// 别名要落盘：重启 app 后还叫用户起的名字。
    func testPrefsPersist() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-prefs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = SessionPrefsStore(url: url)
        first.setAlias("改过的", for: "a")
        first.hide("b")
        let second = SessionPrefsStore(url: url)
        XCTAssertEqual(second.aliases, ["a": "改过的"])
        XCTAssertEqual(second.hidden, ["b"])
    }

    // MARK: - 隐藏

    /// **藏起来的会话停下来等你时必须重新冒出来。**
    ///
    /// 隐藏不是结束，进程还在跑。等你的那一刻还藏着，
    /// 就变成"它等了一下午你都不知道"。
    func testHiddenWaitingSessionStillVisible() {
        let hidden: Set<String> = ["a"]
        XCTAssertFalse(SessionPrefsStore.isVisible(session("a", status: .idle), hidden: hidden))
        XCTAssertFalse(SessionPrefsStore.isVisible(session("a", status: .busy), hidden: hidden))
        XCTAssertTrue(SessionPrefsStore.isVisible(session("a", status: .waiting), hidden: hidden))
        XCTAssertTrue(SessionPrefsStore.isVisible(session("b", status: .idle), hidden: hidden))
    }

    /// 只划掉亲眼看着退出的；别名保留（resume 回来还叫这个名字）。
    func testForgetHiddenOnlyDeparted() {
        let prefs = SessionPrefsStore(url: nil)
        prefs.hide("a"); prefs.hide("b")
        prefs.setAlias("x", for: "a")
        prefs.forgetHidden(departed: ["a", "zzz"])
        XCTAssertEqual(prefs.hidden, ["b"])
        XCTAssertEqual(prefs.aliases["a"], "x")
    }

    // MARK: - 菜单

    func testMenuItems() {
        let plain = SessionMenu.items(
            originalName: "zhouxiuhang-5b", hasAlias: false,
            onRename: {}, onHide: {}, onEnd: {}
        ).compactMap { $0?.title }
        XCTAssertEqual(plain, ["重命名…", "从列表隐藏", "结束会话…"])

        // 有别名时才出「恢复原名」，而且写明会恢复成什么。
        let aliased = SessionMenu.items(
            originalName: "zhouxiuhang-5b", hasAlias: true,
            onRename: {}, onHide: {}, onEnd: {}
        ).compactMap { $0?.title }
        XCTAssertTrue(aliased.contains("恢复原名（zhouxiuhang-5b）"))
    }

    // MARK: - 标题（和 iTerm 一致）

    /// **这一轮没读到标题时沿用旧的，不退回临时名。**
    ///
    /// 尾部窗口偶尔会被一个超大工具结果撑满、找不到 `ai-title`；
    /// 那时退回 `zhouxiuhang-5b`，名字就会在两者之间来回跳。
    func testTitleKeptWhenTailMissesIt() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("titles-\(UUID().uuidString)", isDirectory: true)
        // transcript 的布局是 projects/<编码后的 cwd>/<sessionId>.jsonl。
        let project = dir.appendingPathComponent("-tmp-p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = project.appendingPathComponent("a.jsonl")
        try #"{"type":"ai-title","aiTitle":"利用AI能力实现额外收入"}"#.appending("\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let reader = TranscriptReader(projectsDirectory: dir)
        let s = session("a")
        let first = SessionStore.readTitles(for: [s], cache: [:], reader: reader)
        XCTAssertEqual(first["a"]?.title, "利用AI能力实现额外收入")

        // 文件变了、尾部里已经没有标题行了。
        try #"{"type":"user","message":{"content":"x"}}"#.appending("\n")
            .write(to: url, atomically: true, encoding: .utf8)
        let second = SessionStore.readTitles(for: [s], cache: first, reader: reader)
        XCTAssertEqual(second["a"]?.title, "利用AI能力实现额外收入")

        // 会话不在了，缓存就不留它。
        XCTAssertTrue(SessionStore.readTitles(for: [], cache: second, reader: reader).isEmpty)
    }

    /// **iTerm 一轮没读到不能把手动标题清掉。**
    ///
    /// 2026-12-02 用户的 19 个 tab 里 15 个手动改过名（「erp-admin：coupang」等）。
    /// AppleScript 超时或 jobPid 一时报 0 时这一轮绑不上 tab，清掉的话名字会在
    /// 手动标题和临时名之间来回跳。用户真的把手动标题删了（绑上了、值为 nil）才去掉。
    func testTabTitlesMerge() {
        let previous = ["a": "erp-admin：coupang", "b": "财务", "gone": "旧"]
        // 字面量里的 nil 是"存一个 nil 值"（b 绑上了、没手动标题），不是"没有 b 这个键"。
        let resolved: [String: String?] = ["b": nil, "c": "学习"]
        XCTAssertEqual(resolved.count, 2)
        let merged = SessionStore.mergeTabTitles(
            previous: previous,
            resolved: resolved,
            alive: ["a", "b", "c"]
        )
        XCTAssertEqual(merged, ["a": "erp-admin：coupang", "c": "学习"])
    }

    // MARK: - 结束会话前的 PID 核对

    /// **PID 被复用时不能杀。**
    ///
    /// 会话文件按 PID 命名，进程退出后文件残留、PID 给了别的程序，
    /// `kill(pid, 0)` 照样为真。只靠判活，那一刀就砍在别的程序上。
    func testPidReuseRefused() {
        let started = Date(timeIntervalSince1970: 1_796_196_323)
        let s = session("a", startedAt: started, version: "2.1.334")
        // 实测启动时刻差 < 1 秒。
        XCTAssertTrue(SessionTerminator.isSameProcess(
            s, processStart: started.addingTimeInterval(-1), processName: "2.1.334"))
        // 同一个 PID，但进程是一小时后起的 = 复用。进程名碰巧一样也不行。
        XCTAssertFalse(SessionTerminator.isSameProcess(
            s, processStart: started.addingTimeInterval(3600), processName: "2.1.334"))
    }

    /// 没有 startedAt 时退到进程名；两样都拿不到就不动手。
    func testFallbackAndUnknown() {
        let s = session("a", version: "2.1.334")
        XCTAssertTrue(SessionTerminator.isSameProcess(s, processStart: Date(), processName: "2.1.334"))
        XCTAssertFalse(SessionTerminator.isSameProcess(s, processStart: Date(), processName: "zsh"))
        XCTAssertFalse(SessionTerminator.isSameProcess(
            session("a"), processStart: nil, processName: nil))
    }
}
