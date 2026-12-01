import Foundation

/// 读 `server-maintenance` 仓库：以前在 Claude 会话里部署时用的服务器清单、每台服务器的知识库。
///
/// 那套机制靠交互式会话 + 个人 skill，换人换机器就复现不了；发布器不照搬它，
/// 只把里面的**事实**拿过来：服务器有哪些、项目以前部署在哪个目录、上次怎么发的。
/// 这些事实进计划提示词，计划照旧要人确认。
///
/// ```
/// server-maintenance/
/// ├── servers.yaml          别名 + 元数据（不存 IP，连接信息在 ~/.ssh/config）
/// ├── memory/{alias}.md     每台服务器一份：项目表、Nginx 表、`## 操作历史` 表
/// └── skills/deploy-*/      部署手册（见 `SkillCatalog`）
/// ```
///
/// 除了 `appendHistory`，这里全是只读的。
public struct ServerMaintenance: Sendable {
    public let root: String

    public init(root: String) {
        self.root = root
    }

    /// 找仓库：先看 projects.yaml 里登记的路径，再看默认位置。不存在就是 nil，界面上整块不显示。
    public static func locate(registeredPath: String? = nil) -> ServerMaintenance? {
        let candidates = [registeredPath, NSHomeDirectory() + "/Documents/code/server-maintenance"].compactMap { $0 }
        for path in candidates where FileManager.default.fileExists(atPath: path + "/servers.yaml") {
            return ServerMaintenance(root: path)
        }
        return nil
    }

    public var skillsDirectory: String { root + "/skills" }

    func memoryPath(alias: String) -> String { root + "/memory/\(alias).md" }

    // MARK: - servers.yaml

    public struct Server: Equatable, Sendable, Identifiable {
        public var alias: String
        public var label: String
        public var group: String
        public var tags: [String]
        public var id: String { alias }
        public var isProduction: Bool { tags.contains("production") }
    }

    public func servers() -> [Server] {
        guard let text = try? String(contentsOfFile: root + "/servers.yaml", encoding: .utf8) else { return [] }
        return Self.parseServers(text)
    }

    /// 文件格式是固定的四种行，不值得拉一个 YAML 库进来。认不出的行跳过。
    static func parseServers(_ text: String) -> [Server] {
        var result: [Server] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if let value = Self.value(of: "- alias:", in: line) {
                result.append(Server(alias: value, label: "", group: "", tags: []))
                continue
            }
            guard !result.isEmpty else { continue }
            if let value = Self.value(of: "label:", in: line) {
                result[result.count - 1].label = value
            } else if let value = Self.value(of: "group:", in: line) {
                result[result.count - 1].group = value
            } else if let value = Self.value(of: "tags:", in: line) {
                result[result.count - 1].tags = value
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        }
        return result.filter { !$0.alias.isEmpty }
    }

