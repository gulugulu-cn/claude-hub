import XCTest
@testable import HubPublisher

final class AgentRuntimeTests: XCTestCase {

    private var scratch: String!

    override func setUpWithError() throws {
        scratch = NSTemporaryDirectory() + "hub-runtime-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: scratch)
    }

    /// 做一个假 CLI 包。`/bin/sh` 脚本不是 Mach-O，过不了架构校验，正好测拒绝路径。
    private func makeTarball() throws -> String {
        let package = scratch + "/src/package"
        try FileManager.default.createDirectory(atPath: package, withIntermediateDirectories: true)
        let binary = package + "/claude"
        try "#!/bin/sh\necho 1.2.3\n".write(toFile: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
        let tarball = scratch + "/p.tgz"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        task.arguments = ["-czf", tarball, "-C", scratch + "/src", "package"]
        try task.run()
        task.waitUntilExit()
        return tarball
    }

    private func pin(tarball: String, sha512: String) -> PinnedCLI {
        PinnedCLI(
            engine: .claude, version: "1.2.3", architecture: PinnedCLI.currentArchitecture,
            tarballURL: URL(fileURLWithPath: tarball), sha512: sha512, binaryPath: "package/claude"
        )
    }

    private func assertNothingInstalled(_ runtime: AgentRuntime, _ pin: PinnedCLI) throws {
        XCTAssertNil(runtime.installedBinary(for: pin))
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.directory(for: pin)))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: runtime.root)) ?? []
        XCTAssertTrue(leftovers.filter { $0.hasPrefix(".staging") }.isEmpty, "不能留半成品")
    }

    /// **哈希不符必须拒绝，且不留任何东西。**
    func testHashMismatchIsRejected() async throws {
        let tarball = try makeTarball()
        let runtime = AgentRuntime(root: scratch + "/runtime")
        let bad = pin(tarball: tarball, sha512: "AAAA")
        do {
            try await runtime.install(bad)
            XCTFail("哈希不符不能装上")
        } catch {
            XCTAssertEqual(error as? AgentRuntimeError, .hashMismatch)
        }
        try assertNothingInstalled(runtime, bad)
    }

    /// **哈希对但不是对的二进制（脚本、错架构）也要拒绝。**
    func testNonMachOBinaryIsRejected() async throws {
        let tarball = try makeTarball()
        let runtime = AgentRuntime(root: scratch + "/runtime")
        let good = pin(tarball: tarball, sha512: try AgentRuntime.sha512(ofFile: tarball))
        do {
            try await runtime.install(good)
            XCTFail("不是 Mach-O 不能装上")
        } catch {
            guard case .wrongArchitecture = error as? AgentRuntimeError else {
                return XCTFail("应该是架构错误，实际：\(error)")
            }
        }
        try assertNothingInstalled(runtime, good)
    }

    /// 真包、真哈希、真 `--version` 走完整安装路径。包太大不进常规测试，
    /// 用 `HUB_TEST_CLI_TARBALL_<ENGINE>` 指向已下载的 tgz 时才跑。
    func testRealPackagesInstallThroughFullPath() async throws {
        var ran = false
        for engine in AgentEngine.allCases {
            let key = "HUB_TEST_CLI_TARBALL_\(engine.rawValue.uppercased())"
            guard let tarball = ProcessInfo.processInfo.environment[key] else { continue }
            var pinned = try XCTUnwrap(PinnedCLI.current(for: engine))
            pinned.tarballURL = URL(fileURLWithPath: tarball)
            let runtime = AgentRuntime(root: scratch + "/real")
            let binary = try await runtime.install(pinned)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary))
            XCTAssertEqual(runtime.installedBinary(for: pinned), binary)
            ran = true
        }
        if !ran { throw XCTSkip("没给真包路径") }
    }

    /// 中途退出留下的半成品要清掉，已装好的版本不能动。
    func testStaleStagingIsRemovedButInstalledVersionsAreKept() throws {
        let root = scratch + "/runtime"
        let manager = FileManager.default
        try manager.createDirectory(atPath: root + "/.staging-x", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: root + "/claude/1.0", withIntermediateDirectories: true)
        AgentRuntime(root: root).removeStaleStaging()
        XCTAssertFalse(manager.fileExists(atPath: root + "/.staging-x"))
        XCTAssertTrue(manager.fileExists(atPath: root + "/claude/1.0"))
    }

    /// 平台包固定了两个架构，且哈希各不相同（防止复制粘贴漏改）。
    func testPinsCoverBothArchitecturesWithDistinctHashes() {
        for engine in AgentEngine.allCases {
            let pins = PinnedCLI.all.filter { $0.engine == engine }
            XCTAssertEqual(Set(pins.map(\.architecture)), ["arm64", "x86_64"])
            XCTAssertEqual(Set(pins.map(\.sha512)).count, 2)
            for pin in pins {
                XCTAssertEqual(pin.tarballURL.scheme, "https")
                XCTAssertTrue(pin.tarballURL.path.contains("darwin"), "必须是平台包")
                // base64 的 sha512 固定 88 字符。少了说明抄错了。
                XCTAssertEqual(pin.sha512.count, 88)
            }
        }
    }

    func testMachOReaderRecognizesThinAndFat() {
        // thin arm64，小端
        var thin = Data([0xcf, 0xfa, 0xed, 0xfe])
        thin.append(contentsOf: [0x0c, 0x00, 0x00, 0x01])
        XCTAssertEqual(MachO.architectures(in: thin), ["arm64"])

        // fat，大端：两个架构，每条 20 字节
        var fat = Data([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2])
        fat.append(contentsOf: [0x01, 0, 0, 0x07] + [UInt8](repeating: 0, count: 16))
        fat.append(contentsOf: [0x01, 0, 0, 0x0c] + [UInt8](repeating: 0, count: 16))
        XCTAssertEqual(MachO.architectures(in: fat), ["x86_64", "arm64"])

        XCTAssertEqual(MachO.architectures(in: Data("#!/bin/sh".utf8)), [])
    }
}
