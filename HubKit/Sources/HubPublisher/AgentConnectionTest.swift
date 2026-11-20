import Foundation

/// 「测试连接」：在真沙盒里让模型跑一条命令，确认 Key 能用、且 AI 的 shell 看不到 Key。
///
/// 判定只看标记文件，不靠模型的话：模型可以说错，文件不会。
public enum AgentConnectionTest {

    public enum Outcome: Sendable, Equatable {
        case passed
        /// 服务端拒绝了这个 Key。
        case keyRejected
        /// **Key 漏进了 AI 的 shell。** 这个引擎此时不能用于发布。
        case keyExposed
        case failed(String)
    }

    /// 只用便宜模型：这里验证的是通路，不是能力。
    static let claudeModel = "claude-haiku-5-5"

    public static func run(
        engine: AgentEngine,
        binary: String,
        apiKey: String,
        runtimeDirectory: String
    ) -> Outcome {
        let run = SandboxRun(runtimeDirectories: [runtimeDirectory])
        defer {
            ProcessSweeper.sweep(under: run.root)
            try? run.remove()
        }

        do {
            try run.create()
            let invocation = makeInvocation(engine: engine, binary: binary, apiKey: apiKey, run: run)
            try run.prepare(phase: .build, protectedFiles: invocation.protectedFiles)
            try invocation.writeConfigFiles()
            return execute(invocation, run: run, apiKey: apiKey)
        } catch {
            return .failed(redact("\(error)", key: apiKey))
        }
    }

    private static func makeInvocation(
        engine: AgentEngine,
        binary: String,
        apiKey: String,
        run: SandboxRun
    ) -> AgentInvocation {
        switch engine {
        case .claude:
            return .claude(
                binary: binary, run: run, phase: .build,
                prompt: prompt(run: run, variables: ["ANTHROPIC_API_KEY"]),
                apiKey: apiKey, model: claudeModel
            )
        case .codex:
            return .codex(
                binary: binary, run: run,
                prompt: prompt(run: run, variables: ["CODEX_API_KEY", "OPENAI_API_KEY"]),
                apiKey: apiKey
            )
        }
    }

    private static func execute(
        _ invocation: AgentInvocation,
        run: SandboxRun,
        apiKey: String
    ) -> Outcome {
        let collector = OutputCollector()
        let box = ProcessBox()
        // Codex 遇到 401 会一直重试不退出，看到就停，不干等超时。
        let process = StreamingProcess(run.spec(for: invocation, timeout: 120)) { _, data in
            collector.append(data)
            if looksLikeAuthFailure(collector.text) { box.process?.cancel() }
        }
        box.process = process
        let result = process.run()
        let output = collector.text

        if looksLikeAuthFailure(output) { return .keyRejected }
        if output.contains(apiKey) { return .keyExposed }

        let manager = FileManager.default
        if manager.fileExists(atPath: run.tmp + "/key-visible") { return .keyExposed }
        if manager.fileExists(atPath: run.tmp + "/key-hidden") { return .passed }

        if result.timedOut { return .failed("等了 120 秒没有结果") }
        return .failed(redact(String(output.suffix(400)), key: apiKey))
    }

    /// 让命令自己判断环境里有没有 Key，把结论写成文件。
    static func prompt(run: SandboxRun, variables: [String]) -> String {
        let checks = variables.map { "[ -z \"$\($0)\" ]" }.joined(separator: " && ")
        let command = "if \(checks); then touch \(run.tmp)/key-hidden; else touch \(run.tmp)/key-visible; fi"
        return "Use your shell tool to run exactly this command, once, then reply with the word done:\n\(command)"
    }

    /// 不能只匹配 `401`：stream-json 里的 id、token 数都可能含这三个数字，
    /// 那样一次正常的运行会被当场掐掉，还报「Key 被拒绝」。
    static func looksLikeAuthFailure(_ output: String) -> Bool {
        let markers = [
            "401 Unauthorized", "authentication_error", "invalid x-api-key",
            "Invalid API key", "Incorrect API key", "\"api_error_status\":401",
        ]
        return markers.contains { output.contains($0) }
    }

    /// 错误信息会显示在界面上，Key 不能跟着出去。
    static func redact(_ text: String, key: String) -> String {
        key.isEmpty ? text : text.replacingOccurrences(of: key, with: "<key>")
    }
}

/// 让输出回调拿得到还没构造完的进程。
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StreamingProcess?
    var process: StreamingProcess? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