    private static func value(of key: String, in line: String) -> String? {
        guard line.hasPrefix(key) else { return nil }
        var value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
        return value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    // MARK: - ~/.ssh/config

    /// `ssh -G` 解析出的最终连接参数。
    public struct Resolved: Equatable, Sendable {
        public var host: String
        public var user: String
        public var port: Int
        public var identityFiles: [String]
        /// 走跳板机的：发布器的 ssh 配置写死了 `ProxyCommand none`，连不上。
        public var usesJump: Bool
    }

    /// 让 OpenSSH 自己解析 `~/.ssh/config`（Include、Match、通配都算进去），比自己解析靠谱。
    /// 只读：`-G` 打印配置后退出，不连接。
    public static func resolve(alias: String) -> Resolved? {
        guard PublishServer.isValidHost(alias) else { return nil }
        let output = SSHCommand.run("/usr/bin/ssh", ["-G", alias], timeout: 5)
        guard output.termination.succeeded else { return nil }
        return parseResolved(output.stdout)
    }

    static func parseResolved(_ text: String) -> Resolved? {
        var host = "", user = "", port = 22, identities: [String] = [], jump = false
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0].lowercased() {
            case "hostname": host = parts[1]
            case "user": user = parts[1]
            case "port": port = Int(parts[1]) ?? 22
            case "identityfile": identities.append((parts[1] as NSString).expandingTildeInPath)
            case "proxyjump", "proxycommand": if parts[1] != "none" { jump = true }
            default: break
            }
        }
        guard !host.isEmpty else { return nil }
        return Resolved(host: host, user: user, port: port, identityFiles: identities, usesJump: jump)
    }

    // MARK: - memory/{alias}.md

    /// 以前部署过这个项目的地方：哪台服务器、哪个目录。
    public struct ProjectHint: Equatable, Sendable {
        public var alias: String
        public var directory: String
        /// 表格里那一行的原文，给人看「这条推荐是从哪来的」。
        public var row: String
    }

    public func projectHints(project: String) -> [ProjectHint] {
        servers().flatMap { server -> [ProjectHint] in
            guard let text = try? String(contentsOfFile: memoryPath(alias: server.alias), encoding: .utf8) else { return [] }
            return Self.projectHints(in: text, project: project, alias: server.alias)
        }
    }

    /// 表格行里有一格等于项目名、另一格是绝对路径，就算一条。
    /// 没有表格行但有 `## <项目> 部署详情` 一节的，从那一节里找第一个绝对路径。
    static func projectHints(in text: String, project: String, alias: String) -> [ProjectHint] {
        let wanted = normalize(project)
        var hints: [ProjectHint] = []
        for line in text.split(separator: "\n").map(String.init) where line.hasPrefix("|") {
            let cells = tableCells(line)
            guard cells.contains(where: { normalize($0) == wanted }),
                  let directory = cells.first(where: { $0.hasPrefix("/") }) else { continue }
            hints.append(ProjectHint(alias: alias, directory: directory, row: line))
        }
        if hints.isEmpty, let hint = treeHint(in: text, project: project, alias: alias) {
            hints.append(hint)
        }
        if hints.isEmpty, let section = section(in: text, matching: { normalize($0).hasPrefix(wanted) && $0.contains("部署") }),
           let match = section.firstMatch(of: absolutePath) {
            hints.append(ProjectHint(alias: alias, directory: String(match.1), row: section.split(separator: "\n").first.map(String.init) ?? ""))
        }
        return hints
    }

    /// 前面是行首、空白、反引号或括号的绝对路径。`deploy/docker-compose/` 这种相对路径不算。
    nonisolated(unsafe) private static let absolutePath = #/(?:^|[\s`(])(/[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)+)/#

    /// 「关键目录」那种目录树：`/data/code/` 一行，下面 `├── erp-admin/`。
    static func treeHint(in text: String, project: String, alias: String) -> ProjectHint? {
        let wanted = normalize(project)
        var base: String?
        var inFence = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") { inFence.toggle(); base = nil; continue }
            guard inFence else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("/") {
                base = String(trimmed.prefix { !$0.isWhitespace })
                continue
            }
            guard let base, let marker = trimmed.range(of: "── ") else { continue }
            let name = trimmed[marker.upperBound...].prefix { !$0.isWhitespace }
            guard name.hasSuffix("/"), normalize(String(name.dropLast())) == wanted else { continue }
            let directory = (base.hasSuffix("/") ? base : base + "/") + name.dropLast()
            return ProjectHint(alias: alias, directory: directory, row: trimmed)
        }
        return nil
    }

    public struct HistoryEntry: Equatable, Sendable {
        public var alias: String
        public var date: String
        public var action: String
        public var actor: String
        public var result: String
    }

    /// `## 操作历史` 表里提到这个项目的行，最近的在前。
    public func history(project: String, alias: String? = nil, limit: Int = 5) -> [HistoryEntry] {
        let aliases = alias.map { [$0] } ?? servers().map(\.alias)
        let entries = aliases.flatMap { alias -> [HistoryEntry] in
            guard let text = try? String(contentsOfFile: memoryPath(alias: alias), encoding: .utf8) else { return [] }
            return Self.history(in: text, project: project, alias: alias)
        }
        return Array(entries.sorted { $0.date > $1.date }.prefix(limit))
    }

    static func history(in text: String, project: String, alias: String) -> [HistoryEntry] {
        guard let section = section(in: text, matching: { $0.contains("操作历史") }) else { return [] }
        let wanted = normalize(project)
        return section.split(separator: "\n").map(String.init).compactMap { line in
            let cells = tableCells(line)
            guard cells.count >= 4, !cells[0].hasPrefix("-"), cells[0] != "日期",
                  normalize(cells[1]).contains(wanted) else { return nil }
            return HistoryEntry(alias: alias, date: cells[0], action: cells[1], actor: cells[2], result: cells[3])
        }
    }

    /// 计划提示词用：这台服务器的整份知识库。太长的截断，免得挤掉别的上下文。
    public func memoryText(alias: String, limit: Int = 24_000) -> String? {
        guard let text = try? String(contentsOfFile: memoryPath(alias: alias), encoding: .utf8) else { return nil }
        guard text.utf8.count > limit else { return text }
        return String(decoding: Data(text.utf8).prefix(limit), as: UTF8.self) + "\n…（后面截断了）"
    }

    // MARK: - 回写

    public enum AppendError: Error, Equatable {
        case noMemoryFile
        case noHistoryTable
        case writeFailed(String)
    }

    /// 在 `## 操作历史` 表的最后一行后面加一行。只改这一个文件，不提交。
    public func appendHistory(alias: String, date: String, action: String, result: String) -> Result<Void, AppendError> {
        let path = memoryPath(alias: alias)
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .failure(.noMemoryFile) }
        let row = "| \(Self.cell(date)) | \(Self.cell(action)) | Vibe Foreman 发布器 | \(Self.cell(result)) |"
        guard let updated = Self.appendingHistoryRow(row, to: text) else { return .failure(.noHistoryTable) }
        do {
            try updated.write(toFile: path, atomically: true, encoding: .utf8)
            return .success(())
        } catch {
            return .failure(.writeFailed("\(error)"))
        }
    }

    static func appendingHistoryRow(_ row: String, to text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        guard let heading = lines.firstIndex(where: { $0.hasPrefix("#") && $0.contains("操作历史") }) else { return nil }
        var end = lines.count
        for index in (heading + 1)..<lines.count where lines[index].hasPrefix("#") {
            end = index
            break
        }
        guard let last = (heading + 1..<end).last(where: { lines[$0].hasPrefix("|") }) else { return nil }
        lines.insert(row, at: last + 1)
        return lines.joined(separator: "\n")
    }

    // MARK: - 零件

    /// 表格单元格里不能有竖线和换行。
    private static func cell(_ value: String) -> String {
        value.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
    }

    static func tableCells(_ line: String) -> [String] {
        guard line.hasPrefix("|") else { return [] }
        return line.split(separator: "|", omittingEmptySubsequences: false)
            .dropFirst().dropLast()
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`")) }
    }

    static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespaces)
    }

    /// 标题满足条件的那一节（不含下一个同级或更高级标题之后的内容）。
    private static func section(in text: String, matching: (String) -> Bool) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("#") && matching($0.trimmingCharacters(in: CharacterSet(charactersIn: "# "))) }) else { return nil }
        let level = lines[start].prefix { $0 == "#" }.count
        var end = lines.count
        for index in (start + 1)..<lines.count {
            let hashes = lines[index].prefix { $0 == "#" }.count
            if hashes > 0, hashes <= level { end = index; break }
        }
        return lines[start..<end].joined(separator: "\n")
    }
}
