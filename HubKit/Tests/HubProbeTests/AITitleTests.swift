import XCTest
@testable import HubProbe

/// 会话标题（`ai-title`）的读取。
///
/// 用户要岛上的会话名和 iTerm 标签一致；iTerm 标签就是 Claude 写的 `ai-title`。
final class AITitleTests: XCTestCase {

    private func lines(_ raw: [String]) -> [Data] { raw.map { Data($0.utf8) } }

    /// **取最后一条。** Claude 会随对话改标题，取第一条就会一直显示过时的名字。
    func testTakesLastTitle() {
        let title = TranscriptReader.lastAITitle(in: lines([
            #"{"type":"ai-title","aiTitle":"旧标题","sessionId":"s"}"#,
            #"{"type":"assistant","message":{"content":[]}}"#,
            #"{"type":"ai-title","aiTitle":"Vibe-foreman 最新分支本地环境","sessionId":"s"}"#,
            #"{"type":"user","message":{"content":"hi"}}"#,
        ]))
        XCTAssertEqual(title, "Vibe-foreman 最新分支本地环境")
    }

    /// 正文里提到 "ai-title" 的消息（比如在讨论这个功能本身）不能被当成标题 ——
    /// 字节过滤只是快路径，必须再按 `type` 确认。
    func testMentionInMessageIsNotTitle() {
        let title = TranscriptReader.lastAITitle(in: lines([
            #"{"type":"ai-title","aiTitle":"真的标题"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"读 \"ai-title\" 这一行"}]}}"#,
        ]))
        XCTAssertEqual(title, "真的标题")
    }

    func testBlankOrMissingTitleIgnored() {
        XCTAssertNil(TranscriptReader.lastAITitle(in: lines([
            #"{"type":"ai-title","aiTitle":"   "}"#,
            #"{"type":"user"}"#,
        ])))
    }

    /// 标题在尾部窗口之外时要能翻倍找回来（被一个大工具结果撑开的情形）。
    func testFindsTitleBeyondFirstWindow() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-title-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let big = String(repeating: "x", count: 3000)
        let body = #"{"type":"ai-title","aiTitle":"远处的标题"}"# + "\n"
            + #"{"type":"user","message":{"content":""# + big + #""}}"# + "\n"
        try body.write(to: url, atomically: true, encoding: .utf8)
        let reader = TranscriptReader(tailBytes: 1024)
        XCTAssertEqual(reader.aiTitle(url: url), "远处的标题")
    }
}
