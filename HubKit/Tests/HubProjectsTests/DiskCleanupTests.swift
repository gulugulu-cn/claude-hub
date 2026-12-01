import XCTest
@testable import HubProjects

/// 守磁盘清理的删除边界：删哪些、留哪些、算多少。
///
/// 清理是这个 app 里唯一会批量删用户文件的功能，边界错一点就是事故，
/// 所以真删文件的路径全在临时目录里跑一遍。
final class DiskCleanupTests: XCTestCase {

    private var root: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func write(_ relative: String, bytes: Int = 10_000, age days: Double = 0) throws {
        let path = root + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try Data(repeating: 7, count: bytes).write(to: URL(fileURLWithPath: path))
        let date = Date().addingTimeInterval(-days * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    private func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: root + "/" + relative)
    }

    // MARK: - 清空目录

    func testEmptyDirectoriesKeepsRootAndSkipsKeptChildren() throws {
        try write("cache/a.bin")
        try write("cache/sub/b.bin")
        try write("cache/org.sparkle-project.Sparkle/updater.bin")
        let target = CleanupTarget(
            id: "t", group: .codex, title: "t", detail: "", risk: .safe,
            action: .emptyDirectories([root + "/cache"], keep: ["org.sparkle-project.Sparkle"])
        )

        let estimate = DiskCleanup.measure(target)
        let outcome = DiskCleanup.clean(target)

        XCTAssertGreaterThanOrEqual(estimate.bytes, 20_000)
        XCTAssertEqual(outcome.freed, estimate.bytes)
        XCTAssertNil(outcome.error)
        XCTAssertTrue(exists("cache"), "目录本身要留着，工具发现缓存目录不存在会报错")
        XCTAssertFalse(exists("cache/a.bin"))
        XCTAssertFalse(exists("cache/sub"))
        XCTAssertTrue(exists("cache/org.sparkle-project.Sparkle/updater.bin"), "更新程序目录不能动")
    }

    func testMissingDirectoryIsZeroNotError() {
        let target = CleanupTarget(
            id: "t", group: .build, title: "t", detail: "", risk: .safe,
            action: .emptyDirectories([root + "/nope"])
        )
        XCTAssertEqual(DiskCleanup.measure(target).bytes, 0)
        XCTAssertEqual(DiskCleanup.clean(target), CleanupOutcome(freed: 0))
    }

    // MARK: - 旧文件

    func testOldFilesOnlyDeletesFilesPastCutoff() throws {
        try write("sessions/2026/10/01/old.jsonl.zst", age: 30)
        try write("sessions/2026/11/20/edge.jsonl", age: 8)
        try write("sessions/2026/11/25/fresh.jsonl", age: 1)
        let target = CleanupTarget(
            id: "t", group: .codex, title: "t", detail: "", risk: .careful,
            action: .oldFiles([root + "/sessions"], days: 7)
        )

        let estimate = DiskCleanup.measure(target)
        let outcome = DiskCleanup.clean(target)

        XCTAssertEqual(outcome.freed, estimate.bytes)
        XCTAssertGreaterThanOrEqual(outcome.freed, 20_000)
        XCTAssertFalse(exists("sessions/2026/10/01/old.jsonl.zst"))
        XCTAssertFalse(exists("sessions/2026/11/20/edge.jsonl"))
        XCTAssertTrue(exists("sessions/2026/11/25/fresh.jsonl"), "近期会话可能还要 resume")
        XCTAssertFalse(exists("sessions/2026/10"), "删空的日期目录要一起收掉")
        XCTAssertTrue(exists("sessions"), "根目录本身留着")
    }

    // MARK: - Docker 输出解析

    func testParsesDockerSizes() {
        XCTAssertEqual(DiskCleanup.parseDockerSize("0B"), 0)
        XCTAssertEqual(DiskCleanup.parseDockerSize("63B"), 63)
        XCTAssertEqual(DiskCleanup.parseDockerSize("12.5kB"), 12_500)
        XCTAssertEqual(DiskCleanup.parseDockerSize("523.1MB"), 523_100_000)
        XCTAssertEqual(DiskCleanup.parseDockerSize("3.965GB"), 3_965_000_000)
        XCTAssertNil(DiskCleanup.parseDockerSize("abc"))
    }

    func testParsesPruneOutputs() {
        let prune = "Deleted Images:\nuntagged: x\n\nTotal reclaimed space: 523.1MB\n"
        XCTAssertEqual(DiskCleanup.parseLabeledSize(prune, label: "Total reclaimed space:"), 523_100_000)
        // buildx prune 的格式不一样：表头 + "Total:\t39.36GB"
        let buildx = "ID\tRECLAIMABLE\tSIZE\nabc\ttrue\t1GB\nTotal:\t39.36GB\n"
        XCTAssertEqual(DiskCleanup.parseLabeledSize(buildx, label: "Total:"), 39_360_000_000)
    }

