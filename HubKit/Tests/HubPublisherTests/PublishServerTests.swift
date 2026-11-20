import CryptoKit
import HubProjects
import XCTest
@testable import HubPublisher

@MainActor
final class PublishServerStoreTests: XCTestCase {

    private var directory: URL!
    private let source = VaultKeySource.fixed(SymmetricKey(size: .bits256))
    private let pin = HostKeyPin(
        knownHostsLines: ["example.com ssh-ed25519 AAAA"],
        fingerprints: [.init(keyType: "ED25519", sha256: "SHA256:abc")]
    )

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hub-servers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var fileURL: URL { directory.appendingPathComponent("publisher.dat") }

    private func makeStore() -> PublisherStore {
        PublisherStore(
            url: fileURL,
            keys: source,
            runtime: AgentRuntime(root: directory.appendingPathComponent("runtime").path)
        )
    }

    private func server(role: ServerRole = .staging) -> PublishServer {
        PublishServer(name: "测试机", host: "example.com", port: 22, user: "deploy", role: role)
    }

    /// **老版本写的文件只有 apiKeys。** 解析失败的话文件会被改名，已存的 Key 就没了。
    func testFileWrittenByPreviousVersionStillLoads() throws {
        struct OldPayload: Codable { var apiKeys: [String: String] }
        let file = EncryptedFile<OldPayload>(url: fileURL, context: "publisher.v1", keys: source)
        XCTAssertTrue(file.save(OldPayload(apiKeys: ["claude": "sk-ant-abcdefgh1234"])))

        let store = makeStore()
        XCTAssertEqual(store.vaultState, .loaded)
        XCTAssertEqual(store.keyHint(for: .claude), "…1234")
        XCTAssertTrue(store.servers.isEmpty)
    }

    func testServerSurvivesRestart() {
        let original = server()
        XCTAssertTrue(makeStore().saveServer(original))
        XCTAssertEqual(makeStore().servers, [original])
    }

    func testInvalidServerIsNotSaved() {
        let store = makeStore()
        var bad = server()
        bad.host = "-oProxyCommand=evil"
        XCTAssertFalse(store.saveServer(bad))
        XCTAssertTrue(store.servers.isEmpty)
    }

    /// 从表单来的 draft 不能给服务器塞指纹，指纹只能走「获取 → 人核对 → 固定」。
    func testSavingCannotInjectHostKey() {
        let store = makeStore()
        var new = server()
        new.hostKey = pin
        store.saveServer(new)
        XCTAssertNil(store.servers.first?.hostKey)
    }

    /// **新地址是另一台机器，旧指纹不能接着用。**
    func testChangingAddressClearsPin() throws {
        let store = makeStore()
        var saved = server()
        store.saveServer(saved)
        try setPin(in: store, id: saved.id)
        XCTAssertNotNil(store.servers.first?.hostKey)

        saved.name = "改个名"
        store.saveServer(saved)
        XCTAssertNotNil(store.servers.first?.hostKey, "只改名字不该清指纹")

        saved.host = "other.example.com"
        store.saveServer(saved)
        XCTAssertNil(store.servers.first?.hostKey)
    }

    /// 没扫描过不能固定。
    func testCannotTrustWithoutScan() {
        let store = makeStore()
        let saved = server()
        store.saveServer(saved)
        XCTAssertFalse(store.trustScannedHostKey(serverID: saved.id))
    }

    func testProductionIsNeverOfferedAsBuildServer() {
        let store = makeStore()
        store.saveServer(server(role: .production))
        store.saveServer(server(role: .build))
        XCTAssertEqual(store.buildServers.map(\.role), [.build])
    }

    /// **选的时候不是生产机，之后改了角色**，检查也要拦住。
    func testRoleChangedToProductionFailsReadiness() {
        let store = makeStore()
        var builder = server(role: .build)
        store.saveServer(builder)
        let project = Project(name: "p", path: "/tmp/p")
        store.setConfig(
            ProjectPublishConfig(buildMode: .remote, buildServerID: builder.id),
            for: project
        )
        builder.role = .production
        store.saveServer(builder)

        let item = store.readiness(for: project, directoryExists: true).first { $0.title == "构建机" }
        XCTAssertEqual(item?.problem?.contains("生产机"), true)
    }

