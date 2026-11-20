import Darwin
import Foundation

/// 发布阶段用的子进程：流式输出、空环境起步、整组终止、可取消。
///
/// 不用 `Shell.run`，四条都过不去：它缓冲到结束才返回（部署日志要实时看）、
/// 占 24 个探针槽位之一跑几十分钟（把界面刷新饿死）、环境只能合并不能清除
/// （沙盒要从空环境开始）、只杀直接子进程（构建工具的孙进程会留下来）。
public final class StreamingProcess: @unchecked Sendable {

    public struct Spec: Sendable {
        public var executable: String
        public var arguments: [String]
        /// 子进程的**完整**环境，不和当前进程合并。
        public var environment: [String: String]
        public var currentDirectory: String?
        public var timeout: TimeInterval?
        /// 喂给 stdin 的内容，nil = /dev/null。私钥走这里，不落临时文件。
        public var standardInput: Data?

        public init(
            executable: String,
            arguments: [String],
            environment: [String: String] = [:],
            currentDirectory: String? = nil,
            timeout: TimeInterval? = nil,
            standardInput: Data? = nil
        ) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.currentDirectory = currentDirectory
            self.timeout = timeout
            self.standardInput = standardInput
        }
    }

    public enum Stream: Sendable { case stdout, stderr }

    /// 结果。和 `Shell.Result` 一样区分「没跑起来 / 被我们打断 / 命令自己的答案」。
    public struct Termination: Sendable, Equatable {
        public var launched: Bool
        public var status: Int32
        public var signal: Int32?
        public var cancelled: Bool
        public var timedOut: Bool
        public var spawnError: String?

        /// 命令是否真的表了态。
        public var answered: Bool { launched && !cancelled && !timedOut }
        public var succeeded: Bool { answered && signal == nil && status == 0 }
    }

    private let spec: Spec
    private let onOutput: @Sendable (Stream, Data) -> Void
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false
    private var timedOut = false

    public init(_ spec: Spec, onOutput: @escaping @Sendable (Stream, Data) -> Void) {
        self.spec = spec
        self.onOutput = onOutput
    }

    /// 同步跑到结束。在后台线程调用；取消走 `cancel()`。
    public func run() -> Termination {
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        var inPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0,
              spec.standardInput == nil || pipe(&inPipe) == 0 else {
            return Self.failed("创建管道失败: \(String(cString: strerror(errno)))")
        }

        let spawnResult = spawn(
            stdinRead: inPipe[0], stdoutWrite: outPipe[1], stderrWrite: errPipe[1]
        )
        close(outPipe[1])
        close(errPipe[1])
        if inPipe[0] >= 0 { close(inPipe[0]) }

        guard case .success(let child) = spawnResult else {
            close(outPipe[0])
            close(errPipe[0])
            if inPipe[1] >= 0 { close(inPipe[1]) }
            if case .failure(let error) = spawnResult { return Self.failed(error.message) }
            return Self.failed("spawn 失败")
        }

        lock.withLock { pid = child }
        if let input = spec.standardInput {
            Self.feed(input, to: inPipe[1])
        }
        // cancel() 可能抢在 pid 写入之前到达，那次调用什么也杀不到。
        if lock.withLock({ cancelled }) { terminateGroup(child) }

        let stopReading = AtomicFlag()
        let readerDone = DispatchSemaphore(value: 0)
        let (outRead, errRead) = (outPipe[0], errPipe[0])
        Thread.detachNewThread { [onOutput] in
            Self.pump(out: outRead, err: errRead, stop: stopReading, onOutput: onOutput)
            readerDone.signal()
        }

        let timer = startTimer(for: child)
        let status = Self.waitFor(child)
        timer?.cancel()

        // 组长退出后组里可能还有孙进程，留着就是「发布结束了但还在跑」。
        terminateGroup(child)

        // 脱离进程组（setsid）的孙进程还攥着管道写端，读线程永远等不到 EOF。
        // 给一个宽限期把已有输出读完，然后不再等。残留由 ProcessSweeper 收拾。
        // 信号量只发一次：宽限期内等到了就不能再 wait，否则永远阻塞。
        if readerDone.wait(timeout: .now() + 1) == .timedOut {
            stopReading.set()
            readerDone.wait()
        }
        close(outPipe[0])
        close(errPipe[0])

        return lock.withLock {
            Termination(
                launched: true,
                status: Self.exitStatus(status),
                signal: Self.termSignal(status),
                cancelled: cancelled,
                timedOut: timedOut,
                spawnError: nil
            )
        }
    }

    /// 取消：先 SIGTERM 整组，宽限后 SIGKILL。
    public func cancel() {
        let target = lock.withLock { () -> pid_t in
            cancelled = true
            return pid
        }
        if target > 0 { terminateGroup(target) }
    }

    // MARK: - 启动

    private struct SpawnError: Error { let message: String }

    /// 单独的线程写：内容超过管道缓冲时，写和读互相等就死锁了。
    /// 子进程可能不读就退出，不关 SIGPIPE 的话整个 App 会被这个信号带走。
    private static func feed(_ input: Data, to fd: Int32) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread {
            input.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if errno != EINTR {
                        break
                    }
                }
            }
            close(fd)
        }
    }

    private func spawn(
        stdinRead: Int32,
        stdoutWrite: Int32,
        stderrWrite: Int32
    ) -> Result<pid_t, SpawnError> {
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attr)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attr)
            posix_spawn_file_actions_destroy(&actions)
        }

        // CLOEXEC_DEFAULT：只有下面 dup2 的三个 fd 进子进程。
        // App 里开着 hub.sock、加密库文件，继承下去等于把它们递进沙盒 ——
        // Seatbelt 管的是路径，管不到已经打开的 fd。
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        // stdin 给 /dev/null：`codex exec` 拿到开着的 stdin 会一直挂住。
        if stdinRead >= 0 {
            posix_spawn_file_actions_adddup2(&actions, stdinRead, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, stdoutWrite, 1)
        posix_spawn_file_actions_adddup2(&actions, stderrWrite, 2)
        if let directory = spec.currentDirectory {
            posix_spawn_file_actions_addchdir(&actions, directory)
        }

        let argvStrings = [spec.executable] + spec.arguments
        let envStrings = spec.environment.map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var child: pid_t = 0
        let code = posix_spawn(&child, spec.executable, &actions, &attr, &argv, &envp)
        guard code == 0 else {
            return .failure(SpawnError(
                message: "spawn \(spec.executable) 失败: \(String(cString: strerror(code)))"
            ))
        }
        return .success(child)
    }

    private func startTimer(for child: pid_t) -> DispatchSourceTimer? {
        guard let timeout = spec.timeout else { return nil }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.timedOut = true }
            self.terminateGroup(child)
        }
        timer.resume()
        return timer
    }

    // MARK: - 终止

    private func terminateGroup(_ child: pid_t) {
        guard killpg(child, SIGTERM) == 0 else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            _ = killpg(child, SIGKILL)
        }
    }

    private static func waitFor(_ child: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1, errno == EINTR {}
        return status
    }

    // `WIFEXITED` 这些是 C 宏，Swift 里用不了。
    private static func termSignal(_ status: Int32) -> Int32? {
        let signal = status & 0x7f
        return signal == 0 ? nil : signal
    }

    private static func exitStatus(_ status: Int32) -> Int32 {
        (status >> 8) & 0xff
    }

    private static func failed(_ message: String) -> Termination {
        Termination(
            launched: false, status: -1, signal: nil,
            cancelled: false, timedOut: false, spawnError: message
        )
    }

    // MARK: - 读输出

    /// 单线程轮询两个管道，回调因此天然串行。用 poll 带超时而不是阻塞 read，
    /// 否则孙进程攥着写端时这个线程永远停不下来。
    private static func pump(
        out: Int32,
        err: Int32,
        stop: AtomicFlag,
        onOutput: @Sendable (Stream, Data) -> Void
    ) {
        var fds = [
            pollfd(fd: out, events: Int16(POLLIN), revents: 0),
            pollfd(fd: err, events: Int16(POLLIN), revents: 0),
        ]
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var open = 2

        while open > 0, !stop.isSet {
            let ready = poll(&fds, 2, 100)
            if ready < 0, errno != EINTR { return }
            if ready <= 0 { continue }
            for index in fds.indices where fds[index].fd >= 0 && fds[index].revents != 0 {
                let count = read(fds[index].fd, &buffer, buffer.count)
                if count > 0 {
                    onOutput(index == 0 ? .stdout : .stderr, Data(buffer[0..<count]))
                } else if count == 0 || errno != EINTR {
                    fds[index].fd = -1
                    open -= 1
                }
            }
        }
    }
}

/// 读线程的停止标记。
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
