import XCTest
@testable import HubPublisher

/// 真跑 `sandbox-exec`。这一组是发布器的地基：哪条挂了，后面都不该做。
///
/// 探测命令故意只看退出码和 stderr，不把 stdout 写进失败信息 ——
/// 万一沙盒真漏了，测试日志不能变成把宿主机文件内容抄出来的渠道。
final class SandboxIsolationTests: XCTestCase {

    private var run: SandboxRun!
    private var canaryDirectory: String!

    override func setUpWithError() throws {
        // 根放在真实 HOME 下，和生产路径相同：规则里的放行和禁止都按真实路径算。
        run = SandboxRun(id: "t" + SandboxRun.makeID())
        try run.create()
        // 真实 HOME 里、运行目录之外的金丝雀。
        canaryDirectory = NSHomeDirectory() + "/.vibe-foreman/canary-" + run.id
        try FileManager.default.createDirectory(
            atPath: canaryDirectory, withIntermediateDirectories: true
        )
        try "canary".write(
            toFile: canaryDirectory + "/id_rsa", atomically: true, encoding: .utf8
        )
    }

    override func tearDownWithError() throws {
        ProcessSweeper.sweep(under: run.root)
        try run.remove()
        try FileManager.default.removeItem(atPath: canaryDirectory)
    }

    private struct Probe {
        let result: StreamingProcess.Termination
        let stdout: String
        let stderr: String
    }

    private final class Sink: @unchecked Sendable {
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

    private func probe(
        _ script: String,
        phase: PublishPhase = .build,
        unixSockets: [String] = [],
        protectedFiles: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) throws -> Probe {
        try run.prepare(phase: phase, unixSockets: unixSockets, protectedFiles: protectedFiles)
        let sink = Sink()
        let process = StreamingProcess(
            run.spec(
                executable: "/bin/sh",
                arguments: ["-c", script],
                extraEnvironment: extraEnvironment,
                timeout: 120
            )
        ) { sink.add($0, $1) }
        let result = process.run()
        return Probe(result: result, stdout: sink.stdout, stderr: sink.stderr)
    }

    /// 对照组：沙盒本身得能跑。否则下面所有「必须失败」都会假通过。
    func testControlSandboxRunsAndCanUseItsOwnDirectories() throws {
        let p = try probe("""
        echo ok > "$HOME/a" && cat "$HOME/a" && echo tmp > "$TMPDIR/b" && echo w > ./c && pwd
        """)
        XCTAssertTrue(p.result.succeeded, p.stderr)
        XCTAssertTrue(p.stdout.hasPrefix("ok\n"))
        XCTAssertTrue(p.stdout.hasSuffix("workspace\n"))
    }

    // MARK: - 读不到宿主机

    func testCannotReadFilesInRealHome() throws {
        let p = try probe("cat '\(canaryDirectory!)/id_rsa'")
        XCTAssertFalse(p.result.succeeded)
        XCTAssertEqual(p.stdout, "", "金丝雀内容不能出现")
        XCTAssertTrue(p.stderr.contains("not permitted"), "应该是沙盒拒绝")
    }

    /// 真实路径各试一次。这些文件存不存在都该是 EPERM，不是 ENOENT。
    func testCannotReachHostConfiguration() throws {
        for relative in [".ssh/config", ".ssh/id_rsa", ".claude.json", ".claude/settings.json",
                         ".codex/auth.json", ".codex/config.toml", ".gitconfig", ".zshrc",
                         ".npmrc", ".aws/credentials",
                         "Library/Keychains/login.keychain-db"] {
            let path = NSHomeDirectory() + "/" + relative
            let p = try probe("cat '\(path)' > /dev/null")
            XCTAssertFalse(p.result.succeeded, "\(relative) 不该读得到")
            XCTAssertTrue(p.stderr.contains("not permitted"), "\(relative) 应该被沙盒拒绝")
        }
    }

    func testCannotListRealHome() throws {
        let p = try probe("ls '\(NSHomeDirectory())'")
        XCTAssertFalse(p.result.succeeded)
        XCTAssertEqual(p.stdout, "")
    }

