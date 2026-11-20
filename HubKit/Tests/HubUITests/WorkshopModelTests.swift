import HubCore
import HubProjects
import HubPublisher
import XCTest
@testable import HubUI

final class WorkshopModelTests: XCTestCase {

    private func item(_ status: AcceptanceItem.Status, archived: Bool = false) -> AcceptanceItem {
        AcceptanceItem(text: "x", origin: .userPrompt, status: status, archivedAt: archived ? Date() : nil)
    }

    private func session(_ status: SessionStatus) -> AgentSession {
        AgentSession(sessionId: UUID().uuidString, pid: 1, cwd: "/p", status: status, rawStatus: "", kind: .interactive)
    }

    private func lane(_ name: String) -> WorkshopLane {
        WorkshopLane(repo: PublishRepo(id: "/" + name, name: name, checkouts: []))
    }

    /// 归档的、放弃的不在「要验收的东西」里，算进去的话永远到不了「全部通过」。
    func testSummaryIgnoresArchivedAndDropped() {
        let summary = WorkshopModel.summary(of: [
            item(.accepted), item(.confirmed), item(.dropped), item(.open, archived: true),
        ])
        XCTAssertEqual(summary.total, 2)
        XCTAssertTrue(summary.allPassed)
    }

    /// 要人看的排前面：格子只画前十几条，红的不能被绿的挤出去。
    func testSummaryPutsProblemsFirst() {
        let summary = WorkshopModel.summary(of: [item(.accepted), item(.open), item(.claimed), item(.disputed)])
        XCTAssertEqual(summary.marks, [.disputed, .claimed, .open, .passed])
        XCTAssertEqual(summary.passed, 1)
        XCTAssertFalse(summary.allPassed)
    }

    func testEmptyLedgerIsNotAllPassed() {
        XCTAssertFalse(WorkshopModel.summary(of: []).allPassed)
    }

    /// **该你动手的排最前**：等你的会话 > 等你确认的计划 > 正在打包 > 只是在干活。
    func testLanesNeedingYouComeFirst() {
        var working = lane("a-working"); working.sessions = [session(.busy), session(.busy), session(.busy)]
        var building = lane("b-building"); building.stage = .building
        var approval = lane("c-approval"); approval.stage = .awaitingApproval
        var waiting = lane("d-waiting"); waiting.sessions = [session(.waiting)]
        let idle = lane("e-idle")
        let order = WorkshopModel.sorted([idle, working, building, approval, waiting]).map(\.repo.name)
        XCTAssertEqual(order, ["d-waiting", "c-approval", "b-building", "a-working", "e-idle"])
    }

    func testQuietMeansNothingAtAnyStation() {
        XCTAssertTrue(WorkshopModel.isQuiet(lane("x")))
        var configured = lane("x"); configured.hasPublishConfig = true
        XCTAssertFalse(WorkshopModel.isQuiet(configured))
        var withSession = lane("x"); withSession.sessions = [session(.idle)]
        XCTAssertFalse(WorkshopModel.isQuiet(withSession))
    }
}
