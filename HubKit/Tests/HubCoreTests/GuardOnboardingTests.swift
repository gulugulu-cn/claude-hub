import XCTest
@testable import HubCore

final class GuardOnboardingTests: XCTestCase {

    private let json = #"""
    {"framework":"go+vue","languages":["go","vue"],
     "files":{"structure.yaml":"version: 1\nslots: []\n","project.yaml":"version: 1\nname: demo\n"},
     "facts":{"trackedFiles":12,"rootFiles":3,"topDirs":[{"path":"server","files":9}],
              "buildDirs":["node_modules"],"junkFiles":[],"undeclaredIgnored":["server/2026-11-20/"],"skipped":[],
              "extra":"消费方忽略不认识的字段"}}
    """#

    func testDecodesInitOutputAndOrdersFiles() throws {
        let draft = try JSONDecoder().decode(GuardDraft.self, from: Data(json.utf8))
        XCTAssertEqual(draft.orderedFiles.map(\.name), ["project.yaml", "structure.yaml"])
        XCTAssertEqual(draft.facts.undeclaredIgnored, ["server/2026-11-20/"])
    }

    func testRefinePromptCarriesFactsDraftAndCommand() throws {
        let draft = try JSONDecoder().decode(GuardDraft.self, from: Data(json.utf8))
        let prompt = GuardOnboarding.refinePrompt(project: "demo", projectPath: "/p/demo", draft: draft, written: true,
                                                  hubagents: "node '/x/hubagents.mjs'", specPath: "/x/SPEC.md")
        for needle in ["go+vue", "server/2026-11-20/", "name: demo", "/x/SPEC.md", "`node '/x/hubagents.mjs' check`", "不要自动提交", "项目没写的不要编"] {
            XCTAssertTrue(prompt.contains(needle), needle)
        }
        // 没写进项目时，要请 AI 先写入。
        let notWritten = GuardOnboarding.refinePrompt(project: "demo", projectPath: "/p/demo", draft: draft, written: false,
                                                      hubagents: "hubagents", specPath: nil)
        XCTAssertTrue(notWritten.contains("还没写进项目"))
        XCTAssertFalse(notWritten.contains("SPEC"))
    }

    func testEditPromptLeavesTheAskToTheHuman() {
        let prompt = GuardOnboarding.editPrompt(project: "demo", projectPath: "/p/demo", files: ["structure.yaml"],
                                                report: nil, hubagents: "hubagents", specPath: nil)
        XCTAssertTrue(prompt.contains(".hubagents/structure.yaml"))
        XCTAssertTrue(prompt.contains("我想改的是：（在这里写）"))
    }
}