    func testLocalBuildDoesNotRequireBuildServer() {
        let store = makeStore()
        let project = Project(name: "p", path: "/tmp/p")
        store.setConfig(ProjectPublishConfig(buildMode: .local), for: project)
        let titles = store.readiness(for: project, directoryExists: true).map(\.title)
        XCTAssertFalse(titles.contains("构建机"))
    }

    func testRemovingServerClearsProjectReferences() throws {
        let store = makeStore()
        let saved = server()
        store.saveServer(saved)
        let project = Project(name: "p", path: "/tmp/p")
        store.setConfig(ProjectPublishConfig(targetServerID: saved.id), for: project)
        store.removeServer(id: saved.id)
        XCTAssertNil(makeStore().config(for: project).targetServerID)
    }

    func testRelativeRemotePathFailsReadiness() {
        let store = makeStore()
        let project = Project(name: "p", path: "/tmp/p")
        store.setConfig(ProjectPublishConfig(remotePath: "srv/app"), for: project)
        let item = store.readiness(for: project, directoryExists: true).first { $0.title == "部署目录" }
        XCTAssertFalse(item?.passed ?? true)
    }

    /// 走真的扫描路径很慢且要联网，这里用文件直接写一个已固定的版本。
    private func setPin(in store: PublisherStore, id: UUID) throws {
        store.setHostKeyForTesting(pin, serverID: id)
    }
}

final class PublishServerValidationTests: XCTestCase {

    func testHostRejectsOptionsAndConfigInjection() {
        XCTAssertTrue(PublishServer.isValidHost("10.0.0.8"))
        XCTAssertTrue(PublishServer.isValidHost("deploy.example.com"))
        XCTAssertTrue(PublishServer.isValidHost("::1"))
        XCTAssertFalse(PublishServer.isValidHost("-oProxyCommand=x"))
        XCTAssertFalse(PublishServer.isValidHost("a\n  ProxyCommand x"))
        XCTAssertFalse(PublishServer.isValidHost("a b"))
        XCTAssertFalse(PublishServer.isValidHost(""))
    }

    func testUserRejectsOptionsAndConfigInjection() {
        XCTAssertTrue(PublishServer.isValidUser("deploy"))
        XCTAssertTrue(PublishServer.isValidUser("ec2-user"))
        XCTAssertFalse(PublishServer.isValidUser("-l"))
        XCTAssertFalse(PublishServer.isValidUser("a\nb"))
    }

    /// 对方返回的内容不可信：别的主机名、带标记的行都不能进 known_hosts。
    func testKnownHostsParsingOnlyKeepsThisHost() {
        let text = """
        # example.com:22 SSH-2.0-OpenSSH_10.0
        example.com ssh-ed25519 AAAA
        other.com ssh-ed25519 BBBB
        @cert-authority example.com ssh-ed25519 CCCC
        example.com ssh-rsa DDDD extra
        """
        XCTAssertEqual(
            HostKeyScanner.parseKnownHosts(text, expectedName: "example.com"),
            ["example.com ssh-ed25519 AAAA"]
        )
    }

    func testFingerprintParsingHandlesCommentsWithSpaces() {
        XCTAssertEqual(
            SSHKeyInspector.parseFingerprint("256 SHA256:abc my laptop key (ED25519)"),
            .init(keyType: "ED25519", sha256: "SHA256:abc")
        )
        XCTAssertNil(SSHKeyInspector.parseFingerprint("The agent has no identities."))
    }

