import XCTest
@testable import HubCore

/// 日志落盘：写入格式、按天分文件、超期/超量清理。
/// 全部写在临时目录里 —— 测试绝不能往用户真实的日志目录掺东西。
final class HubLogFileTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hublog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func date(_ text: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: text)!
    }

    func testLineFormatAndDailyFiles() throws {
        let file = HubLogFile(directory: dir)
        file.append(level: .warning, category: "shell", message: "tmux 退出码 1\nstderr：x", at: date("2026-11-29 23:59:58"))
        file.append(level: .info, category: "app", message: "已就绪", at: date("2026-11-30 00:00:01"))
        file.flush()

        let first = try String(contentsOf: dir.appendingPathComponent("hub-2026-11-29.log"), encoding: .utf8)
        XCTAssertEqual(first, "2026-11-29 23:59:58.000 WARN  shell tmux 退出码 1\n  stderr：x\n")
        let second = try String(contentsOf: dir.appendingPathComponent("hub-2026-11-30.log"), encoding: .utf8)
        XCTAssertEqual(second, "2026-11-30 00:00:01.000 INFO  app 已就绪\n")
    }

    func testNilDirectoryWritesNothing() throws {
        let file = HubLogFile(directory: nil)
        file.append(level: .error, category: "app", message: "x")
        file.flush()
        file.setDirectory(dir)
        file.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testPruneDropsFilesOlderThanSevenDays() throws {
        // 先建好、等它跑完 init 里按真实日期做的那次清理，再放文件：不然过了 12-01 这些写死的日期全会被删。
        let logFile = HubLogFile(directory: dir)
        logFile.flush()
        for day in ["2026-11-20", "2026-11-23", "2026-11-24", "2026-11-30"] {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent("hub-\(day).log"))
        }
        // 不是日志文件形状的不碰。
        try Data("keep".utf8).write(to: dir.appendingPathComponent("notes.txt"))

        logFile.prune(now: date("2026-11-30 12:00:00"))

        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(left, ["hub-2026-11-24.log", "hub-2026-11-30.log", "notes.txt"])
    }

    func testPruneDropsOldestWhenOverSizeCap() throws {
        let logFile = HubLogFile(directory: dir)
        logFile.flush()
        let big = Data(count: Int(HubLogFile.maxTotalBytes / 2) + 1)
        for day in ["2026-11-28", "2026-11-29", "2026-11-30"] {
            try big.write(to: dir.appendingPathComponent("hub-\(day).log"))
        }

        logFile.prune(now: date("2026-11-30 12:00:00"))

        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(left, ["hub-2026-11-30.log"])
    }

    func testDayParsing() {
        XCTAssertEqual(HubLogFile.day(ofFileName: "hub-2026-11-30.log"), "2026-11-30")
        XCTAssertNil(HubLogFile.day(ofFileName: "hub-latest.log"))
        XCTAssertNil(HubLogFile.day(ofFileName: "launch.log"))
    }

    /// 测试进程不是 app，默认目录必须是 nil：否则跑一遍测试就往真实日志里写一堆。
    func testDefaultDirectoryIsOffOutsideTheApp() {
        XCTAssertNil(HubLogFile.defaultDirectory)
    }
}
