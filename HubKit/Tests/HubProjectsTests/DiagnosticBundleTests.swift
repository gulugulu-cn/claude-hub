import XCTest
@testable import HubProjects

/// 诊断包是要发给别人的：脱敏和排除清单错一处就是一次泄漏。
final class DiagnosticBundleTests: XCTestCase {

    private var root: URL!
    private var home: URL { root.appendingPathComponent("Users/alice") }
    private var support: URL { home.appendingPathComponent("Library/Application Support/claude-hub") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ relative: String, under base: URL? = nil) throws {
        let url = (base ?? support).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func date(_ text: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: text)!
    }

    private func bundle(secrets: [String] = []) -> DiagnosticBundle {
        DiagnosticBundle(home: home, knownSecrets: secrets, probeTools: false, now: date("2026-11-30 12:00"))
    }

    // MARK: - 脱敏

    func testRedactsPrivateKeyBlock() {
        let text = """
        before
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ
        AAAAMwAAAAtzc2gtZWQyNTUxOQ
        -----END OPENSSH PRIVATE KEY-----
        after
        """
        let out = DiagnosticBundle.redact(text, home: "/Users/alice", secrets: [])
        XCTAssertFalse(out.contains("b3BlbnNzaC1rZXk"))
        XCTAssertFalse(out.contains("AAAAMwAAAAtzc2g"))
        XCTAssertTrue(out.hasPrefix("before\n"))
        XCTAssertTrue(out.hasSuffix("\nafter"))
    }

    func testRedactsTruncatedPrivateKeyToEnd() {
        let out = DiagnosticBundle.redact(
            "x\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA", home: "/Users/alice", secrets: []
        )
        XCTAssertFalse(out.contains("MIIEow"))
    }

    func testRedactsTokens() {
        let text = """
        key sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv
        gh ghp_0123456789abcdefghijABCDEFGHIJ
        aws AKIAIOSFODNN7EXAMPLE
        url https://deploy:hunter2secret@github.com/a/b.git
        DB_PASSWORD=s3cr3t-pass
        {"api_key": "abc 123", "token":'zzz'}
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload
        curl -H "X-Auth: Bearer abcdefghijkl"
        """
        let out = DiagnosticBundle.redact(text, home: "/Users/alice", secrets: [])
        for leaked in [
            "AbCdEfGhIjKlMnOp", "0123456789abcdefghij", "AKIAIOSFODNN7EXAMPLE", "hunter2secret",
            "s3cr3t-pass", "abc 123", "zzz", "eyJhbGciOiJIUzI1NiJ9", "abcdefghijkl",
        ] {
            XCTAssertFalse(out.contains(leaked), "漏了：\(leaked)\n\(out)")
        }
        // 键名留着，排障时还看得出这里原来有个什么。
        XCTAssertTrue(out.contains("DB_PASSWORD="))
        XCTAssertTrue(out.contains("\"api_key\": \""))
        XCTAssertTrue(out.contains("Authorization: "))
    }

    func testDoesNotMaskUsageCounters() {
        let text = "input_tokens: 1234, max_tokens=4096"
        XCTAssertEqual(DiagnosticBundle.redact(text, home: "/Users/alice", secrets: []), text)
    }

    func testReplacesKnownSecretValues() {
        let out = DiagnosticBundle.redact(
            "连接串 mysql://u@h/db?x=plainvalue-without-prefix 结束",
            home: "/Users/alice", secrets: ["plainvalue-without-prefix", "short"]
        )
        XCTAssertFalse(out.contains("plainvalue-without-prefix"))
        XCTAssertTrue(out.contains(DiagnosticBundle.mask))
    }

    func testReplacesHomeDirectory() {
        let text = "/Users/alice/Documents/code/x 和 /Users/alice 以及 /Users/alicea/y"
        XCTAssertEqual(
            DiagnosticBundle.redact(text, home: "/Users/alice", secrets: []),
            "~/Documents/code/x 和 ~ 以及 /Users/alicea/y"
        )
    }

    // MARK: - 挑文件 / 排除

