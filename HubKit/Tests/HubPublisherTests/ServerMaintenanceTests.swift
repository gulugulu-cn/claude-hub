import XCTest
@testable import HubPublisher

/// 读 server-maintenance：服务器清单、`ssh -G`、memory 里的项目表和操作历史、回写。
final class ServerMaintenanceTests: XCTestCase {

    private var root: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hub-sm-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root + "/memory", withIntermediateDirectories: true)
        try """
        # 服务器清单
        servers:
          # === Acme ===
          - alias: prod-kr
            label: "Acme 韩国"
            group: acme
            tags: [production, nodejs, pm2]

          - alias: tengtest   # 测试机
            label: '腾讯云测试'
            tags: []
        """.write(toFile: root + "/servers.yaml", atomically: true, encoding: .utf8)
        try Self.memory.write(toFile: root + "/memory/prod-kr.md", atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    static let memory = """
    # prod-kr

    ## PM2 项目（历史）

    | 项目名 | 目录 | 进程管理 | 端口 | 状态 |
    |--------|------|---------|------|------|
    | iot-app | /data/code/iot-aws-running | PM2 | 3000 | 停 |

    ## 关键目录

    ```
    /data/code/                              # 项目代码主目录
      ├── erp-admin/                         # ERP
      │   ├── deploy/docker-compose/         # 部署配置
      └── product-editor/            # SpuKit
    ```

    ## erp-admin 部署详情

    - **部署方式**: Docker Compose（在 `deploy/docker-compose/` 目录执行）

    ## 操作历史

    | 日期 | 操作 | 操作人 | 结果 |
    |------|------|--------|------|
    | 2026-03-02 | erp-admin 部署 | Claude | 成功: rebuild |
    | 2026-02-27 | 健康检查 | Claude | 正常 |
    | 2026-03-04 | erp-admin 部署 | Worker-3 | 成功: server rebuild 172s |

    ## 附录

    尾巴不能动。
    """

    func testParsesServers() {
        let servers = ServerMaintenance(root: root).servers()
        XCTAssertEqual(servers.map(\.alias), ["prod-kr", "tengtest"])
        XCTAssertEqual(servers[0].label, "Acme 韩国")
        XCTAssertEqual(servers[0].tags, ["production", "nodejs", "pm2"])
        XCTAssertTrue(servers[0].isProduction)
        XCTAssertEqual(servers[1].label, "腾讯云测试")
        XCTAssertFalse(servers[1].isProduction)
    }

    func testParsesSSHConfigDump() throws {
        let resolved = try XCTUnwrap(ServerMaintenance.parseResolved("""
        host prod-kr
        hostname 198.51.100.2
        user ubuntu
        port 2222
        identityfile ~/.ssh/kr.pem
        proxycommand none
        """))
        XCTAssertEqual(resolved.host, "198.51.100.2")
        XCTAssertEqual(resolved.user, "ubuntu")
        XCTAssertEqual(resolved.port, 2222)
        XCTAssertEqual(resolved.identityFiles, [NSHomeDirectory() + "/.ssh/kr.pem"])
        XCTAssertFalse(resolved.usesJump)
        XCTAssertTrue(ServerMaintenance.parseResolved("hostname x\nproxyjump bastion")!.usesJump)
    }

    /// 表格里的、目录树里的都要能认出来；目录树里 `deploy/docker-compose/` 这种子目录不能当成项目目录。
    func testProjectHints() {
        let sm = ServerMaintenance(root: root)
        XCTAssertEqual(sm.projectHints(project: "iot-app").map(\.directory), ["/data/code/iot-aws-running"])
        XCTAssertEqual(sm.projectHints(project: "erp-admin").map(\.directory), ["/data/code/erp-admin"])
        XCTAssertEqual(sm.projectHints(project: "ERP_admin").first?.alias, "prod-kr")
        XCTAssertTrue(sm.projectHints(project: "unknown").isEmpty)
    }

    func testHistoryNewestFirst() {
        let history = ServerMaintenance(root: root).history(project: "erp-admin")
        XCTAssertEqual(history.map(\.date), ["2026-03-04", "2026-03-02"])
        XCTAssertEqual(history.first?.actor, "Worker-3")
    }

    func testAppendHistoryInsertsAtTableEndOnly() throws {
        let sm = ServerMaintenance(root: root)
        guard case .success = sm.appendHistory(alias: "prod-kr", date: "2026-11-20", action: "erp-admin 部署 abc|def", result: "成功") else {
            return XCTFail("没写进去")
        }
        let text = try String(contentsOfFile: root + "/memory/prod-kr.md", encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        let row = try XCTUnwrap(lines.firstIndex { $0.contains("2026-11-20") })
        XCTAssertTrue(lines[row - 1].contains("2026-03-04"), "要插在表的最后一行后面")
        XCTAssertEqual(lines[row], "| 2026-11-20 | erp-admin 部署 abc/def | Vibe Foreman 发布器 | 成功 |", "竖线要换掉，不然表格错列")
        XCTAssertTrue(text.hasSuffix("尾巴不能动。"))
        XCTAssertEqual(text.replacingOccurrences(of: lines[row] + "\n", with: ""), Self.memory)
    }

    func testAppendHistoryWithoutTableWritesNothing() throws {
        let path = root + "/memory/tengtest.md"
        try "# tengtest\n\n## 操作历史\n\n还没有记录\n".write(toFile: path, atomically: true, encoding: .utf8)
        let before = try String(contentsOfFile: path, encoding: .utf8)
        let result = ServerMaintenance(root: root).appendHistory(alias: "tengtest", date: "d", action: "a", result: "r")
        guard case .failure(.noHistoryTable) = result else { return XCTFail("没有表不该写：\(result)") }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), before)
    }

    func testLocateNeedsServersYaml() {
        XCTAssertEqual(ServerMaintenance.locate(registeredPath: root)?.root, root)
        XCTAssertNil(ServerMaintenance.locate(registeredPath: root + "/memory").flatMap { $0.root == root + "/memory" ? $0 : nil })
    }
}
