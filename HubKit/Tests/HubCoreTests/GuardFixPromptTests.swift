import XCTest
@testable import HubCore

final class GuardFixPromptTests: XCTestCase {
    /// 只有事实和要求：每条违规的位置、原话、提示都在，按规则分组，不替项目下结论。
    func testFixPromptListsEveryViolationByRule() {
        let prompt = GuardOnboarding.fixPrompt(
            project: "claude-hub", projectPath: "/p",
            violations: [
                GuardViolation(rule: "HA-LAYOUT", severity: "error", file: "HubKit/Sources/X/A+B.swift",
                               message: "「一个 Swift 模块」这一层不允许 A+B.swift", hint: "文件名用 PascalCase"),
                GuardViolation(rule: "HA-BUDGET-FILE-LINES", severity: "warn", file: "Big.swift", message: "1116 行", hint: nil),
                GuardViolation(rule: "HA-LAYOUT", severity: "error", file: "c.swift", message: "不允许 c.swift", hint: ""),
            ],
            hubagents: "hubagents", specPath: "/spec.md"
        )
        XCTAssertTrue(prompt.contains("2 条违规、1 条提醒"))
        XCTAssertTrue(prompt.contains("HA-LAYOUT：\n- [违规] HubKit/Sources/X/A+B.swift：「一个 Swift 模块」这一层不允许 A+B.swift\n  项目写的提示：文件名用 PascalCase\n- [违规] c.swift：不允许 c.swift"))
        XCTAssertTrue(prompt.contains("- [提醒] Big.swift：1116 行"))
        XCTAssertTrue(prompt.contains("/spec.md"))
        XCTAssertTrue(prompt.contains("`hubagents check`"))
        XCTAssertTrue(prompt.contains("不要自动提交"))
        XCTAssertTrue(prompt.contains("不要为了消掉违规去放宽规则"))
    }
}