    func testStagesOnlyNamedFilesAndRedactsThem() throws {
        let homePath = home.path
        try write("2026-11-30 10:00:00.000 INFO  app 打开 \(homePath)/Documents/p token=abcdef123\n", "logs/hub-2026-11-30.log")
        try write("old\n", "logs/hub-2026-11-27.log")       // 超过 3 天，不带
        try write("x\n", "logs/hub-2026-11-28.log")         // 第 3 天，带
        try write("SECRET-BLOB", "publisher.dat")
        try write("SECRET-BLOB", "shared-secrets.dat")
        try write("[{\"command\":\"secret\"}]", "approval-log.json")
        try write("{\"stage\":\"deployed\"}", "publisher/runs/aaa/record.json")
        try write("step 1\n", "publisher/runs/aaa/events.log")
        try write("{}", "publisher/runs/aaa/plan.json")
        try write("SECRET-BLOB", "publisher/runs/aaa/publisher.dat")
        try write((1...2500).map { "line \($0)" }.joined(separator: "\n"), "launch.log")
        try write("-----BEGIN OPENSSH PRIVATE KEY-----\nxx\n-----END OPENSSH PRIVATE KEY-----", ".ssh/id_ed25519", under: home)

        let staging = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let written = try bundle().stage(into: staging).sorted()

        XCTAssertEqual(written, [
            "launch.log",
            "logs/hub-2026-11-28.log",
            "logs/hub-2026-11-30.log",
            "publisher-runs/aaa/events.log",
            "publisher-runs/aaa/record.json",
            "settings.txt",
            "system.txt",
        ])

        let log = try String(contentsOf: staging.appendingPathComponent("logs/hub-2026-11-30.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("打开 ~/Documents/p"))
        XCTAssertFalse(log.contains(homePath))
        XCTAssertFalse(log.contains("abcdef123"))

        let launch = try String(contentsOf: staging.appendingPathComponent("launch.log"), encoding: .utf8)
        let lines = launch.split(separator: "\n")
        XCTAssertEqual(lines.count, DiagnosticBundle.launchLogLines)
        XCTAssertEqual(lines.last, "line 2500")
    }

    /// 端到端：真打一个 zip，再用 unzip 列出来逐个文件检查。
    func testExportedZipExcludesSecrets() throws {
        try write("2026-11-30 10:00:00.000 INFO  app hi\n", "logs/hub-2026-11-30.log")
        try write("SECRET-BLOB", "publisher.dat")
        try write("SECRET-BLOB", "logs/publisher.dat")
        try write("SECRET-BLOB", "publisher/runs/aaa/publisher.dat")
        try write("{\"stage\":\"deployed\"}", "publisher/runs/aaa/record.json")
        try write("[]", "approval-log.json")

        let destination = root.appendingPathComponent("VibeForeman-诊断-2026-11-30.zip")
        try bundle().export(to: destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        let listing = Process()
        listing.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        listing.arguments = ["-l", destination.path]
        let pipe = Pipe()
        listing.standardOutput = pipe
        try listing.run()
        let names = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        listing.waitUntilExit()

        XCTAssertTrue(names.contains("logs/hub-2026-11-30.log"), names)
        XCTAssertTrue(names.contains("publisher-runs/aaa/record.json"), names)
        XCTAssertTrue(names.contains("system.txt"), names)
        XCTAssertFalse(names.contains("publisher.dat"), names)
        XCTAssertFalse(names.contains("approval-log"), names)

        let unpacked = root.appendingPathComponent("unpacked")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", destination.path, unpacked.path]
        try ditto.run()
        ditto.waitUntilExit()
        let all = FileManager.default.enumerator(atPath: unpacked.path)?.allObjects as? [String] ?? []
        for path in all {
            let data = (try? Data(contentsOf: unpacked.appendingPathComponent(path))) ?? Data()
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SECRET-BLOB"), path)
        }
    }

    func testExclusionList() {
        for path in [
            "/Users/alice/Library/Application Support/claude-hub/publisher.dat",
            "/Users/alice/Library/Application Support/claude-hub/credentials.dat",
            "/Users/alice/.vibe-foreman/env/by-project/x.env",
            "/Users/alice/.ssh/config",
            "/Users/alice/Library/Application Support/claude-hub/approval-log.json",
            "/tmp/whatever/shared-secrets.dat.hubbak",
        ] {
            XCTAssertTrue(DiagnosticBundle.isExcluded(path), path)
        }
        XCTAssertFalse(DiagnosticBundle.isExcluded("/Users/alice/Library/Application Support/claude-hub/launch.log"))
    }

    func testAppSettingsDropsSecretLookingKeys() throws {
        let suite = "diag-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hub.log.verbose")
        defaults.set("x", forKey: "githubToken")
        defaults.set("y", forKey: "NSWindow Frame main")

        let settings = DiagnosticBundle.appSettings(defaults, domain: suite)
        XCTAssertEqual(Array(settings.keys), ["hub.log.verbose"])
    }
}
