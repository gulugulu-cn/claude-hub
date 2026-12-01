import CryptoKit
import XCTest
@testable import HubPublisher

/// 部署手册（skills）、计划提示词里的参考资料、旧配置兼容。
final class PublishPlaybookTests: XCTestCase {

    private var root: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hub-skills-\(UUID().uuidString)").path
        let fm = FileManager.default
        for name in ["deploy-erp-admin", "deploy-project"] {
            try fm.createDirectory(atPath: root + "/server-maintenance/skills/\(name)", withIntermediateDirectories: true)
            try """
            ---
            name: \(name)
            description: "Use when deploying \(name)"
            ---

            # \(name)
            ssh prod-kr "cd /data/code/erp-admin && sudo git pull"
            """.write(toFile: root + "/server-maintenance/skills/\(name)/SKILL.md", atomically: true, encoding: .utf8)
        }
        // ~/.claude/skills 里是软链，指向同一个文件。
        try fm.createDirectory(atPath: root + "/home-skills/deploy-erp-admin", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root + "/home-skills/deploy-erp-admin/SKILL.md",
            withDestinationPath: root + "/server-maintenance/skills/deploy-erp-admin/SKILL.md"
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    func testDiscoverDedupesSymlinksAndReadsFrontmatter() {
        let skills = SkillCatalog.discover(directories: [root + "/home-skills", root + "/server-maintenance/skills"])
        XCTAssertEqual(skills.map(\.name).sorted(), ["deploy-erp-admin", "deploy-project"])
        let erp = skills.first { $0.name == "deploy-erp-admin" }
        XCTAssertEqual(erp?.description, "Use when deploying deploy-erp-admin")
        XCTAssertEqual(erp?.source, "server-maintenance")
        XCTAssertFalse(erp?.path.contains("home-skills") ?? true, "要解析软链，记真实路径")
    }

    func testRecommendation() {
        let skills = SkillCatalog.discover(directories: [root + "/server-maintenance/skills"])
        let sorted = SkillCatalog.sorted(skills, for: "erp_admin")
        XCTAssertEqual(sorted.first?.name, "deploy-erp-admin")
        XCTAssertTrue(SkillCatalog.isRecommended(sorted[0], for: "ERP-admin"))
        XCTAssertFalse(SkillCatalog.isRecommended(sorted[1], for: "erp-admin"))
    }

    func testSnapshotFingerprint() throws {
        let skill = try XCTUnwrap(SkillCatalog.discover(directories: [root + "/server-maintenance/skills"]).first)
        let snapshot = try XCTUnwrap(SkillCatalog.snapshot(skill))
        let data = try Data(contentsOf: URL(fileURLWithPath: skill.path))
        XCTAssertEqual(snapshot.sha256, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        XCTAssertFalse(snapshot.truncated)
    }

    /// 手册、知识库、历史都要包在标签里、说清楚怎么用；上传目录要原样出现在部署规则里。
    func testPlanPromptCarriesReferences() {
        let context = PublishPrompts.Context(
            projectName: "erp-admin", branch: "release", commit: "abc1234", version: "v1",
            workspace: "/w", out: "/o", tools: ["go"], targetDescription: "prod-kr（生产）",
            remotePath: "/data/code/erp-admin", healthCheckURL: "", notes: "", warnings: [],
            skills: [SkillCatalog.Snapshot(name: "deploy-erp-admin", path: "/x", sha256: String(repeating: "a", count: 64), text: "SKILL BODY", truncated: false)],
            serverMemory: ("prod-kr", "MEMORY BODY"),
            history: [ServerMaintenance.HistoryEntry(alias: "prod-kr", date: "2026-03-04", action: "erp-admin 部署", actor: "w", result: "成功")],
            uploadDirectory: "/data/code/erp-admin/.vf-upload/run1"
        )
        let prompt = PublishPrompts.plan(context)
        XCTAssertTrue(prompt.contains("<skill name=\"deploy-erp-admin\" sha256=\"aaaaaaaaaaaa\">\nSKILL BODY\n</skill>"))
        XCTAssertTrue(prompt.contains("<server-memory alias=\"prod-kr\">"))
        XCTAssertTrue(prompt.contains("MEMORY BODY"))
        XCTAssertTrue(prompt.contains("- 2026-03-04 [prod-kr] erp-admin 部署 · 成功"))
        XCTAssertTrue(prompt.contains("/data/code/erp-admin/.vf-upload/run1/"))
        XCTAssertTrue(prompt.contains("\"rollback\""))
        XCTAssertTrue(prompt.contains("不在服务器上 git pull"))
    }

    func testPromptWithoutReferencesStaysClean() {
        let context = PublishPrompts.Context(
            projectName: "p", branch: "main", commit: "c", version: "v", workspace: "/w", out: "/o",
            tools: [], targetDescription: "还没选", remotePath: "", healthCheckURL: "", notes: "", warnings: []
        )
        let prompt = PublishPrompts.plan(context)
        XCTAssertFalse(prompt.contains("<skill"))
        XCTAssertFalse(prompt.contains("<server-memory"))
        XCTAssertFalse(prompt.contains(".vf-upload"))
    }

    /// 旧加密库里的配置没有 skills，照样要读出来。
    func testOldConfigDecodes() throws {
        let json = """
        {"engine":"claude","buildMode":"local","remotePath":"/srv/app","healthCheckURL":"","notes":"n"}
        """
        let config = try JSONDecoder().decode(ProjectPublishConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.skills, [])
        XCTAssertEqual(config.remotePath, "/srv/app")
        var updated = config
        updated.skills = ["deploy-erp-admin"]
        let round = try JSONDecoder().decode(ProjectPublishConfig.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(round.skills, ["deploy-erp-admin"])
    }

    func testOldPlanWithoutRollbackDecodes() throws {
        let plan = try JSONDecoder().decode(PublishPlan.self, from: Data(#"{"summary":"s","build":[{"title":"t","command":"c"}]}"#.utf8))
        XCTAssertEqual(plan.rollback, [])
    }
}