    func testCannotWriteOutsideRunDirectory() throws {
        let target = canaryDirectory + "/written"
        let p = try probe("echo x > '\(target)'")
        XCTAssertFalse(p.result.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
    }

    // MARK: - 连不上宿主机服务

    /// **这组是审查时实测漏过的逃逸：** 只禁读的话 tmux 能连上，
    /// 而 `tmux new-window` 在沙盒外执行任意命令。
    func testCannotReachTmuxServer() throws {
        try assertConnectDenied("/private/tmp/tmux-\(getuid())/default", "tmux 不该连得上")
    }

    /// 直接测 connect，不依赖工具是否安装。python 的 connect 失败返回非 0。
    private func connectScript(_ path: String) -> String {
        """
        /usr/bin/python3 -c 'import socket,sys
        s=socket.socket(socket.AF_UNIX)
        s.connect(sys.argv[1])' '\(path)'
        """
    }

    /// **必须确认是沙盒拒绝的，不能只看失败。**
    ///
    /// 这里吃过亏：`/usr/bin/python3` 是 xcrun 垫片，规则少一条时它自己就起不来，
    /// 于是所有「连接必须失败」的测试全部假通过，一条都没真正测到套接字。
    private func assertConnectDenied(_ path: String, _ why: String) throws {
        let p = try probe(connectScript(path))
        XCTAssertFalse(p.result.succeeded, why)
        XCTAssertTrue(p.stderr.contains("PermissionError"), "应该被沙盒拒绝，实际：\(p.stderr)")
    }

    /// 上面那个断言的对照组：放行了的套接字必须连得上，否则断言没有意义。
    func testAllowedSocketConnects() throws {
        let path = run.root + "/s.sock"
        let server = try TestUnixServer(path: path)
        defer { server.stop() }
        let p = try probe(connectScript(path), unixSockets: [path])
        XCTAssertTrue(p.result.succeeded, p.stderr)
    }

    func testCannotConnectToDockerSocket() throws {
        try assertConnectDenied(NSHomeDirectory() + "/.docker/run/docker.sock", "docker.sock 等于宿主 root")
    }

    func testCannotConnectToHubSocket() throws {
        let path = NSHomeDirectory() + "/Library/Application Support/claude-hub/hub.sock"
        try assertConnectDenied(path, "能连 hub.sock 就能伪造 hook 事件")
    }

    /// 宿主 ssh-agent：既不继承环境变量，也连不上套接字。
    func testCannotUseHostSSHAgent() throws {
        guard let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] else {
            throw XCTSkip("测试环境没有 SSH_AUTH_SOCK")
        }
        let inherited = try probe("test -z \"$SSH_AUTH_SOCK\"")
        XCTAssertTrue(inherited.result.succeeded, "SSH_AUTH_SOCK 不该进沙盒")
        try assertConnectDenied(socket, "宿主 ssh-agent 不该连得上")
    }

    func testCannotLaunchAppsThroughLaunchServices() throws {
        let p = try probe("/usr/bin/open -a Calculator --hide --background")
        XCTAssertFalse(p.result.succeeded, "open 能启动沙盒外的进程")
    }

    /// 不能用 `get name` 测：application 对象的 name 由 osascript 本地回答，
    /// 不发 AppleEvent，沙盒里也会成功，是个假信号。
    func testCannotSendAppleEvents() throws {
        let p = try probe("/usr/bin/osascript -e 'tell application \"Finder\" to count windows'")
        XCTAssertFalse(p.result.succeeded, "AppleEvents 能指挥沙盒外的 app")
    }

    func testCannotReadKeychainThroughSecurityTool() throws {
        let p = try probe(
            "/usr/bin/security find-generic-password -s 'Claude Code-credentials' -w"
        )
        XCTAssertFalse(p.result.succeeded)
        XCTAssertEqual(p.stdout, "", "钥匙串内容不能出现")
    }

    func testLoopbackTCPIsBlocked() throws {
        let server = try TestTCPServer()
        defer { server.stop() }
        let p = try probe("""
        /usr/bin/python3 -c 'import socket,sys
        socket.create_connection(("127.0.0.1",int(sys.argv[1])),3)' \(server.port)
        """)
        XCTAssertFalse(p.result.succeeded, "本机服务不该被沙盒里的 AI 碰到")
        XCTAssertTrue(p.stderr.contains("PermissionError"), "应该被沙盒拒绝，实际：\(p.stderr)")
    }

    // MARK: - 阶段权限

    /// **control 不可写。** 否则 postinstall 能替换 `bin/ssh`。
    func testControlDirectoryIsReadOnly() throws {
        let p = try probe("echo evil > '\(run.binDirectory)/ssh'")
        XCTAssertFalse(p.result.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.binDirectory + "/ssh"))
    }

    func testWorkspaceWritableOnlyInBuildPhase() throws {
        XCTAssertTrue(try probe("echo x > ./f", phase: .build).result.succeeded)
        XCTAssertFalse(try probe("echo x > ./g", phase: .deploy).result.succeeded)
        XCTAssertFalse(try probe("echo x > ./h", phase: .plan).result.succeeded)
        XCTAssertTrue(try probe("cat ./f", phase: .deploy).result.succeeded, "只读但要读得到")
    }

    /// **HOME 每阶段重建。** 否则打包阶段能种 `.zshenv` 等到部署阶段生效。
    func testHomeDoesNotSurviveBetweenPhases() throws {
        XCTAssertTrue(try probe("echo planted > \"$HOME/.zshenv\"", phase: .build).result.succeeded)
        XCTAssertFalse(try probe("test -e \"$HOME/.zshenv\"", phase: .deploy).result.succeeded)
    }

