import XCTest
@testable import HubPublisher

/// 用真 Key 调真模型，会产生少量费用，默认跳过。
/// 日常用发布页的「测试连接」按钮，走的是同一段逻辑；这里留给开发时回归。
final class AgentSandboxLiveTests: XCTestCase {

    private func check(_ engine: AgentEngine, keyVariable: String) throws {
        guard let key = ProcessInfo.processInfo.environment[keyVariable], !key.isEmpty else {
            throw XCTSkip("没设 \(keyVariable)")
        }
        let pin = try XCTUnwrap(PinnedCLI.current(for: engine))
        let runtime = AgentRuntime()
        guard let binary = runtime.installedBinary(for: pin) else {
            throw XCTSkip("\(engine.rawValue) 固定版本没装")
        }
        let outcome = AgentConnectionTest.run(
            engine: engine, binary: binary, apiKey: key, runtimeDirectory: runtime.directory(for: pin)
        )
        XCTAssertEqual(outcome, .passed)
    }

    func testClaude() throws { try check(.claude, keyVariable: "HUB_TEST_ANTHROPIC_KEY") }
    func testCodex() throws { try check(.codex, keyVariable: "HUB_TEST_OPENAI_KEY") }
}
