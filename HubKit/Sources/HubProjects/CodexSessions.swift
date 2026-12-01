import Foundation
import HubProbe

/// Codex 的一个会话：主线程 + 它派生出来的子代理线程，落盘时是多个 rollout 文件。
///
/// 对人来说"一个会话"就是 Codex 侧栏里的一行；子代理是它的一部分，
/// 单独列出来只会多出几百行没有标题的 "Gauss" "Faraday"。
public struct CodexSession: Identifiable, Sendable, Hashable {
    public let id: String
    public let title: String
    public let cwd: String
    public let updated: Date
    public let files: [String]
    public let bytes: Int64
    public let subagents: Int

    public var projectName: String {
        cwd.isEmpty ? "未知目录" : (cwd as NSString).lastPathComponent
    }
}

/// 列出 / 删除 Codex 的会话文件。
///
/// 标题、目录、父子关系来自 `~/.codex/state_5.sqlite`，**只读**：
/// Codex 运行时一直在写这个库，我们去改它有把库写坏的风险。代价是删掉文件后
/// Codex 侧栏里可能还留着那一行，点开会提示找不到记录。
public enum CodexSessions {

    /// rollout 文件名里的线程 id：`rollout-2026-11-09T16-44-29-<uuid>.jsonl[.zst]`。
    static func threadID(fromFile path: String) -> String? {
        var name = (path as NSString).lastPathComponent
        for suffix in [".zst", ".jsonl"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        guard name.count >= 36 else { return nil }
        let id = String(name.suffix(36))
        return UUID(uuidString: id) == nil ? nil : id
    }

    struct FileEntry: Sendable {
        let path: String
        let size: Int64
        let modified: Date
    }

    struct ThreadRow: Sendable {
        let id: String
        let title: String
        let name: String
        let nickname: String
        let cwd: String
        let updated: Date
        let parent: String?
    }

    public static func load(home: String = NSHomeDirectory()) -> [CodexSession] {
        let codex = home + "/.codex"
        let files = ["sessions", "archived_sessions"].flatMap { rolloutFiles(under: codex + "/" + $0) }
        return group(files: files, threads: readThreads(db: codex + "/state_5.sqlite"))
    }

    /// 把文件按"根线程"归组。纯函数，便于测试。
    static func group(files: [FileEntry], threads: [ThreadRow]) -> [CodexSession] {
        let byID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // 顺着父链找根。限 16 层防环：数据库是别人的，不能假定它没坏。
        func root(of id: String) -> String {
            var current = id
            for _ in 0..<16 {
                // 父线程不在库里（被 Codex 清掉了）就停在这一层，子代理自己成一组。
                guard let parent = byID[current]?.parent, parent != current, byID[parent] != nil
                else { break }
                current = parent
            }
            return current
        }

        var buckets: [String: [FileEntry]] = [:]
        for file in files {
            guard let id = threadID(fromFile: file.path) else { continue }
            buckets[root(of: id), default: []].append(file)
        }

        return buckets.map { rootID, files in
            let row = byID[rootID]
            let fileIDs = Set(files.compactMap { threadID(fromFile: $0.path) })
            let latestFile = files.map(\.modified).max() ?? .distantPast
            return CodexSession(
                id: rootID,
                title: row.map(displayTitle) ?? "（Codex 索引里没有这条记录）",
                cwd: row?.cwd ?? "",
                updated: max(row?.updated ?? .distantPast, latestFile),
                files: files.map(\.path).sorted(),
                bytes: files.reduce(0) { $0 + $1.size },
                subagents: fileIDs.subtracting([rootID]).count
            )
        }
        .sorted { $0.bytes > $1.bytes }
    }

    /// 一行能看懂的标题。
    ///
    /// `title` 经常是用户第一条消息原文，带着附件说明的大段前缀
    /// （"# Files mentioned by the user: … ## My request: 真正的问题"）。
    static func displayTitle(_ row: ThreadRow) -> String {
        if !row.name.isEmpty { return row.name }
        var text = row.title
        if let range = text.range(of: "## My request:") {
            text = String(text[range.upperBound...])
        }
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
        if let line { return line.count > 80 ? String(line.prefix(80)) + "…" : line }
        if !row.nickname.isEmpty { return "子代理 \(row.nickname)" }
        return "（无标题）"
    }

    public static func delete(_ sessions: [CodexSession]) -> CleanupOutcome {
        let outcome = DiskCleanup.remove(sessions.flatMap(\.files))
        let home = NSHomeDirectory()
        for dir in ["sessions", "archived_sessions"] {
            DiskCleanup.pruneEmptyDirectories(under: home + "/.codex/" + dir)
        }
        return outcome
    }

    // MARK: - 读盘

    static func rolloutFiles(under root: String) -> [FileEntry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .totalFileAllocatedSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var found: [FileEntry] = []
        for case let url as URL in walker {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            found.append(FileEntry(
                path: url.path,
                size: Int64(v.totalFileAllocatedSize ?? 0),
                modified: v.contentModificationDate ?? .distantPast
            ))
        }
        return found
    }

    /// 用系统自带的 sqlite3 只读查询。库不在或读不了就返回空 —— 文件照样列，只是没标题。
    static func readThreads(db: String) -> [ThreadRow] {
        guard FileManager.default.fileExists(atPath: db) else { return [] }
        let sql = """
            SELECT t.id, t.title, COALESCE(t.name, '') AS name,
                   COALESCE(t.agent_nickname, '') AS nickname, t.cwd, t.updated_at,
                   e.parent_thread_id AS parent
            FROM threads t LEFT JOIN thread_spawn_edges e ON e.child_thread_id = t.id
            """
        let r = Shell.run("/usr/bin/sqlite3", ["-readonly", "-json", db, sql], timeout: 30)
        guard r.answered, r.succeeded else { return [] }
        return parseThreads(r.stdout)
    }

    static func parseThreads(_ json: String) -> [ThreadRow] {
        guard let data = json.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let updated = (row["updated_at"] as? NSNumber)?.doubleValue ?? 0
            return ThreadRow(
                id: id,
                title: row["title"] as? String ?? "",
                name: row["name"] as? String ?? "",
                nickname: row["nickname"] as? String ?? "",
                cwd: row["cwd"] as? String ?? "",
                updated: Date(timeIntervalSince1970: updated),
                parent: row["parent"] as? String
            )
        }
    }
}
