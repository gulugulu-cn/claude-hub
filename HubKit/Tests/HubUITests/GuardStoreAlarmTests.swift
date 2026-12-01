import XCTest
import HubCore
import HubProjects
@testable import HubUI

/// 报警的清除口径：违规类报警随「恢复正常」清掉，拦截类报警要等人点「知道了」。
///
/// 联调第 6 项暴露的问题：写入被拦 → 文件没落盘 → 收工检查是干净的 →
/// 「恢复正常」把拦截报警一起清了，人在界面上完全看不到刚才那次拦截。
final class GuardStoreAlarmTests: XCTestCase {

    private var root: URL!
    private var project: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guard-store-\(UUID().uuidString)")
        project = root.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        // 接入看 .hubagents/structure.yaml；guard.json 在这里只用来指定一个假的检查命令。
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".hubagents"), withIntermediateDirectories: true)
        try "version: 1\n".write(to: project.appendingPathComponent(".hubagents/structure.yaml"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("runtime/guard"), withIntermediateDirectories: true)
        try #"{"protocol":1,"report":"cat state.json; exit $(cat code)","events":"runtime/guard/events.jsonl"}"#
            .write(to: project.appendingPathComponent(".claude/guard.json"), atomically: true, encoding: .utf8)
        try "projects:\n  - name: demo\n    path: \(project.path)\n"
            .write(to: root.appendingPathComponent("projects.yaml"), atomically: true, encoding: .utf8)
        try setState(errors: 0)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func setState(errors: Int) throws {
        let violations = errors > 0
            ? #"[{"rule":"LAYOUT","severity":"error","file":"a/utils.ts","message":"杂物筐名","hint":"按职责命名"}]"#
            : "[]"
        try #"{"protocol":1,"summary":{"errors":\#(errors),"warnings":0,"files":1},"violations":\#(violations)}"#
            .write(to: project.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        try (errors > 0 ? "1" : "0").write(to: project.appendingPathComponent("code"), atomically: true, encoding: .utf8)
    }

    @MainActor
    private func check(_ store: GuardStore) async throws {
        let before = store.entry(project.path)?.checkedAt
        store.refresh(path: project.path)
        for _ in 0..<100 {
            if let at = store.entry(project.path)?.checkedAt, at != before, store.entry(project.path)?.checking == false { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("检查没有完成")
    }

    @MainActor
    func testBlockAlarmSurvivesRecoveryUntilAcknowledged() async throws {
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil)
        store.discover()
        try await check(store)                       // 基线：干净，不报警

        try setState(errors: 1)
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.reportAlarms.count, 1, "0 → 1 报违规")

        let event = #"{"protocol":1,"id":"e1","at":"2026-11-20T01:02:41.892Z","gate":"write","action":"blocked","file":"a/utils.ts","violations":[]}"#
        try (event + "\n").write(to: project.appendingPathComponent("runtime/guard/events.jsonl"), atomically: true, encoding: .utf8)
        store.pollEvents()
        XCTAssertEqual(store.entry(project.path)?.blockAlarms.count, 1, "新拦截事件报警")

        try setState(errors: 0)
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.reportAlarms, [], "恢复正常清掉违规报警")
        XCTAssertEqual(store.entry(project.path)?.blockAlarms.count, 1, "拦截报警要留到人看过")

        store.acknowledge(path: project.path)
        XCTAssertEqual(store.entry(project.path)?.alarms, [])
    }

    /// 检查出错 → 恢复正常：出错报警要清（联调第 9 项）。
    @MainActor
    func testFailureAlarmClearsWhenEngineRecovers() async throws {
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil)
        store.discover()
        try await check(store)

        try "2".write(to: project.appendingPathComponent("code"), atomically: true, encoding: .utf8)
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.status, .failed)
        XCTAssertEqual(store.entry(project.path)?.reportAlarms.count, 1)

        try setState(errors: 0)
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.status, .clean)
        XCTAssertEqual(store.entry(project.path)?.alarms, [], "状态回到正常，出错报警不能还挂着")
    }

    /// 接入声明消失 = 退出接入，不是检查出错；旧结论和报警一起丢掉。
    @MainActor
    func testRemovingManifestMeansNotIntegratedNotFailure() async throws {
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil)
        store.discover()
        try await check(store)
        try setState(errors: 1)
        try await check(store)
        XCTAssertFalse(store.entry(project.path)?.alarms.isEmpty ?? true)

        try FileManager.default.removeItem(at: project.appendingPathComponent(".hubagents/structure.yaml"))
        store.sessionDidStop(projectPath: project.path)
        let entry = try XCTUnwrap(store.entry(project.path))
        XCTAssertEqual(entry.status, .notIntegrated)
        XCTAssertEqual(entry.alarms, [])
        XCTAssertNil(entry.outcome)
        XCTAssertEqual(store.integrated.count, 0)

        // 声明加回来：下一次收工就重新接入，不用等 discover。
        try "version: 1\n".write(to: project.appendingPathComponent(".hubagents/structure.yaml"), atomically: true, encoding: .utf8)
        try setState(errors: 0)
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.status, .clean)
        XCTAssertEqual(store.entry(project.path)?.alarms, [], "重新接入后的第一次检查只拿基线")
    }

    /// 信任：没确认过的检查命令一次都不执行；确认后才跑；声明内容变了要重新确认。
    @MainActor
    func testUntrustedCommandNeverRunsUntilApproved() async throws {
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil, trust: GuardTrustStore(url: nil))
        store.discover()
        store.refresh(path: project.path)
        XCTAssertEqual(store.entry(project.path)?.status, .untrusted)
        XCTAssertNil(store.entry(project.path)?.outcome, "没确认前不执行")

        store.approve(path: project.path)
        for _ in 0..<100 where store.entry(project.path)?.outcome == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(store.entry(project.path)?.status, .clean)

        // 改了 report 命令 → 指纹变了 → 重新要确认。
        try #"{"protocol":1,"report":"cat state.json; exit $(cat code); true","events":"runtime/guard/events.jsonl"}"#
            .write(to: project.appendingPathComponent(".claude/guard.json"), atomically: true, encoding: .utf8)
        store.refresh(path: project.path)
        XCTAssertEqual(store.entry(project.path)?.status, .untrusted)
    }

    /// 迁移并行期：旧引擎和 hubagents 各写一个事件流，两个都要盯。
    @MainActor
    func testWatchesBothEventStreams() throws {
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".hubagents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("runtime/hubagents"), withIntermediateDirectories: true)
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil)
        store.discover()
        let line = { (id: String, at: String) in #"{"protocol":1,"id":"\#(id)","at":"\#(at)","gate":"write","action":"blocked","file":"a.ts","violations":[]}"# + "\n" }
        try line("old", "2026-11-20T01:00:00Z").write(to: project.appendingPathComponent("runtime/guard/events.jsonl"), atomically: true, encoding: .utf8)
        try line("new", "2026-11-20T02:00:00Z").write(to: project.appendingPathComponent("runtime/hubagents/events.jsonl"), atomically: true, encoding: .utf8)
        store.pollEvents()
        XCTAssertEqual(store.entry(project.path)?.blockAlarms.count, 2)
        XCTAssertEqual(store.entry(project.path)?.recentEvents.map(\.id), ["new", "old"], "合并后按时间倒序")
    }

    /// 程序运行时写错位置的目录：已有违规的项目再多出来，也要报（不能只看违规数从 0 变非 0）。
    @MainActor
    func testNewMisplacedDirectoryAlarmsEvenWithExistingViolations() async throws {
        func state(_ dates: [String]) throws {
            let dirs = dates.map { #"{"path":"server/\#($0)","status":"ignored-undeclared","files":1,"bytes":10}"# }
            let json = #"{"protocol":1,"summary":{"errors":1,"warnings":0,"files":1},"violations":[{"rule":"LAYOUT","severity":"error","file":"a/utils.ts","message":"m"}],"directories":[{"path":"server","status":"ok","files":1},"# + dirs.joined(separator: ",") + "]}"
            try json.write(to: project.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
            try "1".write(to: project.appendingPathComponent("code"), atomically: true, encoding: .utf8)
        }
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let store = GuardStore(projects: projects, notifications: nil)
        store.discover()
        try state(["2026-09-01"])
        try await check(store)                       // 基线：已有违规和一个错位目录，不报
        XCTAssertEqual(store.entry(project.path)?.reportAlarms, [])

        try state(["2026-09-01", "2026-09-02", "2026-09-03", "2026-09-04"])
        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.reportAlarms, ["🟡 demo 出现 3 个未登记或未声明的目录"])

        try await check(store)
        XCTAssertEqual(store.entry(project.path)?.reportAlarms.count, 1, "同样的目录不重复报")
    }
}
