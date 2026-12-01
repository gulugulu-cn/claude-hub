import CryptoKit
import Foundation

/// 沙盒默认读不到用户主目录，装在主目录里的工具链要逐个声明。
public enum ToolchainDetector {
    public struct Toolchain: Equatable, Sendable {
        public var name: String
        public var root: String
    }

    public static func detect(sourceDirectory: String, homeDirectory: String = NSHomeDirectory()) -> [Toolchain] {
        [nvmNode(sourceDirectory: sourceDirectory, homeDirectory: homeDirectory), go()].compactMap { $0 }
    }

    /// Go。官方安装包装在 `/usr/local/go`，它的 `bin` 默认不在沙盒的 PATH 里：
    /// 文件读得到，但 `go` 这个命令找不到，AI 只能报「没有 Go」。
    static func go(roots: [String] = ["/usr/local/go", "/opt/homebrew/opt/go/libexec"]) -> Toolchain? {
        guard let root = roots.first(where: { FileManager.default.isExecutableFile(atPath: $0 + "/bin/go") }) else {
            return nil
        }
        // VERSION 第一行形如 `go1.25.6`。
        let version = (try? String(contentsOfFile: root + "/VERSION", encoding: .utf8))?
            .split(separator: "\n").first.map { $0.replacingOccurrences(of: "go", with: "") } ?? ""
        return Toolchain(name: version.isEmpty ? "go" : "go \(version)", root: root)
    }

    /// nvm 装的 node。优先项目的 `.nvmrc`，其次 nvm 的默认版本，最后取最新的。
    static func nvmNode(sourceDirectory: String, homeDirectory: String) -> Toolchain? {
        let versionsDirectory = homeDirectory + "/.nvm/versions/node"
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: versionsDirectory)) ?? [])
            .filter { $0.hasPrefix("v") && FileManager.default.isExecutableFile(atPath: "\(versionsDirectory)/\($0)/bin/node") }
            .sorted { compare($0, $1) }
        guard let newest = installed.last else { return nil }

        let wanted = [sourceDirectory + "/.nvmrc", homeDirectory + "/.nvm/alias/default"].lazy
            .compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .compactMap { request in pick(request, from: installed) }
            .first
        let version = wanted ?? newest
        return Toolchain(name: "node \(version)", root: "\(versionsDirectory)/\(version)")
    }

    /// `18`、`v18.18`、`18.18.0` 都算指定了 18 系列，取装了的里面最新的那个。
    /// `lts/*` 这类别名不解析，当作没指定。
    static func pick(_ request: String, from installed: [String]) -> String? {
        let wanted = request.hasPrefix("v") ? String(request.dropFirst()) : request
        guard !wanted.isEmpty, wanted.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return installed.last { version in
            let bare = String(version.dropFirst())
            return bare == wanted || bare.hasPrefix(wanted + ".")
        }
    }

    private static func compare(_ first: String, _ second: String) -> Bool {
        let parse: (String) -> [Int] = { $0.dropFirst().split(separator: ".").map { Int($0) ?? 0 } }
        return parse(first).lexicographicallyPrecedes(parse(second))
    }
}

/// 把一个提交导出成干净的目录。
///
/// **不用 `git clone`**：本地克隆会硬链接 `.git/objects`（沙盒里能写就能污染原仓库），
/// 还会把全部历史暴露给 AI，包括以前提交过又删掉的 `.env`。
enum SourceExporter {

    static func export(repository: String, commit: String, to workspace: String) -> String? {
        // 提交号会进命令行，只认十六进制，免得被当成选项。
        guard commit.count >= 7, commit.allSatisfy(\.isHexDigit) else { return "提交号不合法" }
        let errors = OutputCollector()
        let spec = StreamingProcess.Spec(
            executable: "/bin/bash",
            arguments: [
                "-o", "pipefail", "-c",
                #"/usr/bin/git -C "$1" archive --format=tar "$2" | /usr/bin/tar -x -C "$3""#,
                "export", repository, commit, workspace,
            ],
            // 不读用户和系统的 git 配置：里面可能有改写 archive 行为的过滤器。
            environment: [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
                "LANG": "C",
            ],
            timeout: 300
        )
        let termination = StreamingProcess(spec) { stream, data in
            if stream == .stderr { errors.append(data) }
        }.run()
        if termination.succeeded { return nil }
        if termination.timedOut { return "导出源码超时" }
        let detail = errors.text.split(separator: "\n").last.map(String.init)
        return "导出源码失败：\(detail ?? termination.spawnError ?? "退出码 \(termination.status)")"
    }