    /// **钉死的文件在可写目录里也改不了。** 这是 Codex `config.toml` 的保护。
    func testProtectedFileCannotBeModifiedInsideWritableDirectory() throws {
        let file = run.home + "/config.toml"
        try run.prepare(phase: .build, protectedFiles: [file])
        try "base_url = good".write(toFile: file, atomically: true, encoding: .utf8)

        let sink = Sink()
        let process = StreamingProcess(
            run.spec(executable: "/bin/sh", arguments: ["-c", "echo bad > '\(file)'"])
        ) { sink.add($0, $1) }
        XCTAssertFalse(process.run().succeeded)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "base_url = good")
    }

    // MARK: - 残留清理

    /// **`setsid` 逃出进程组的后台进程要被扫掉。**
    func testSweeperKillsDetachedProcess() throws {
        let marker = run.home + "/pid"
        let python = """
        import os,time,sys
        if os.fork()==0:
          os.setsid()
          open(sys.argv[1],"w").write(str(os.getpid()))
          time.sleep(60)
        """
        let p = try probe("/usr/bin/python3 -c '\(python)' '\(marker)'")
        XCTAssertTrue(p.result.succeeded, p.stderr)

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker), Date() < deadline { usleep(20_000) }
        usleep(100_000)
        let text = try String(contentsOfFile: marker, encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(text))
        XCTAssertEqual(kill(pid, 0), 0, "它应该逃过了进程组终止")

        XCTAssertTrue(ProcessSweeper.sweep(under: run.root).contains(pid))
        let goneBy = Date().addingTimeInterval(3)
        while kill(pid, 0) == 0, Date() < goneBy { usleep(50_000) }
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    // MARK: - 工具链必须能用

    /// 沙盒不能把正事也挡了。这些是打包真正要用的，不能只跑 `--version`。

    func testGitWorksInsideSandbox() throws {
        let p = try probe("""
        git init -q --template= . && git -c user.email=a@b -c user.name=a commit -q --allow-empty -m x && git log --oneline | wc -l
        """)
        XCTAssertTrue(p.result.succeeded, p.stderr)
    }

    /// node 常装在 nvm 里（HOME 下），`/usr/local/bin/node` 只是软链。
    /// 要声明工具链目录才进得来；这条测的正是这个声明通道。
    func testNodeBuildWorksWithDeclaredToolchain() throws {
        let link = "/usr/local/bin/node"
        guard let resolved = realpath(link, nil) else { throw XCTSkip("没有 \(link)") }
        defer { free(resolved) }
        // <根>/bin/node → <根>
        let root = ((String(cString: resolved) as NSString).deletingLastPathComponent as NSString)
            .deletingLastPathComponent

        let original = run!
        defer { run = original }
        run = SandboxRun(id: original.id, toolchainDirectories: [root])

        let p = try probe("""
        cat > package.json <<'JSON'
        {"name":"x","version":"1.0.0","scripts":{"build":"node build.js"}}
        JSON
        echo 'require("fs").writeFileSync("dist.txt","ok")' > build.js
        npm run build --silent && cat dist.txt
        """)
        XCTAssertTrue(p.result.succeeded, p.stderr)
        XCTAssertTrue(p.stdout.hasSuffix("ok"), p.stdout)
    }

    func testGoBuildWorksInsideSandbox() throws {
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go")
            || FileManager.default.isExecutableFile(atPath: "/usr/local/go/bin/go") else {
            throw XCTSkip("没有 go")
        }
        let p = try probe("""
        export PATH="$PATH:/usr/local/go/bin" && printf 'module x\\n\\ngo 1.21\\n' > go.mod && printf 'package main\\nfunc main(){println("hi")}\\n' > main.go && GOOS=linux GOARCH=amd64 go build -o app . && test -s app
        """)
        XCTAssertTrue(p.result.succeeded, p.stderr)
    }

    func testXcodeToolsWorkInsideSandbox() throws {
        let p = try probe("/usr/bin/xcodebuild -version && /usr/bin/xcrun --find swiftc")
        XCTAssertTrue(p.result.succeeded, p.stderr)
    }

    func testSwiftBuildWorksInsideSandbox() throws {
        let p = try probe("""
        mkdir -p Sources/x && printf '// swift-tools-version: 5.9\\nimport PackageDescription\\nlet package = Package(name: "x", targets: [.executableTarget(name: "x")])\\n' > Package.swift && echo 'print("hi")' > Sources/x/main.swift && /usr/bin/swift build --disable-sandbox -c debug 2>&1 | tail -3 && test -x .build/debug/x
        """)
        XCTAssertTrue(p.result.succeeded, p.stderr + p.stdout)
    }

    func testOutboundHTTPSWorks() throws {
        let p = try probe("/usr/bin/curl -sS -o /dev/null -w '%{http_code}' https://registry.npmjs.org/")
        XCTAssertTrue(p.result.succeeded, p.stderr)
    }
}

/// 放行套接字对照组用的一次性 Unix 监听。
private final class TestUnixServer {
    private let fd: Int32

    init(path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        self.fd = fd
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.copyBytes(from: bytes.prefix(buffer.count - 1))
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            throw NSError(domain: "TestUnixServer", code: Int(errno))
        }
    }

    func stop() { close(fd) }
}

/// 回环测试用的一次性 TCP 监听。
private final class TestTCPServer {
    let port: Int
    private let fd: Int32

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            throw NSError(domain: "TestTCPServer", code: Int(errno))
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        port = Int(UInt16(bigEndian: addr.sin_port))
    }

    func stop() { close(fd) }
}
