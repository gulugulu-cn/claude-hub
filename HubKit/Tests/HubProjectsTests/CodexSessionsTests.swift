import XCTest
@testable import HubProjects

/// 守 Codex 会话的归组：删"一个会话"必须连带它的子代理文件，且不能误伤别的会话。
final class CodexSessionsTests: XCTestCase {

    private let parent = "01a1f9bb-eae6-77d1-af57-c0557462e4ba"
    private let child = "01a1f9bd-da4d-7af0-8d9c-71938776d72f"
    private let grandchild = "01a1f9be-0457-7db0-b6ec-88282b62fe9c"
    private let other = "01a207ef-d5c8-7b13-aa85-31e6a1329cb6"

    private func file(_ id: String, zst: Bool = false, size: Int64 = 100) -> CodexSessions.FileEntry {
        CodexSessions.FileEntry(
            path: "/s/2026/11/21/rollout-2026-11-21T00-13-28-\(id).jsonl" + (zst ? ".zst" : ""),
            size: size, modified: Date(timeIntervalSince1970: 1000)
        )
    }

    private func row(_ id: String, title: String = "", nickname: String = "", parent: String? = nil)
        -> CodexSessions.ThreadRow {
        CodexSessions.ThreadRow(
            id: id, title: title, name: "", nickname: nickname, cwd: "/Users/x/proj",
            updated: Date(timeIntervalSince1970: 2000), parent: parent
        )
    }

    func testExtractsThreadIDFromBothFileForms() {
        XCTAssertEqual(CodexSessions.threadID(fromFile: file(parent).path), parent)
        XCTAssertEqual(CodexSessions.threadID(fromFile: file(parent, zst: true).path), parent)
        XCTAssertNil(CodexSessions.threadID(fromFile: "/s/notes.txt"))
    }

    func testSubagentsFoldIntoTheirRootSession() {
        let sessions = CodexSessions.group(
            files: [file(parent, size: 100), file(child, zst: true, size: 50),
                    file(grandchild, size: 25), file(other, size: 500)],
            threads: [
                row(parent, title: "修开场动画"),
                row(child, nickname: "Gauss", parent: parent),
                row(grandchild, nickname: "Faraday", parent: child),
                row(other, title: "另一件事"),
            ]
        )

        XCTAssertEqual(sessions.map(\.id), [other, parent], "按大小降序")
        let root = sessions[1]
        XCTAssertEqual(root.title, "修开场动画")
        XCTAssertEqual(root.bytes, 175)
        XCTAssertEqual(root.files.count, 3)
        XCTAssertEqual(root.subagents, 2)
        XCTAssertEqual(root.projectName, "proj")
        XCTAssertEqual(sessions[0].files.count, 1, "别的会话的文件不能被并进来")
    }

    func testOrphanSubagentAndUnknownFileStandAlone() {
        let sessions = CodexSessions.group(
            files: [file(child), file(other)],
            threads: [row(child, nickname: "Gauss", parent: parent)]
        )
        let titles = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.title) })
        XCTAssertEqual(titles[child], "子代理 Gauss", "父线程不在库里时子代理自己成一组")
        XCTAssertEqual(titles[other], "（Codex 索引里没有这条记录）")
    }

    func testTitleSkipsAttachmentPreamble() {
        let title = """
        # Files mentioned by the user:

        ## a.jpg: /var/folders/a.jpg
        Image attachment: true

        ## My request:
        肝功能报告 帮我深度解析下
        """
        XCTAssertEqual(CodexSessions.displayTitle(row(parent, title: title)), "肝功能报告 帮我深度解析下")
    }

    func testParsesSqliteJSON() {
        let json = """
        [{"id":"\(child)","title":"","name":"","nickname":"Gauss","cwd":"/p","updated_at":1795429488,"parent":"\(parent)"},
         {"id":"\(parent)","title":"t","name":"","nickname":"","cwd":"/p","updated_at":1795429400,"parent":null}]
        """
        let rows = CodexSessions.parseThreads(json)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].parent, parent)
        XCTAssertNil(rows[1].parent)
        XCTAssertEqual(rows[0].updated, Date(timeIntervalSince1970: 1795429488))
    }
}