    func testHealthParsesLinuxProbe() {
        let health = ServerHealth.parse("""
        os=Linux 5.15.0-91-generic x86_64
        load=3.80
        cpus=4
        mem=7300 7950
        disk=93% 2400000
        docker=6
        uptime=864000
        """)
        XCTAssertEqual(health.system, "Linux 5.15.0-91-generic x86_64")
        XCTAssertEqual(health.loadFraction ?? 0, 0.95, accuracy: 0.001)
        XCTAssertEqual(health.memoryFraction ?? 0, 0.918, accuracy: 0.001)
        XCTAssertEqual(health.diskUsedPercent, 93)
        XCTAssertEqual(health.containers, 6)
        XCTAssertTrue(health.needsAttention)
    }

    /// 没有 docker、不是 Linux 的机器，取不到的项留空，其余照常。
    func testHealthToleratesMissingValues() {
        let health = ServerHealth.parse("os=Darwin 25.2.0 arm64\nload=1.83\ncpus=10\nmem=\ndisk=14% 78000000\ndocker=\nuptime=\n")
        XCTAssertNil(health.memoryFraction)
        XCTAssertNil(health.containers)
        XCTAssertEqual(health.diskUsedPercent, 14)
        XCTAssertFalse(health.needsAttention)
    }

    func testNormalizeRepairsCopiedKeys() {
        XCTAssertEqual(SSHKeyInspector.normalize("a\r\nb"), "a\nb\n")
    }
}

/// 真的起一个 sshd，走完整链路。不需要外部服务器。
final class SSHIntegrationTests: XCTestCase {

    private var lab: URL!
    private var sshd: Process?
    private let port = Int.random(in: 42000..<48000)

