import XCTest
@testable import HubPublisher

final class StreamingProcessTests: XCTestCase {

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()

        func add(_ stream: StreamingProcess.Stream, _ data: Data) {
            lock.withLock {
                if stream == .stdout { out.append(data) } else { err.append(data) }
            }
        }
        var stdout: String { lock.withLock { String(decoding: out, as: UTF8.self) } }
        var stderr: String { lock.withLock { String(decoding: err, as: UTF8.self) } }
    }

    private func sh(
        _ script: String,
        env: [String: String] = [:],
        timeout: TimeInterval? = nil
    ) -> (StreamingProcess.Termination, Collector) {
        let collector = Collector()
        let process = StreamingProcess(
            .init(executable: "/bin/sh", arguments: ["-c", script], environment: env, timeout: timeout)
        ) { collector.add($0, $1) }
        return (process.run(), collector)
    }

    func testCapturesBothStreamsAndExitCode() {
        let (result, output) = sh("echo out; echo err >&2; exit 3")
        XCTAssertEqual(result.status, 3)
        XCTAssertTrue(result.answered)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(output.stdout, "out\n")
        XCTAssertEqual(output.stderr, "err\n")
    }

    /// **环境是整份替换，不是合并。**
    ///
    /// 合并的话 App 的环境（含 `SSH_AUTH_SOCK`）会漏进沙盒，而这个错误
    /// 不会报错，只会让 AI 悄悄用上宿主机的 ssh-agent。
    func testEnvironmentIsReplacedNotMerged() {
        setenv("HUB_TEST_LEAK", "leaked", 1)
        defer { unsetenv("HUB_TEST_LEAK") }
        let (_, output) = sh("echo \"[$HUB_TEST_LEAK][$MINE]\"", env: ["MINE": "yes"])
        XCTAssertEqual(output.stdout, "[][yes]\n")
    }

    /// **App 打开的 fd 不能进子进程。** Seatbelt 管路径，管不到已打开的 fd。
    func testParentFileDescriptorsAreNotInherited() throws {
        let path = NSTemporaryDirectory() + "hub-fd-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path, contents: Data("secret".utf8))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        let (result, output) = sh("cat <&\(fd)")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(output.stdout, "")
    }

    func testSpawnFailureIsNotAnAnswer() {
        let process = StreamingProcess(.init(executable: "/不存在", arguments: [])) { _, _ in }
        let result = process.run()
        XCTAssertFalse(result.launched)
        XCTAssertFalse(result.answered)
        XCTAssertNotNil(result.spawnError)
    }

    func testTimeoutIsReportedAsNoAnswer() {
        let (result, _) = sh("sleep 30", timeout: 0.2)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.answered)
    }

    /// **取消要杀整组。** 构建工具的孙进程留下来就是「发布取消了但还在跑」。
    func testCancelKillsGrandchildren() throws {
        let marker = NSTemporaryDirectory() + "hub-pid-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: marker) }
        let process = StreamingProcess(
            .init(
                executable: "/bin/sh",
                arguments: ["-c", "sleep 60 & echo $! > \(marker); wait"]
            )
        ) { _, _ in }

        let finished = expectation(description: "结束")
        let box = TerminationBox()
        DispatchQueue.global().async {
            box.value = process.run()
            finished.fulfill()
        }

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker), Date() < deadline { usleep(20_000) }
        usleep(50_000)
        let text = try String(contentsOfFile: marker, encoding: .utf8)
        let grandchild = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(grandchild, 0), 0, "孙进程应该正在跑")

        process.cancel()
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(box.value?.cancelled, true)

        let goneBy = Date().addingTimeInterval(4)
        while kill(grandchild, 0) == 0, Date() < goneBy { usleep(50_000) }
        XCTAssertNotEqual(kill(grandchild, 0), 0, "孙进程必须被一起杀掉")
    }

    /// **脱离进程组的后台进程不能把发布挂死。**
    ///
    /// 它攥着管道写端，读 EOF 永远等不到。`Shell.run` 的 `group.wait()`
    /// 就有这个隐患；这里必须在宽限期后返回，残留交给 ProcessSweeper。
    func testDetachedGrandchildHoldingPipeDoesNotHang() {
        let started = Date()
        let python = "import os,time\nif os.fork()==0:\n  os.setsid(); time.sleep(5)\n"
        let (result, _) = sh("/usr/bin/python3 -c '\(python)'; echo done")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "不能等孙进程退出")
        XCTAssertEqual(result.status, 0)
    }

    /// 输出超过管道缓冲（64KB）不能死锁。
    func testLargeOutputDoesNotDeadlock() {
        let (result, output) = sh("/usr/bin/yes x | /usr/bin/head -c 500000")
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(output.stdout.utf8.count, 500_000)
    }
}

private final class TerminationBox: @unchecked Sendable {
    var value: StreamingProcess.Termination?
}
