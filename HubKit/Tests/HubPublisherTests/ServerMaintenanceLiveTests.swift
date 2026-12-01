import XCTest
@testable import HubPublisher

/// 对本机真实的 server-maintenance 只读跑一遍。`HUB_LIVE_SM=1` 才跑，不写任何文件。
final class ServerMaintenanceLiveTests: XCTestCase {
    func testRealRepository() throws {
        guard ProcessInfo.processInfo.environment["HUB_LIVE_SM"] == "1" else { throw XCTSkip("设 HUB_LIVE_SM=1 才跑") }
        let sm = try XCTUnwrap(ServerMaintenance.locate())
        for server in sm.servers() {
            let r = ServerMaintenance.resolve(alias: server.alias)
            print("LIVE server", server.alias, server.isProduction ? "prod" : "-", r.map { "\($0.user)@\($0.host):\($0.port) keys=\($0.identityFiles.map { ($0 as NSString).lastPathComponent }) jump=\($0.usesJump)" } ?? "unresolved")
        }
        for project in ["erp-admin", "product-editor", "iot-app", "feed-app"] {
            print("LIVE hints", project, sm.projectHints(project: project).map { "\($0.alias) \($0.directory)" })
            print("LIVE history", project, sm.history(project: project).map { "\($0.date) \($0.alias) \($0.action)" })
        }
        let skills = SkillCatalog.discover(directories: [NSHomeDirectory() + "/.claude/skills", sm.skillsDirectory])
        print("LIVE skills", skills.count, SkillCatalog.sorted(skills, for: "erp-admin").prefix(4).map { "\($0.name)@\($0.source)" })
    }
}