    private func tool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(path) \(arguments)")
    }

    private func makeKey(_ name: String, passphrase: String = "") throws -> String {
        let path = lab.appendingPathComponent(name).path
        try tool("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", passphrase, "-C", name, "-f", path])
        return try String(contentsOfFile: path, encoding: .utf8)
    }

    override func setUpWithError() throws {
        lab = FileManager.default.temporaryDirectory.appendingPathComponent("hub-sshlab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: lab, withIntermediateDirectories: true)
        _ = try makeKey("hostkey")
    }

    override func tearDownWithError() throws {
        sshd?.terminate()
        sshd?.waitUntilExit()
        try? FileManager.default.removeItem(at: lab)
    }

    /// `authorized` 是允许登录的公钥。
    private func startServer(authorized: [String]) throws {
        let authorizedPath = lab.appendingPathComponent("authorized").path
        try authorized.joined(separator: "\n").appending("\n")
            .write(toFile: authorizedPath, atomically: true, encoding: .utf8)
        let config = lab.appendingPathComponent("sshd_config")
        try """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(lab.appendingPathComponent("hostkey").path)
        PidFile none
        UsePAM no
        StrictModes no
        AuthorizedKeysFile \(authorizedPath)
        PasswordAuthentication no
        KbdInteractiveAuthentication no

        """.write(to: config, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", config.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        sshd = process
        usleep(500_000)
    }

    private func inspected(_ key: String, passphrase: String? = nil) throws -> SSHKeyInspector.Inspected {
        try SSHKeyInspector.inspect(privateKey: key, passphrase: passphrase).get()
    }

    private func server(pin: HostKeyPin? = nil) -> PublishServer {
        PublishServer(
            name: "lab", host: "127.0.0.1", port: port, user: NSUserName(),
            role: .staging, hostKey: pin
        )
    }

    private func identity(_ key: SSHKeyInspector.Inspected) -> SSHIdentity {
        SSHIdentity(name: "k", publicKey: key.publicKey, fingerprint: key.fingerprint, keyType: key.keyType)
    }

    func testInspectAcceptsKeyAndRepairsMissingNewline() throws {
        let key = try makeKey("plain")
        let result = try inspected(key.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(result.keyType, "ED25519")
        XCTAssertTrue(result.publicKey.hasPrefix("ssh-ed25519 "))
        XCTAssertFalse(result.publicKey.contains("plain"), "公钥里的注释常含用户名和主机名，不留")
        XCTAssertTrue(result.fingerprint.hasPrefix("SHA256:"))
    }

    func testInspectExplainsPassphraseProblems() throws {
        let key = try makeKey("locked", passphrase: "pw123")
        XCTAssertEqual(
            SSHKeyInspector.inspect(privateKey: key, passphrase: nil).failure,
            .passphraseRequired
        )
        XCTAssertEqual(
            SSHKeyInspector.inspect(privateKey: key, passphrase: "wrong").failure,
            .wrongPassphrase
        )
        XCTAssertNoThrow(try inspected(key, passphrase: "pw123"))
    }

    func testInspectRejectsPublicKeyAndGarbage() throws {
        _ = try makeKey("plain")
        let publicKey = try String(
            contentsOf: lab.appendingPathComponent("plain.pub"), encoding: .utf8
        )
        XCTAssertEqual(SSHKeyInspector.inspect(privateKey: publicKey, passphrase: nil).failure, .publicKeyGiven)
        XCTAssertEqual(SSHKeyInspector.inspect(privateKey: "not a key", passphrase: nil).failure, .invalidFormat)
        XCTAssertEqual(SSHKeyInspector.inspect(privateKey: "  \n", passphrase: nil).failure, .empty)
    }

    func testFullPathScanPinConnect() throws {
        let key = try inspected(try makeKey("plain"))
        try startServer(authorized: [key.publicKey])
        let pin = try HostKeyScanner.scan(server()).get()
        XCTAssertEqual(pin.fingerprints.first?.keyType, "ED25519")

        let outcome = SSHConnectionTest.run(
            server: server(pin: pin), identity: identity(key),
            secret: SSHIdentitySecret(privateKey: key.privateKey, passphrase: nil)
        )
        guard case .connected(let info) = outcome else { return XCTFail("\(outcome)") }
        // 真机上跑一遍体检脚本：引号、awk、管道都要在远端 shell 里原样生效。
        let health = ServerHealth.parse(info)
        XCTAssertTrue(health.system.contains("Darwin"), info)
        XCTAssertNotNil(health.load, info)
        XCTAssertNotNil(health.cpus, info)
        XCTAssertNotNil(health.diskUsedPercent, info)
    }

    func testEncryptedKeyConnects() throws {
        let key = try inspected(try makeKey("locked", passphrase: "pw123"), passphrase: "pw123")
        try startServer(authorized: [key.publicKey])
        let pin = try HostKeyScanner.scan(server()).get()
        let outcome = SSHConnectionTest.run(
            server: server(pin: pin), identity: identity(key),
            secret: SSHIdentitySecret(privateKey: key.privateKey, passphrase: "pw123")
        )
        guard case .connected = outcome else { return XCTFail("\(outcome)") }
    }

    /// 服务器只认另一把 key。**不能靠宿主机的 `~/.ssh` 或 agent 混过去。**
    func testUnauthorizedKeyIsRejected() throws {
        let allowed = try inspected(try makeKey("allowed"))
        let other = try inspected(try makeKey("other"))
        try startServer(authorized: [allowed.publicKey])
        let pin = try HostKeyScanner.scan(server()).get()
        let outcome = SSHConnectionTest.run(
            server: server(pin: pin), identity: identity(other),
            secret: SSHIdentitySecret(privateKey: other.privateKey, passphrase: nil)
        )
        XCTAssertEqual(outcome, .keyRejected)
    }

    /// **指纹变了必须拒绝连接。** 这是固定指纹存在的理由。
    func testChangedHostKeyIsRefused() throws {
        let key = try inspected(try makeKey("plain"))
        try startServer(authorized: [key.publicKey])
        let wrongPublic = try { () throws -> String in
            _ = try makeKey("impostor")
            let text = try String(contentsOf: lab.appendingPathComponent("impostor.pub"), encoding: .utf8)
            return text.split(separator: " ").prefix(2).joined(separator: " ")
        }()
        let wrongPin = HostKeyPin(
            knownHostsLines: ["\(server().knownHostsName) \(wrongPublic)"],
            fingerprints: [.init(keyType: "ED25519", sha256: "SHA256:wrong")]
        )
        let outcome = SSHConnectionTest.run(
            server: server(pin: wrongPin), identity: identity(key),
            secret: SSHIdentitySecret(privateKey: key.privateKey, passphrase: nil)
        )
        XCTAssertEqual(outcome, .hostKeyChanged)
    }

    /// **只认私钥。** 公钥、config、known_hosts、目录、无关文件都不能列出来。
    func testDiscoverListsOnlyPrivateKeys() throws {
        _ = try makeKey("id_ed25519")
        _ = try makeKey("deploy_locked", passphrase: "pw123")
        try "Host x\n".write(to: lab.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "x ssh-ed25519 AAAA\n".write(to: lab.appendingPathComponent("known_hosts"), atomically: true, encoding: .utf8)
        try "hello".write(to: lab.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: lab.appendingPathComponent("sockets"), withIntermediateDirectories: true)
        // 没有 .pub 的私钥也要列出来，只是类型未知。
        try FileManager.default.copyItem(at: lab.appendingPathComponent("id_ed25519"), to: lab.appendingPathComponent("orphan"))

        let keys = LocalSSHKeys.discover(in: lab.path)
        XCTAssertEqual(keys.map(\.fileName), ["deploy_locked", "hostkey", "id_ed25519", "orphan"])
        let locked = try XCTUnwrap(keys.first { $0.fileName == "deploy_locked" })
        XCTAssertTrue(locked.needsPassphrase)
        XCTAssertEqual(locked.keyType, "ED25519")
        XCTAssertEqual(locked.comment, "deploy_locked")
        let plain = try XCTUnwrap(keys.first { $0.fileName == "id_ed25519" })
        XCTAssertFalse(plain.needsPassphrase)
        XCTAssertNil(keys.first { $0.fileName == "orphan" }?.publicKey)

        // 列表里的公钥要和导入后的一致，「已导入」才对得上。
        let inspected = try inspected(try String(contentsOf: lab.appendingPathComponent("id_ed25519"), encoding: .utf8))
        XCTAssertEqual(plain.publicKey, inspected.publicKey)
    }

    func testDiscoverOnMissingDirectoryIsEmpty() {
        XCTAssertTrue(LocalSSHKeys.discover(in: lab.path + "/nope").isEmpty)
    }

    func testClosedPortIsUnreachable() throws {
        let key = try inspected(try makeKey("plain"))
        let pin = HostKeyPin(
            knownHostsLines: ["\(server().knownHostsName) \(key.publicKey)"],
            fingerprints: []
        )
        let outcome = SSHConnectionTest.run(
            server: server(pin: pin), identity: identity(key),
            secret: SSHIdentitySecret(privateKey: key.privateKey, passphrase: nil)
        )
        guard case .unreachable = outcome else { return XCTFail("\(outcome)") }
    }

    /// **用完不留东西**：目录、agent 进程都要没了。
    func testNothingLeftBehind() throws {
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: SSHWorkspace.base)) ?? [])
        _ = try inspected(try makeKey("plain"))
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: SSHWorkspace.base)) ?? [])
        XCTAssertTrue(after.subtracting(before).isEmpty)
    }

    func testPrivateKeyIsNotWrittenToWorkspace() throws {
        let key = try inspected(try makeKey("plain"))
        let workspace = try SSHWorkspace()
        defer { workspace.remove() }
        _ = try SSHConnectionTest.writeConfig(
            server: server(), identity: identity(key),
            pin: HostKeyPin(knownHostsLines: ["x"], fingerprints: []),
            workspace: workspace, agentSocket: "/tmp/none"
        )
        for name in try FileManager.default.contentsOfDirectory(atPath: workspace.root) {
            let text = try String(contentsOfFile: workspace.root + "/" + name, encoding: .utf8)
            XCTAssertFalse(text.contains("PRIVATE KEY"), name)
        }
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
