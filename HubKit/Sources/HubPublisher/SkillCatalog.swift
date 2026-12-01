import CryptoKit
import Foundation

/// 本机的 Claude skills，给发布配置勾选「部署手册」用。
///
/// 沙盒里的 AI 读不到 `~/.claude/skills`，这是有意的：发布要能复现，不能依赖谁机器上装了什么。
/// 所以 skill 不是「让 AI 去加载」，而是**每次发布时把原文快照进这次运行**、写进计划提示词、
/// 记下 sha256。事后看记录就知道那次计划是照着哪个版本的手册写的。
public enum SkillCatalog {

    public struct Skill: Equatable, Sendable, Identifiable {
        public var name: String
        public var description: String
        /// 解析过软链的真实路径。
        public var path: String
        /// 来源仓库的目录名（如 server-maintenance），没有就是所在目录。
        public var source: String
        public var id: String { name }
    }

    /// 发布时冻结下来的一份。
    public struct Snapshot: Equatable, Sendable {
        public var name: String
        public var path: String
        public var sha256: String
        public var text: String
        public var truncated: Bool
    }

    static let snapshotLimit = 40_000

    public static func discover(
        directories: [String] = [NSHomeDirectory() + "/.claude/skills"]
    ) -> [Skill] {
        var seen = Set<String>()
        var result: [Skill] = []
        let manager = FileManager.default
        for directory in directories {
            for name in ((try? manager.contentsOfDirectory(atPath: directory)) ?? []).sorted() {
                let file = ((directory + "/" + name + "/SKILL.md") as NSString).resolvingSymlinksInPath
                guard !seen.contains(file),
                      let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
                seen.insert(file)
                let meta = frontmatter(text)
                result.append(Skill(
                    name: meta["name"] ?? name,
                    description: meta["description"] ?? "",
                    path: file,
                    source: source(of: file)
                ))
            }
        }
        // 同名的只留第一个：前面的目录优先。
        var names = Set<String>()
        return result.filter { names.insert($0.name).inserted }
    }

    /// `---` 之间的 `key: value`。只认单行值，够用了。
    static func frontmatter(_ text: String) -> [String: String] {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var values: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !key.isEmpty, !value.isEmpty { values[key] = value }
        }
        return values
    }

    /// `.../server-maintenance/skills/deploy-x/SKILL.md` → `server-maintenance`。
    static func source(of file: String) -> String {
        let parts = file.split(separator: "/").map(String.init)
        if let index = parts.lastIndex(of: "skills"), index > 0 { return parts[index - 1] }
        return parts.dropLast(2).last ?? ""
    }

    /// 推荐给这个项目的：名字去掉 `deploy-` 后等于项目名。
    public static func isRecommended(_ skill: Skill, for project: String) -> Bool {
        let base = skill.name.hasPrefix("deploy-") ? String(skill.name.dropFirst("deploy-".count)) : skill.name
        return ServerMaintenance.normalize(base) == ServerMaintenance.normalize(project)
    }

    /// 和部署有关的排前面，推荐的最前。
    public static func sorted(_ skills: [Skill], for project: String) -> [Skill] {
        func rank(_ skill: Skill) -> Int {
            if isRecommended(skill, for: project) { return 0 }
            if skill.name.hasPrefix("deploy-") || skill.source == "server-maintenance" { return 1 }
            return 2
        }
        return skills.sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    /// 读原文、算指纹。找不到的返回 nil，由调用方报给人。
    public static func snapshot(_ skill: Skill) -> Snapshot? {
        guard let data = FileManager.default.contents(atPath: skill.path) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let truncated = data.count > snapshotLimit
        let text = String(decoding: truncated ? data.prefix(snapshotLimit) : data, as: UTF8.self)
        return Snapshot(name: skill.name, path: skill.path, sha256: digest, text: text, truncated: truncated)
    }
}
