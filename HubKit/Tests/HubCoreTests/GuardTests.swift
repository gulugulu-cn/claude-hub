import XCTest
@testable import HubCore

/// 规范检查协议 v1 的解读。样本字段照 artux-v2 的 07-guard-protocol.md。
final class GuardTests: XCTestCase {

    private func report(errors: Int = 0, warnings: Int = 0, budgets: String = "[]",
                        violations: String = "[]", extra: String = "") -> String {
        """
        {"protocol":1,"project":"demo","generatedAt":"2026-11-19T10:00:00.000Z",\
        "summary":{"errors":\(errors),"warnings":\(warnings),"files":10},\
        "violations":\(violations),\
        "rules":[{"id":"LAYOUT","title":"路径白名单与命名","errors":0,"warnings":0},\
        {"id":"R4","title":"跨领域","errors":0,"warnings":0},{"id":"R7","title":"环境变量单源","errors":0,"warnings":0}],\
        "budgets":\(budgets),\
        "tree":[{"path":"apps/api/src/domains/memory","kind":"module","layer":"domain","files":7,"lines":9,"errors":0,"warnings":0}],\
        "protected":["tools/guard/"]\(extra)}
        """
    }

    private func outcome(_ json: String, status: Int32 = 0) -> GuardOutcome {
        GuardOutcome.interpret(status: status, stdout: json, stderr: "")
    }

    func testCleanReportDecodes() throws {
        guard case .report(let r) = outcome(report()) else { return XCTFail() }
        XCTAssertEqual(r.summary.errors, 0)
        XCTAssertEqual(r.rules.count, 3)
        XCTAssertEqual(r.tree.first?.layer, "domain")
    }

