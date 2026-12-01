import XCTest
import HubCore
@testable import HubProbe

final class GuardRunnerTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("guard-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func run(_ command: String) -> GuardOutcome {
        GuardRunner.run(manifest: GuardManifest(protocol: 1, report: command), projectPath: dir.path)
    }

    private let clean = #"{"protocol":1,"summary":{"errors":0,"warnings":0,"files":1}}"#

    func testRunsInProjectRootAndParses() throws {
        try clean.write(to: dir.appendingPathComponent("r.json"), atomically: true, encoding: .utf8)
        guard case .report(let r) = run("cat r.json") else { return XCTFail() }
        XCTAssertEqual(r.summary.files, 1)
    }

    func testExitTwoIsFailure() {
        guard case .failed(let reason) = run("echo '规则引擎自身出错：boom' >&2; exit 2") else { return XCTFail() }
        XCTAssertTrue(reason.contains("boom"))
    }

    func testManifestMissingMeansNotIntegrated() throws {
        XCTAssertNil(try GuardManifest.load(projectPath: dir.path))
        let claude = dir.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try #"{"protocol":1,"report":"x","events":"runtime/guard/events.jsonl"}"#
            .write(to: claude.appendingPathComponent("guard.json"), atomically: true, encoding: .utf8)
        // 只有 guard.json 不算接入。
        XCTAssertNil(try GuardManifest.load(projectPath: dir.path))
        XCTAssertTrue(GuardManifest.hasLegacyOnly(projectPath: dir.path))
        // 有了 .hubagents/structure.yaml 才算；guard.json 这时用来指定检查命令。
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".hubagents"), withIntermediateDirectories: true)
        try "version: 1\n".write(to: dir.appendingPathComponent(".hubagents/structure.yaml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try GuardManifest.load(projectPath: dir.path)?.events, "runtime/guard/events.jsonl")
        XCTAssertFalse(GuardManifest.hasLegacyOnly(projectPath: dir.path))
    }

    // MARK: 事件流

    private func line(_ id: String) -> String {
        #"{"protocol":1,"id":"\#(id)","at":"t","gate":"write","action":"blocked","file":"a.ts","violations":[]}"#
    }

    func testTailIgnoresHistoryThenEmitsNew() throws {
        let url = dir.appendingPathComponent("events.jsonl")
        try (line("a") + "\n").write(to: url, atomically: true, encoding: .utf8)
        var tail = GuardEventTail(url: url)
        XCTAssertEqual(tail.poll().count, 0, "已有的是历史")
        try (line("a") + "\n" + line("b") + "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(tail.poll().map(\.id), ["b"])
        XCTAssertEqual(tail.poll().count, 0)
    }

    /// 文件截短重写（超过 1000 行截到 500 行）后，旧事件不能再报一遍。
    func testTailSurvivesTruncation() throws {
        let url = dir.appendingPathComponent("events.jsonl")
        try ["a", "b", "c"].map(line).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        var tail = GuardEventTail(url: url)
        _ = tail.poll()
        try ["c", "d"].map(line).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(tail.poll().map(\.id), ["d"])
    }

    /// 文件一开始不存在（runtime/guard/ 要到第一次拦截才建），建出来的第一条就是新事件。
    func testTailFileCreatedLater() throws {
        let url = dir.appendingPathComponent("runtime/guard/events.jsonl")
        var tail = GuardEventTail(url: url)
        XCTAssertEqual(tail.poll().count, 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try line("x").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(tail.poll().map(\.id), ["x"])
    }

    /// git 事实：未提交文件计数、被忽略的目录（父目录列过就不重复列子项）。
    func testFactsFromGit() throws {
        let sh = { (cmd: String) in _ = Shell.run("/bin/sh", ["-c", cmd], timeout: 10, currentDirectory: self.dir.path) }
        sh("git init -q && mkdir -p src scratch cache/inner && echo a > src/a.ts && git add src/a.ts && echo b > src/b.ts && echo c > scratch/c.md && printf 'cache/\\n' > .gitignore && echo x > cache/inner/x && printf '*\\n' > cache/.gitignore")
        let facts = GuardFacts.collect(projectPath: dir.path)
        let byPath = Dictionary(facts.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byPath["src"]?.files, 2)
        XCTAssertEqual(byPath["src"]?.untracked, 1, "b.ts 还没 git add")
        XCTAssertEqual(byPath["scratch"]?.untracked, 1)
        XCTAssertEqual(byPath["cache"]?.status, "ignored")
        XCTAssertNil(byPath["cache/inner"], "父目录已列为忽略，子项不重复")
        sh("git -c user.email=a@b -c user.name=t commit -qm x && echo changed > src/a.ts")
        let after = Dictionary(GuardFacts.collect(projectPath: dir.path).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(after["src"]?.modified, 1, "改了没提交的已跟踪文件")
    }
}
