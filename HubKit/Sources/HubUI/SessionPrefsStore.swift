import Foundation
import HubCore
import Observation

/// 用户给会话起的别名、以及从岛上列表里藏起来的会话。
///
/// ## 为什么别名存在 Hub 这边，不写回 `~/.claude/sessions/<PID>.json`
///
/// 那个文件是 Claude Code 自己维护的，状态每变一次它就整份重写 ——
/// 写进去的 `name` 下一轮就可能被它盖回 `zhouxiuhang-5b`。
/// 别人的权威文件只读不写，这是 `SessionStore` 一直守着的边界。
///
/// 按 **sessionId** 记而不是 PID：`--resume` 之后 PID 会换，sessionId 不变，
/// 用户起的名字应该跟着会话走。
///
/// ## 隐藏不是结束
///
/// 隐藏只影响岛上的列表，进程照跑。所以有一条必须守住：
/// **它停下来等你的时候要重新冒出来**（见 `SessionPrefsStore.isVisible`）——
/// 否则"藏起来"就成了"它等你一下午你都不知道"。
@Observable
@MainActor
public final class SessionPrefsStore {

    /// sessionId → 别名。
    public private(set) var aliases: [String: String] = [:]
    /// 从岛上列表藏起来的 sessionId。
    public private(set) var hidden: Set<String> = []

    @ObservationIgnored private let url: URL?

    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/claude-hub/session-prefs.json")
    }

    /// nil = 不落盘（测试和演示模式用），理由同 `ClosedSessionStore`。
    public init(url: URL? = SessionPrefsStore.defaultURL) {
        self.url = url
        load()
    }

    // MARK: - 别名

    /// 设别名。空白 = 清掉别名、回到 Claude 起的名字 ——
    /// 用户把输入框清空再点确定，意思就是"不要我起的那个了"。
    public func setAlias(_ alias: String, for sessionId: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard aliases.removeValue(forKey: sessionId) != nil else { return }
        } else {
            guard aliases[sessionId] != trimmed else { return }
            aliases[sessionId] = trimmed
        }
        persist()
    }

    public func clearAlias(for sessionId: String) {
        setAlias("", for: sessionId)
    }

    /// 把别名套到会话上。没有别名的原样返回。
    ///
    /// 在 `SessionStore` 这一层套而不是在每个视图里各查一遍：
    /// 岛、主窗口、通知、「已结束」名册都读 `session.name`，
    /// 各查各的必然漏掉几处，同一个会话在不同地方叫不同的名字。
    public nonisolated static func applyAliases(
        _ aliases: [String: String], to sessions: [AgentSession]
    ) -> [AgentSession] {
        guard !aliases.isEmpty else { return sessions }
        return sessions.map { session in
            guard let alias = aliases[session.sessionId] else { return session }
            return session.renamed(alias)
        }
    }

    // MARK: - 隐藏

    public func hide(_ sessionId: String) {
        guard hidden.insert(sessionId).inserted else { return }
        persist()
    }

    public func unhideAll() {
        guard !hidden.isEmpty else { return }
        hidden.removeAll()
        persist()
    }

    /// 会话退出了就把它从隐藏名单里划掉。
    ///
    /// 只划**亲眼看着消失**的那些（上一轮在、这一轮不在），不按"当前列表里没有"清：
    /// app 刚启动、或者 sessions 目录一时读不出来时列表是空的，
    /// 按那个清会把名单整个抹掉。别名不清 —— resume 回来还该叫用户起的名字。
    public func forgetHidden(departed: Set<String>) {
        let gone = hidden.intersection(departed)
        guard !gone.isEmpty else { return }
        hidden.subtract(gone)
        persist()
    }

    /// 岛上列表该不该显示它。
    ///
    /// **waiting 的一律显示**，哪怕被藏了 —— 见类型注释「隐藏不是结束」。
    public nonisolated static func isVisible(_ session: AgentSession, hidden: Set<String>) -> Bool {
        session.status == .waiting || !hidden.contains(session.sessionId)
    }

    // MARK: - 持久化

    private struct Payload: Codable {
        var aliases: [String: String]
        var hidden: [String]
    }

    private func load() {
        guard let url,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Payload.self, from: data)
        else { return }
        aliases = decoded.aliases
        hidden = Set(decoded.hidden)
    }

    private func persist() {
        guard let url else { return }
        let payload = Payload(aliases: aliases, hidden: hidden.sorted())
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}

extension AgentSession {
    /// 换个名字的副本。其余字段原样保留 —— 身份、状态、时间戳一个都不能动。
    func renamed(_ name: String) -> AgentSession {
        AgentSession(
            sessionId: sessionId, pid: pid, cwd: cwd, name: name,
            status: status, rawStatus: rawStatus, kind: kind,
            waitingFor: waitingFor, jobId: jobId, version: version,
            startedAt: startedAt, statusUpdatedAt: statusUpdatedAt, updatedAt: updatedAt
        )
    }
}
