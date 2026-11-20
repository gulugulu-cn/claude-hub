import Foundation
import HubCore

/// 规范检查的执行端：跑项目自己的 report 命令、读它的拦截事件流。
///
/// 规则全在项目仓库里，这里一条都不认识 —— 只按协议 v1 调用和解读。
public enum GuardRunner {

    /// report 命令的上界。artux-v2 实测 0.4 秒；给 30 秒是为了大仓库，
    /// 超过它就当引擎卡死了，按「检查出错」显示，不能让一次检查无限挂着。
    public static let timeout: TimeInterval = 30

    /// 在项目根执行 report 命令并按协议解读。阻塞，别在主线程调。
    ///
    /// 走 `zsh -lc` 而不是直接 exec：命令是一整行 shell（`node tools/guard/cli.mjs --report`），
    /// 而且 GUI app 从 launchd 继承的 PATH 里**没有 node** —— 登录 shell 才会把
    /// /usr/local/bin、nvm 之类补进来。终端里跑测试永远复现不出这个问题。
    public static func run(manifest: GuardManifest, projectPath: String) -> GuardOutcome {
        let result = Shell.run(
            "/bin/zsh", ["-lc", manifest.report],
            timeout: timeout,
            currentDirectory: projectPath
        )
        return GuardOutcome.interpret(
            status: result.status, stdout: result.stdout, stderr: result.stderr,
            launched: result.launched, timedOut: result.timedOut
        )
    }
}

/// 拦截事件流的增量读取。
///
/// 协议说文件超过 1000 行会被截到最近 500 行，所以**不能记字节偏移** ——
/// 截断后偏移会指到文件中间某处，要么漏掉新事件、要么读出半行。
/// 这里每次整份重读（最多 1000 行，很小），按事件 id 和上一次比，
/// 新出现的才算新事件。
///
/// 已见集合只保留「当前文件里还在的」那些键：被截掉的旧事件不会再出现，
/// 留着它们只会让集合无限长。
public struct GuardEventTail: Sendable {
    public let url: URL
    private var seen: Set<String> = []
    private var primed = false
    private var lastStamp: Stamp?

    /// 文件的「有没有变」指纹。mtime 一样、大小一样就不重读。
    struct Stamp: Equatable {
        let modified: Date
        let size: UInt64
    }

    public init(url: URL) {
        self.url = url
    }

    /// 读一次，返回上次以来新增的事件（按文件里的顺序）。
    ///
    /// 第一次调用只记账、不返回：app 启动时文件里已有的是历史，不是新拦截，
    /// 把几百条历史一口气弹成通知是灾难。文件还不存在时也算「第一次已读过」——
    /// 之后建出来的第一条就是新事件（artux-v2 的 runtime/guard/ 要到第一次拦截才会建）。
    public mutating func poll() -> [GuardEvent] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else {
            primed = true
            seen = []
            lastStamp = nil
            return []
        }
        let stamp = Stamp(
            modified: attributes[.modificationDate] as? Date ?? .distantPast,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        )
        if primed, stamp == lastStamp { return [] }
        lastStamp = stamp

        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let parsed = GuardEvent.parse(lines: text)
        let keys = Set(parsed.map(\.key))
        defer { seen = keys }
        guard primed else {
            primed = true
            return []
        }
        var emitted: Set<String> = []
        return parsed.compactMap { item in
            guard !seen.contains(item.key), emitted.insert(item.key).inserted else { return nil }
            return item.event
        }
    }

    /// 文件里现存的全部事件，最新的在前。给界面的「最近拦截」用。
    public func recent(limit: Int = 20) -> [GuardEvent] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Array(GuardEvent.parse(lines: text).map(\.event).reversed().prefix(limit))
    }
}
