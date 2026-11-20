import CryptoKit
import HubProjects
import XCTest
@testable import HubPublisher

@MainActor
final class PublisherStoreTests: XCTestCase {

    private var directory: URL!
    private let source = VaultKeySource.fixed(SymmetricKey(size: .bits256))

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hub-publisher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> PublisherStore {
        PublisherStore(
            url: directory.appendingPathComponent("publisher.dat"),
            keys: source,
            runtime: AgentRuntime(root: directory.appendingPathComponent("runtime").path)
        )
    }

    func testKeySurvivesRestart() {
        XCTAssertTrue(makeStore().setKey("sk-ant-abcdefgh1234", for: .claude))
        let reopened = makeStore()
        XCTAssertTrue(reopened.hasKey(for: .claude))
        XCTAssertEqual(reopened.keyHint(for: .claude), "…1234")
        XCTAssertFalse(reopened.hasKey(for: .codex))
    }

    /// **落盘的不能是明文。**
    func testKeyIsNotStoredInPlaintext() throws {
        makeStore().setKey("sk-ant-plaintext-canary", for: .claude)
        let raw = try Data(contentsOf: directory.appendingPathComponent("publisher.dat"))
        XCTAssertNil(raw.range(of: Data("plaintext-canary".utf8)))
    }

    /// **复制来的 Key 常带换行**，带着发出去就是 401，用户很难想到原因。
    func testPastedWhitespaceIsTrimmed() {
        let store = makeStore()
        store.setKey("  sk-ant-abcdefgh1234\n", for: .claude)
        XCTAssertEqual(store.keyHint(for: .claude), "…1234")
    }

    func testBlankKeyIsRejected() {
        let store = makeStore()
        XCTAssertFalse(store.setKey(" \n", for: .claude))
        XCTAssertFalse(store.hasKey(for: .claude))
    }

    func testRemoveKey() {
        let store = makeStore()
        store.setKey("sk-ant-abcdefgh1234", for: .claude)
        store.removeKey(for: .claude)
        XCTAssertFalse(makeStore().hasKey(for: .claude))
    }

    /// 短 Key 不显示尾号：4 位占了短值的太大比例。
    func testHintDoesNotRevealShortKeys() {
        let store = makeStore()
        store.setKey("short", for: .claude)
        XCTAssertEqual(store.keyHint(for: .claude), "已保存")
    }

    /// **没装 CLI 不能测，且绝不回退宿主机的 claude。**
    func testCannotTestWithoutManagedCLI() {
        let store = makeStore()
        store.setKey("sk-ant-abcdefgh1234", for: .claude)
        XCTAssertEqual(store.installState(for: .claude), .notInstalled)
        XCTAssertFalse(store.canTest(.claude))
    }

    /// **库打不开时不能写。** 否则保存新 Key 会把还能恢复的旧数据盖掉。
    func testLockedVaultBlocksSaving() throws {
        makeStore().setKey("sk-ant-abcdefgh1234", for: .claude)
        let url = directory.appendingPathComponent("publisher.dat")
        let before = try Data(contentsOf: url)

        let other = PublisherStore(
            url: url,
            keys: .fixed(SymmetricKey(size: .bits256)),
            runtime: AgentRuntime(root: directory.path)
        )
        XCTAssertFalse(other.vaultState.canWrite)
        XCTAssertFalse(other.setKey("sk-ant-new", for: .claude))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }
}

final class AgentConnectionTestLogicTests: XCTestCase {

    /// **不能只匹配 401。** 正常输出里的 id、token 数可能含这三个数字，
    /// 那样好好的一次运行会被当场掐掉，还报 Key 被拒绝。
    func testAuthFailureDetectionIgnoresIncidental401() {
        XCTAssertFalse(AgentConnectionTest.looksLikeAuthFailure(#"{"id":"msg_401abc","input_tokens":401}"#))
        XCTAssertTrue(AgentConnectionTest.looksLikeAuthFailure("HTTP error: 401 Unauthorized, url: wss://x"))
        XCTAssertTrue(AgentConnectionTest.looksLikeAuthFailure(#"{"api_error_status":401}"#))
        XCTAssertTrue(AgentConnectionTest.looksLikeAuthFailure("Invalid API key"))
    }

    func testErrorsNeverCarryTheKey() {
        XCTAssertEqual(AgentConnectionTest.redact("bad sk-123 here", key: "sk-123"), "bad <key> here")
    }
}