    /// 和上一个标签比改了哪些文件。
    ///
    /// 沙盒里没有 .git，AI 自己算不出「这次改没改前端」，只能写进 blockers 等人回答 ——
    /// 每次发布都卡一次。App 在沙盒外算好交给它。没有更早的标签就返回 nil。
    static func changes(repository: String, commit: String, limit: Int = 300) -> ChangeSummary? {
        guard commit.count >= 7, commit.allSatisfy(\.isHexDigit) else { return nil }
        // `<commit>^` 起找：本次提交自己就带标签时，要比的是再往前那一个。
        guard let previous = git(repository, ["describe", "--tags", "--abbrev=0", commit + "^"])?
            .trimmingCharacters(in: .whitespacesAndNewlines), !previous.isEmpty,
              let diff = git(repository, ["diff", "--name-only", "--no-renames", previous, commit])
        else { return nil }
        let files = diff.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return ChangeSummary(previousTag: previous, files: files, limit: limit)
    }

    private static func git(_ repository: String, _ arguments: [String]) -> String? {
        let output = OutputCollector()
        let spec = StreamingProcess.Spec(
            executable: "/usr/bin/git",
            arguments: ["-C", repository] + arguments,
            environment: [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
                "LANG": "C",
            ],
            timeout: 30
        )
        let termination = StreamingProcess(spec) { stream, data in
            if stream == .stdout { output.append(data) }
        }.run()
        return termination.succeeded ? output.text : nil
    }

    /// `git archive` 带不出来的东西。不提醒的话构建会莫名其妙缺文件。
    static func warnings(inWorkspace workspace: String) -> [String] {
        var warnings: [String] = []
        if FileManager.default.fileExists(atPath: workspace + "/.gitmodules") {
            warnings.append("项目有 git submodule，导出的源码里没有它们的内容")
        }
        if let attributes = try? String(contentsOfFile: workspace + "/.gitattributes", encoding: .utf8),
           attributes.contains("filter=lfs") {
            warnings.append("项目用了 Git LFS，导出的源码里只有指针文件")
        }
        return warnings
    }
}

/// 本次提交和上一个标签之间改了哪些文件，给计划阶段的 AI 判断这次要发哪几块。
struct ChangeSummary: Equatable, Sendable {
    var previousTag: String
    var files: [String]
    /// 文件太多时只列前这么多个，顶层目录的计数总是全的。
    var limit: Int

    /// 按顶层目录计数：`server 12、web 3`。一眼看出前后端各改没改。
    var byTopDirectory: [(String, Int)] {
        var counts: [String: Int] = [:]
        for file in files {
            let top = file.split(separator: "/", maxSplits: 1).count > 1
                ? String(file.split(separator: "/")[0]) : "（根目录）"
            counts[top, default: 0] += 1
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
    }

    var promptText: String {
        if files.isEmpty { return "和上一个标签 \(previousTag) 相比没有文件改动。" }
        let tops = byTopDirectory.map { "\($0.0) \($0.1) 个" }.joined(separator: "、")
        var lines = files.prefix(limit).map { "- \($0)" }
        if files.count > limit { lines.append("- ……另有 \(files.count - limit) 个文件没列出") }
        return """
        和上一个标签 \(previousTag) 相比改了 \(files.count) 个文件（App 在沙盒外用 git diff 算的，可信）。按顶层目录：\(tops)。
        <changes since="\(previousTag)">
        \(lines.joined(separator: "\n"))
        </changes>
        """
    }
}

/// 打包产物。哈希由 App 在沙盒外计算，不采信 AI 的说法。
public struct PublishArtifact: Identifiable, Equatable, Sendable {
    public var path: String
    public var size: Int64
    public var sha256: String
    public var id: String { path }

    public init(path: String, size: Int64, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }

    static func list(in directory: String) -> [PublishArtifact] {
        guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return [] }
        var artifacts: [PublishArtifact] = []
        for case let relative as String in enumerator {
            let full = directory + "/" + relative
            // 只认普通文件。符号链接可能指向沙盒外面，跟过去等于替 AI 读了它读不到的文件。
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: full),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let digest = sha256(ofFileAt: full) else { continue }
            artifacts.append(.init(
                path: relative,
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                sha256: digest
            ))
        }
        return artifacts.sorted { $0.path < $1.path }
    }

    /// 分块读：产物可能有几百 MB。
    static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 在沙盒里跑一个阶段的 CLI，把输出解成事件。
final class AgentPhaseRunner: @unchecked Sendable {

    struct Launch: Sendable {
        var engine: AgentEngine
        var binary: String
        var apiKey: String
        var model: String?
    }

    struct Outcome: Sendable {
        var finalText: String?
        var reportedError = false
        var errors: [String] = []
        var costUSD: Double?
        var authFailed = false
        var cancelled = false
        var timedOut = false
        var exitedCleanly = false
        var setupError: String?
    }

    private let lock = NSLock()
    private var process: StreamingProcess?
    private var cancelRequested = false