    /// 协议：加字段不算不兼容，消费方要忽略不认识的字段。
    func testUnknownFieldsIgnored() {
        guard case .report = outcome(report(extra: #","future":{"x":1}"#)) else { return XCTFail() }
    }

    func testExitOneWithReportIsViolations() throws {
        let v = #"[{"rule":"LAYOUT","severity":"error","file":"apps/api/src/domains/memory/utils.ts","message":"杂物筐名","hint":"按它做的事命名"}]"#
        guard case .report(let r) = outcome(report(errors: 1, violations: v), status: 1) else { return XCTFail() }
        XCTAssertEqual(r.violations.first?.hint, "按它做的事命名")
    }

    /// 退出码 2：引擎自身出错，stdout 为空 —— 必须是「出错」，不能是「有违规」。
    func testExitTwoIsFailureWithStderr() {
        let o = GuardOutcome.interpret(status: 2, stdout: "", stderr: "规则引擎自身出错：SyntaxError\n  at engine.mjs:3")
        guard case .failed(let reason) = o else { return XCTFail() }
        XCTAssertTrue(reason.hasPrefix("规则引擎自身出错"))
    }

    /// 兜底：退出码 1 但 stdout 解析不了（早期引擎语法错误就是这样）也算出错。
    func testExitOneWithGarbageIsFailure() {
        guard case .failed = outcome("", status: 1) else { return XCTFail() }
    }

    func testTimeoutAndSpawnFailureAreFailures() {
        guard case .failed = GuardOutcome.interpret(status: 15, stdout: "", stderr: "", timedOut: true) else { return XCTFail() }
        guard case .failed = GuardOutcome.interpret(status: -1, stdout: "", stderr: "x", launched: false) else { return XCTFail() }
    }

    func testUnsupportedProtocolIsFailure() {
        let json = report().replacingOccurrences(of: #"{"protocol":1"#, with: #"{"protocol":2"#)
        guard case .failed = outcome(json) else { return XCTFail() }
    }

    // MARK: 预算着色

    func testBudgetLevels() {
        XCTAssertEqual(GuardBudget(kind: "dir-files", target: "a", value: 11, limit: 15).level, .normal)
        XCTAssertEqual(GuardBudget(kind: "dir-files", target: "a", value: 13, limit: 15).level, .warn)
        // 刚好等于上限：引擎不报，这里也不能是红的。
        XCTAssertEqual(GuardBudget(kind: "dir-files", target: "a", value: 15, limit: 15).level, .warn)
        XCTAssertEqual(GuardBudget(kind: "dir-files", target: "a", value: 16, limit: 15).level, .over)
        // warnAt 存在时以它为提醒线，而不是 0.8。
        XCTAssertEqual(GuardBudget(kind: "file-lines", target: "f", value: 650, limit: 800, warnAt: 400).level, .warn)
        XCTAssertEqual(GuardBudget(kind: "file-lines", target: "f", value: 300, limit: 800, warnAt: 400).level, .normal)
    }

    /// 每项体量都要翻译成人话：现在多少、离违规差多少。
    func testBudgetHeadlineSaysDistanceToViolation() {
        XCTAssertTrue(GuardBudget(kind: "dir-files", target: "d", value: 13, limit: 15).headline.contains("再加 2 就违规"))
        XCTAssertTrue(GuardBudget(kind: "index-exports", target: "i", value: 25, limit: 25).headline.contains("已到上限"))
        XCTAssertTrue(GuardBudget(kind: "dir-files", target: "d", value: 16, limit: 15).headline.contains("已超出 1"))
    }

    /// 复制给项目 AI 的那段话：只给事实，不替项目下结论。
    func testAIPromptCarriesFactsNotVerdict() {
        let prompt = GuardBudget(kind: "index-exports", target: "packages/contract/src/index.ts", value: 23, limit: 25)
            .aiPrompt(project: "artux-v2")
        XCTAssertTrue(prompt.contains("artux-v2"))
        XCTAssertTrue(prompt.contains("packages/contract/src/index.ts"))
        XCTAssertTrue(prompt.contains("23 项（上限 25）"))
        XCTAssertTrue(prompt.contains("豁免"), "要给出「设计如此」这条路")
        XCTAssertFalse(prompt.contains("该拆模块了"), "不能带 Hub 自己的结论")
    }

    func testModuleLevelTakesWorstBudgetUnderIt() throws {
        let b = #"[{"kind":"dir-files","target":"apps/api/src/domains/memory/sub","value":13,"limit":15},{"kind":"dir-files","target":"apps/api/src/domains/memoryx","value":16,"limit":15}]"#
        guard case .report(let r) = outcome(report(budgets: b)) else { return XCTFail() }
        // memoryx 是兄弟目录，不能因为前缀相同算进 memory。
        XCTAssertEqual(r.level(of: r.tree[0]), .warn)
    }

    /// 子模块超限只染子模块那一格，不能把包着它的父模块也染红。
    func testBudgetBelongsToDeepestModuleOnly() throws {
        let json = report(budgets: #"[{"kind":"dir-files","target":"apps/api/src/domains/memory","value":16,"limit":15}]"#)
            .replacingOccurrences(of: #""tree":["#, with: #""tree":[{"path":"apps/api","kind":"app","layer":"app","files":7,"lines":1,"errors":0,"warnings":0},"#)
        guard case .report(let r) = outcome(json) else { return XCTFail() }
        XCTAssertEqual(r.level(of: r.tree[0]), .normal, "apps/api")
        XCTAssertEqual(r.level(of: r.tree[1]), .over, "memory")
    }

    /// 目录链路：按路径还原层级，压缩只有一个孩子的纯目录，违规逐级汇总。
    func testDirectoryTreeRebuildsHierarchy() throws {
        let tree = #"""
        "tree":[{"path":"apps/api","kind":"app","layer":"app","files":7,"lines":1,"errors":0,"warnings":0},
        {"path":"apps/api/src/domains/memory","kind":"module","layer":"domain","files":7,"lines":9,"errors":2,"warnings":0},
        {"path":"apps/api/src/kernel/identity","kind":"module","layer":"kernel","files":8,"lines":62,"errors":0,"warnings":0},
        {"path":"packages/channels","kind":"package","layer":"package","files":4,"lines":3,"errors":0,"warnings":0}],
        """#
        let json = report().replacingOccurrences(
            of: #""tree":[{"path":"apps/api/src/domains/memory","kind":"module","layer":"domain","files":7,"lines":9,"errors":0,"warnings":0}],"#,
            with: tree)
        guard case .report(let r) = outcome(json) else { return XCTFail() }
        let roots = r.directoryTree
        XCTAssertEqual(roots.map(\.name), ["apps/api", "packages/channels"], "只有一个孩子的纯目录压成一行")
        let api = roots[0]
        XCTAssertEqual(api.errors, 2, "下级违规汇总到上层")
        XCTAssertEqual(api.ownLevel, .normal, "api 自己没事")
        XCTAssertEqual(api.level, .over, "但路径上要看得出下面出事了")
        XCTAssertEqual(api.children.map(\.name), ["src"])
        XCTAssertEqual(api.children[0].children.map(\.name), ["domains/memory", "kernel/identity"])
        XCTAssertEqual(roots[1].module?.layer, "package")
    }

    /// 真实目录树：检查器给了 directories 就用它的结论；未登记目录和未提交文件逐级汇总，
    /// 需要关注的路径能被找到。
    func testRealTreeUsesReportDirectoriesAndRollsUp() throws {
        let json = report().replacingOccurrences(of: #""protected":["tools/guard/"]"#, with: #"""
        "protected":[],"directories":[
          {"path":"src","status":"ok","files":1,"untracked":0,"errors":0,"warnings":0},
          {"path":"src/mods","status":"ok","files":0,"untracked":0,"errors":0,"warnings":0},
          {"path":"src/mods/memory","status":"ok","files":2,"untracked":2,"errors":0,"warnings":0},
          {"path":"scratch","status":"stray","files":3,"untracked":3,"errors":3,"warnings":0},
          {"path":"node_modules","status":"ignored","files":0,"untracked":0,"errors":0,"warnings":0}]
        """#)
        guard case .report(let r) = outcome(json) else { return XCTFail() }
        let roots = r.realTree(facts: [])
        XCTAssertEqual(roots.map(\.name), ["node_modules", "scratch", "src"])
        let scratch = roots[1], src = roots[2]
        XCTAssertEqual(scratch.info?.status, "stray")
        XCTAssertTrue(scratch.needsAttention)
        XCTAssertEqual(src.untracked, 2, "未提交文件逐级汇总")
        XCTAssertEqual(src.children.first?.children.first?.name, "memory")
        XCTAssertFalse(roots[0].needsAttention, "声明过的忽略目录不算需要关注")
    }

    /// 检查器没给 directories（旧引擎）：用 Hub 读到的 git 事实，违规按路径叠上去。
    func testRealTreeFallsBackToFacts() throws {
        let v = #"[{"rule":"LAYOUT","severity":"error","file":"scratch/a.md","message":"m","hint":"h"}]"#
        guard case .report(let r) = outcome(report(errors: 1, violations: v), status: 1) else { return XCTFail() }
        let facts = [GuardDirectory(path: "scratch", status: nil, files: 1, untracked: 1),
                     GuardDirectory(path: "build", status: "ignored", files: 0, untracked: 0)]
        let roots = r.realTree(facts: facts)
        let scratch = try XCTUnwrap(roots.first { $0.name == "scratch" })
        XCTAssertEqual(scratch.errors, 1)
        XCTAssertEqual(scratch.untracked, 1)
        XCTAssertNil(scratch.info?.status, "没有检查器结论时不判 stray")
    }

    func testViolationsGroupedInRuleOrder() throws {
        let v = #"[{"rule":"R7","severity":"error","file":"a.ts","message":"m","hint":"h"},{"rule":"R4","severity":"error","file":"a.ts","message":"m","hint":"h"}]"#
        guard case .report(let r) = outcome(report(errors: 2, violations: v), status: 1) else { return XCTFail() }
        XCTAssertEqual(r.violationsByRule.map(\.rule), ["R4", "R7"])
        XCTAssertEqual(r.violationsByRule.first?.title, "跨领域")
    }

    // MARK: 报警

    func testFirstCheckNeverAlerts() {
        XCTAssertEqual(GuardAlert.between(nil, outcome(report(errors: 3), status: 1)), [])
    }

    func testCleanToViolationsAlertsAndBack() {
        let clean = outcome(report())
        let bad = outcome(report(errors: 1), status: 1)
        XCTAssertEqual(GuardAlert.between(clean, bad), [.violationsAppeared(errors: 1)])
        XCTAssertEqual(GuardAlert.between(bad, bad), [])
        XCTAssertEqual(GuardAlert.between(bad, clean), [.recovered])
    }

    func testFailureAlertsOnceAndIsDistinct() {
        let clean = outcome(report())
        let broken = GuardOutcome.interpret(status: 2, stdout: "", stderr: "规则引擎自身出错：x")
        XCTAssertEqual(GuardAlert.between(clean, broken), [.failed("规则引擎自身出错：x")])
        XCTAssertEqual(GuardAlert.between(broken, broken), [])
        XCTAssertEqual(GuardAlert.between(broken, clean), [.recovered], "引擎修好且无违规 = 恢复，出错报警要清")
    }

    func testBudgetPressureAlertsOnlyWhenNewlyCrossed() {
        let calm = outcome(report(budgets: #"[{"kind":"dir-files","target":"d","value":10,"limit":15}]"#))
        let tight = outcome(report(budgets: #"[{"kind":"dir-files","target":"d","value":13,"limit":15}]"#))
        XCTAssertEqual(GuardAlert.between(calm, tight), [.budgetPressure(["d"])])
        XCTAssertEqual(GuardAlert.between(tight, tight), [])
    }

    // MARK: 事件流

    func testEventsParseSkipsBadLinesAndDedupsById() {
        let text = """
        {"protocol":1,"id":"u1","at":"t","gate":"write","action":"blocked","file":"a.ts","violations":[{"rule":"LAYOUT","severity":"error","file":"a.ts","message":"m","hint":"h"}]}
        not json
        {"protocol":1,"at":"t2","gate":"bash","action":"asked","command":"rm -rf x","violations":[]}
        """
        let parsed = GuardEvent.parse(lines: text)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].key, "u1")
        XCTAssertEqual(parsed[0].event.gateLabel, "写入")
        XCTAssertTrue(parsed[0].event.isBlocked)
        XCTAssertEqual(parsed[1].event.subject, "rm -rf x")
    }

    // MARK: - 错位目录

    private func dirs(_ items: [(String, String)], bytes: Int? = 100) -> String {
        let body = items.map { #"{"path":"\#($0.0)","status":"\#($0.1)","files":1,"bytes":\#(bytes.map(String.init) ?? "null")}"# }
        return #","directories":[{"path":"server","status":"ok","files":3},{"path":"server/log","status":"ignored","files":9},"# + body.joined(separator: ",") + "]"
    }

    private func decoded(_ json: String) throws -> GuardReport {
        try JSONDecoder().decode(GuardReport.self, from: Data(json.utf8))
    }

    func testMisplacedGroupsFoldSameParentSameShapeAtThree() throws {
        let undeclared = (1...4).map { ("server/2026-09-0\($0)", "ignored-undeclared") }
        let r = try decoded(report(extra: dirs(undeclared + [
            ("server/2026-09-01/sub", "ignored-undeclared"),  // 已错位目录下面的不再单算
            ("web/2026-09-01", "ignored-undeclared"),         // 不同父目录
            ("server/2026-10-01", "stray"),                   // 不同状态
            ("scratch", "stray"),
        ])))
        let groups = GuardMisplacedGroup.collect(r.directories)
        let folded = groups.filter(\.isFolded)
        XCTAssertEqual(folded.count, 1)
        XCTAssertEqual(folded[0].paths, undeclared.map(\.0))
        XCTAssertEqual(folded[0].shape, "####-##-##")
        XCTAssertEqual(folded[0].bytes, 400)
        XCTAssertEqual(Set(groups.filter { !$0.isFolded }.flatMap(\.paths)),
                       ["web/2026-09-01", "server/2026-10-01", "scratch"])
        XCTAssertTrue(folded[0].summary.hasPrefix("server/ 下 4 个同形目录（####-##-##，2026-09-01 … 2026-09-04）"))
    }

    func testTwoSameShapeDirsStaySeparate() throws {
        let r = try decoded(report(extra: dirs([("a/v1", "stray"), ("a/v2", "stray")])))
        XCTAssertTrue(GuardMisplacedGroup.collect(r.directories).allSatisfy { !$0.isFolded })
    }

    func testMisplacedAppearedAlarmsOnlyOnNewDirectories() {
        let before = outcome(report(errors: 2, extra: dirs([("server/2026-09-01", "ignored-undeclared")])), status: 1)
        let after = outcome(report(errors: 2, extra: dirs([
            ("server/2026-09-01", "ignored-undeclared"), ("server/2026-09-02", "ignored-undeclared"),
            ("server/2026-09-02/x", "ignored-undeclared"),
        ])), status: 1)
        XCTAssertEqual(GuardAlert.between(before, after), [.misplacedAppeared(["server/2026-09-02"])],
                       "已经有违规时多出一个错位目录同样要报；子目录不重复报")
        XCTAssertEqual(GuardAlert.between(after, after), [])
        XCTAssertEqual(GuardAlert.between(nil, after), [], "启动后第一次不报")
        let old = outcome(report(errors: 2), status: 1)
        XCTAssertEqual(GuardAlert.between(old, after), [], "上一份没有 directories 时没有基准，不报")
    }

    func testMisplacedPromptIsFactsOnly() throws {
        let undeclared = (1...3).map { ("server/2026-09-0\($0)", "ignored-undeclared") }
        let violations = #"[{"rule":"HA-UNDECLARED-IGNORED","severity":"warn","file":"server/2026-09-01","message":"m","hint":"日志只能写到 server/log/"}]"#
        let r = try decoded(report(warnings: 1, violations: violations, extra: dirs(undeclared)))
        let group = try XCTUnwrap(GuardMisplacedGroup.collect(r.directories).first(where: \.isFolded))
        let prompt = group.aiPrompt(project: "hj-admin", report: r, fileNames: ["info.log", "warn.log"])
        XCTAssertTrue(prompt.contains("server/2026-09-01、server/2026-09-02、server/2026-09-03"))
        XCTAssertTrue(prompt.contains("info.log、warn.log"))
        XCTAssertTrue(prompt.contains("server/log/"), "带上项目已声明的忽略位置")
        XCTAssertTrue(prompt.contains("（原话）：HA-UNDECLARED-IGNORED：日志只能写到 server/log/"))
        XCTAssertFalse(prompt.contains("日期目录"), "不替项目下「这是日期 / 日志」的结论")
    }

    func testSampleFileNamesListsNamesOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("guard-names-\(UUID().uuidString)")
        for (dir, file) in [("a/2026-01-01", "info.log"), ("a/2026-01-02", "warn.log"), ("a/2026-01-02", "info.log")] {
            let d = root.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data("secret".utf8).write(to: d.appendingPathComponent(file))
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let group = GuardMisplacedGroup(parent: "a", status: "stray", shape: "####-##-##", members: [
            GuardDirectory(path: "a/2026-01-01", status: "stray", files: 1, untracked: 1),
            GuardDirectory(path: "a/2026-01-02", status: "stray", files: 2, untracked: 2),
        ])
        XCTAssertEqual(group.sampleFileNames(projectPath: root.path), ["info.log", "warn.log"])
    }
}