    /// `docker system df` 的 Reclaimable 把运行中容器在用的镜像也算进去，
    /// 估算必须自己算：只算真能删掉的。
    func testDockerIdleCountsOnlyWhatPruneRemoves() {
        let json = """
        {"Images":[
          {"Repository":"redis","Tag":"7-alpine","ID":"sha256:aaa","UniqueSize":"40MB"},
          {"Repository":"rabbitmq","Tag":"3.13","ID":"sha256:bbb","UniqueSize":"233MB"},
          {"Repository":"redis","Tag":"latest","ID":"sha256:ccc","UniqueSize":"161MB"}
        ],
        "Containers":[
          {"Image":"redis:7-alpine","State":"running","Size":"63B"},
          {"Image":"redis","State":"running","Size":"1kB"},
          {"Image":"rabbitmq:3.13","State":"exited","Size":"5MB"}
        ],
        "Volumes":[
          {"Name":"infra_pgdata","Links":"0","Size":"90MB"},
          {"Name":"\(String(repeating: "a1", count: 32))","Links":"0","Size":"300MB"},
          {"Name":"\(String(repeating: "b2", count: 32))","Links":"1","Size":"100MB"}
        ],
        "BuildCache":[]}
        """
        // 停止的容器 5MB + 只被停止容器用的 rabbitmq 233MB + 没人挂的匿名卷 300MB。
        // 有名字的 infra_pgdata 不删，所以不算。
        XCTAssertEqual(DiskCleanup.dockerIdleBytes(json), 538_000_000)
    }

    // MARK: - 详情

    func testDirectoryDetailsListChildrenBySizeAndSkipKept() throws {
        try write("cache/small.bin", bytes: 5_000)
        try write("cache/big/a.bin", bytes: 200_000)
        try write("cache/org.sparkle-project.Sparkle/u.bin", bytes: 900_000)
        let target = CleanupTarget(
            id: "t", group: .codex, title: "t", detail: "", risk: .safe,
            action: .emptyDirectories([root + "/cache"], keep: ["org.sparkle-project.Sparkle"])
        )
        let rows = DiskCleanup.details(target)
        XCTAssertEqual(rows.map(\.name), ["big", "small.bin"], "保留项不列，按大小降序")
        XCTAssertEqual(rows.reduce(0) { $0 + $1.bytes }, DiskCleanup.measure(target).bytes)
        XCTAssertTrue(exists("cache/small.bin"), "看详情不能删东西")
    }

    func testCleaningPickedDetailsOnlyRemovesThose() throws {
        try write("cache/keep.bin", bytes: 5_000)
        try write("cache/big/a.bin", bytes: 200_000)
        let target = CleanupTarget(
            id: "t", group: .build, title: "t", detail: "", risk: .safe,
            action: .emptyDirectories([root + "/cache"])
        )
        let picked = DiskCleanup.details(target).filter { $0.name == "big" }

        let outcome = DiskCleanup.clean(picked, of: target)

        XCTAssertNil(outcome.error)
        XCTAssertGreaterThanOrEqual(outcome.freed, 200_000)
        XCTAssertFalse(exists("cache/big"))
        XCTAssertTrue(exists("cache/keep.bin"), "没勾的不能动")
    }

    func testDockerIdleItemsMatchEstimate() {
        let json = """
        {"Images":[{"Repository":"rabbitmq","Tag":"3.13","ID":"sha256:bbb","UniqueSize":"233MB"}],
         "Containers":[{"Names":"rabbit-mcp","Image":"rabbitmq:3.13","State":"exited","Size":"5MB"}],
         "Volumes":[]}
        """
        let items = DiskCleanup.dockerIdleItems(json)
        XCTAssertEqual(Set(items.map(\.name)), ["rabbit-mcp", "rabbitmq:3.13"])
        XCTAssertEqual(items.reduce(0) { $0 + $1.bytes }, DiskCleanup.dockerIdleBytes(json))
    }

    // MARK: - 清单

    func testCatalogStaysInsideHomeAndIdsAreUnique() {
        let home = "/Users/someone"
        let catalog = DiskCleanup.catalog(home: home)
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count)
        for target in catalog {
            switch target.action {
            case .emptyDirectories(let roots, _), .oldFiles(let roots, _):
                for path in roots {
                    XCTAssertTrue(path.hasPrefix(home + "/"), "\(target.id) 跑出了家目录：\(path)")
                    XCTAssertNotEqual(path, home + "/Library", "\(target.id) 范围太大")
                }
            case .dockerBuildCache, .dockerIdle:
                break
            }
        }
    }
}