    func cancel() {
        let current = lock.withLock { () -> StreamingProcess? in
            cancelRequested = true
            return process
        }
        current?.cancel()
    }

    func run(
        _ sandbox: SandboxRun,
        launch: Launch,
        phase: PublishPhase,
        prompt: String,
        timeout: TimeInterval,
        onEvent: @escaping @Sendable (AgentEvent) -> Void
    ) -> Outcome {
        var invocation: AgentInvocation
        switch launch.engine {
        case .claude:
            invocation = .claude(
                binary: launch.binary, run: sandbox, phase: phase,
                prompt: prompt, apiKey: launch.apiKey, model: launch.model
            )
            // Bash 工具默认 2 分钟超时，上限 10 分钟，装依赖和编译经常不够。
            invocation.environment["BASH_DEFAULT_TIMEOUT_MS"] = "900000"
            invocation.environment["BASH_MAX_TIMEOUT_MS"] = "3600000"
        case .codex:
            invocation = .codex(
                binary: launch.binary, run: sandbox,
                prompt: prompt, apiKey: launch.apiKey, model: launch.model
            )
        }

        do {
            try sandbox.prepare(phase: phase, protectedFiles: invocation.protectedFiles)
            try invocation.writeConfigFiles()
        } catch {
            return Outcome(setupError: "准备沙盒失败：\(error)")
        }
        // 上一个阶段留下的后台进程不能活到这个阶段。
        defer { ProcessSweeper.sweep(under: sandbox.root) }

        let state = StreamState(engine: launch.engine)
        let streaming = StreamingProcess(sandbox.spec(for: invocation, timeout: timeout)) { [weak self] stream, data in
            // 先解析再判断认证：同一块数据里可能既有「AI 开始跑命令」又有命令的输出。
            let events = stream == .stdout ? state.decode(data) : []
            if stream == .stderr { state.appendError(data) }
            for event in events { onEvent(event) }
            // 认证失败只在 AI 开始动手之前判断。之后 Key 肯定是好的，
            // 而构建输出里出现 401 很正常（比如私有 npm 源），不能当成 Key 被拒绝。
            if !state.modelResponded, AgentConnectionTest.looksLikeAuthFailure(String(decoding: data, as: UTF8.self)) {
                state.markAuthFailed()
                // Codex 遇到 401 会一直重试不退出。
                self?.cancel()
            }
        }
        let shouldRun = lock.withLock { () -> Bool in
            process = streaming
            return !cancelRequested
        }
        guard shouldRun else { return Outcome(cancelled: true) }
        let termination = streaming.run()
        lock.withLock { process = nil }

        var outcome = state.outcome
        outcome.cancelled = termination.cancelled && !outcome.authFailed
        outcome.timedOut = termination.timedOut
        outcome.exitedCleanly = termination.succeeded
        if !termination.launched { outcome.setupError = termination.spawnError ?? "CLI 没有启动" }
        if outcome.finalText == nil, outcome.errors.isEmpty, !termination.succeeded {
            // 没有任何结构化输出就退出了，stderr 的最后几行是唯一的线索。
            let tail = state.errorTail.replacingOccurrences(of: launch.apiKey, with: "<key>")
            if !tail.isEmpty { outcome.errors.append(tail) }
        }
        return outcome
    }

    /// 输出回调里的可变状态。回调来自同一个读线程，锁是给 `outcome` 的跨线程读取用的。
    private final class StreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var decoder: AgentStreamDecoder
        private var stored = Outcome()
        private var stderr = Data()
        private var responded = false

        init(engine: AgentEngine) {
            decoder = AgentStreamDecoder(engine: engine)
        }

        var modelResponded: Bool { lock.withLock { responded } }
        var outcome: Outcome { lock.withLock { stored } }
        var errorTail: String {
            lock.withLock { String(String(decoding: stderr, as: UTF8.self).suffix(600)) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func markAuthFailed() { lock.withLock { stored.authFailed = true } }

        func appendError(_ data: Data) {
            lock.withLock {
                stderr.append(data)
                if stderr.count > 64 * 1024 { stderr.removeFirst(stderr.count - 64 * 1024) }
            }
        }

        func decode(_ data: Data) -> [AgentEvent] {
            lock.withLock {
                let events = decoder.feed(data)
                for event in events {
                    switch event {
                    case .command, .tool:
                        // 只有工具调用算数：Key 被拒绝时 Claude 也会吐一条「消息」，内容就是报错。
                        responded = true
                    case .error(let text):
                        stored.errors.append(text)
                    case .finished(let text, let isError, let cost):
                        stored.finalText = text
                        stored.reportedError = isError
                        stored.costUSD = cost
                    case .message, .output:
                        break
                    }
                }
                return events
            }
        }
    }
}
