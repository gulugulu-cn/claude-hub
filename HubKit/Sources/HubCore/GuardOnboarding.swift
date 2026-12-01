import Foundation

// 接入规范检查：`hubagents init` 生成的初稿，以及交给项目 AI 的两段提示。
//
// 初稿只描述仓库现状（每个顶层目录照现状放行），不是规范。每个项目的规范不一样，
// Hub 没资格替项目定 —— 收紧成真正的规范这一步交给在项目里运行的 AI，
// 它读得到项目自己的 CLAUDE.md / AGENTS.md / docs。所以这里的提示只有事实和要求，没有结论。

/// `hubagents init` 的输出（dry-run 和 --write 同一结构）。
public struct GuardDraft: Codable, Equatable, Sendable {
    public struct TopDir: Codable, Equatable, Sendable {
        public let path: String
        public let files: Int
    }

    public struct Facts: Codable, Equatable, Sendable {
        public let trackedFiles: Int
        public let rootFiles: Int
        public let topDirs: [TopDir]
        public let buildDirs: [String]
        public let junkFiles: [String]
        /// 被 git 忽略、但不是公认构建产物的条目。初稿故意不声明它们，接入后会作为提醒出现。
        public let undeclaredIgnored: [String]
        /// 名字里带花括号、写不进声明的顶层条目。
        public let skipped: [String]
    }

    public let framework: String
    public let languages: [String]
    /// 文件名（project.yaml / structure.yaml）→ 原文。
    public let files: [String: String]
    public let facts: Facts

    /// 固定顺序：先档案、后结构。
    public var orderedFiles: [(name: String, text: String)] {
        files.keys.sorted { order($0) < order($1) }.map { ($0, files[$0] ?? "") }
    }

    private func order(_ name: String) -> Int {
        ["project.yaml", "structure.yaml", "rules.yaml"].firstIndex(of: name) ?? 99
    }
}

public enum GuardOnboarding {

    /// 写入初稿之后，请项目 AI 把它收紧成真正的规范。
    /// - Parameter written: 初稿是否已经在项目里（决定是「修改 .hubagents/」还是「先创建」）。
    public static func refinePrompt(project: String, projectPath: String, draft: GuardDraft,
                                    written: Bool, hubagents: String, specPath: String?) -> String {
        var lines: [String] = []
        lines.append("项目 \(project)（\(projectPath)）要接入 Hub 的规范检查。")
        if written {
            lines.append("Hub 已经在 .hubagents/ 里写了一份按仓库现状生成的初稿：每个顶层目录照现状放行，所以现在检查是 0 违规，但它还不是规范。")
        } else {
            lines.append("下面是 hubagents init 按仓库现状生成的初稿（还没写进项目）：每个顶层目录照现状放行，它还不是规范。请把它写进 .hubagents/ 再完善。")
        }
        lines.append("")
        lines.append("事实：")
        lines.append("- 识别出的框架：\(draft.framework)；语言：\(draft.languages.isEmpty ? "未识别" : draft.languages.joined(separator: "、"))")
        lines.append("- 已跟踪文件 \(draft.facts.trackedFiles) 个，根目录文件 \(draft.facts.rootFiles) 个，顶层目录 \(draft.facts.topDirs.count) 个")
        if !draft.facts.buildDirs.isEmpty {
            lines.append("- 已按公认构建产物声明：\(draft.facts.buildDirs.joined(separator: "、"))")
        }
        if !draft.facts.undeclaredIgnored.isEmpty {
            let shown = draft.facts.undeclaredIgnored.prefix(30).joined(separator: "、")
            let more = draft.facts.undeclaredIgnored.count > 30 ? " 等 \(draft.facts.undeclaredIgnored.count) 项" : ""
            lines.append("- 被 git 忽略、初稿没有声明的：\(shown)\(more)")
        }
        if !draft.facts.skipped.isEmpty {
            lines.append("- 名字带花括号、没能写进初稿的：\(draft.facts.skipped.joined(separator: "、"))")
        }
        if let specPath {
            lines.append("- .hubagents 的语法和原则见：\(specPath)")
        }
        lines.append("")
        for file in draft.orderedFiles {
            lines.append("初稿 .hubagents/\(file.name)：")
            lines.append("```yaml")
            lines.append(file.text.trimmingCharacters(in: .newlines))
            lines.append("```")
        }
        lines.append("")
        lines.append("请这样完善（先给出改动方案让我确认，再动手）：")
        lines.append("1. 先读项目自己的约定：CLAUDE.md、AGENTS.md、docs/ 下的架构或规范文档。只把项目里**已经写明**的约定变成槽位、命名规则、体量上限，并在 title / hint 里注明出处；项目没写的不要编。")
        lines.append("2. 不要为了 0 违规把所有东西都声明成合法。现状里和项目约定冲突的，保留为违规，列出来交给我决定。")
        lines.append("3. 上面「被 git 忽略、初稿没有声明的」逐个说明来源：确实只在本地的写进 ignore.localOnly；是程序写错位置的（比如日志目录），指出哪个程序、哪份配置写的，从源头修，只加 .gitignore 不算修。")
        lines.append("4. 改完在项目根运行 `\(hubagents) check` 和 `\(hubagents) map` 确认结果，把违规和提醒的变化告诉我。")
        lines.append("5. 不要自动提交，改动交给我评审。")
        return lines.joined(separator: "\n")
    }

    /// 把检查出的违规交给项目 AI 修。只有事实（规则、位置、检查器原话、项目写的提示），怎么修由它按项目约定定。
    /// - Parameter violations: 要修的那几条（整份报告，或某一条规则下的）。
    public static func fixPrompt(project: String, projectPath: String, violations: [GuardViolation],
                                 hubagents: String, specPath: String?) -> String {
        var lines: [String] = []
        let errors = violations.filter(\.isError).count
        let warnings = violations.count - errors
        lines.append("项目 \(project)（\(projectPath)）的 Hub 规范检查报了 \(errors) 条违规、\(warnings) 条提醒，请处理。")
        lines.append("")
        lines.append("检查结果（规则来自项目自己的 .hubagents/，下面是检查器原话）：")
        var order: [String] = []
        var byRule: [String: [GuardViolation]] = [:]
        for v in violations {
            if byRule[v.rule] == nil { order.append(v.rule) }
            byRule[v.rule, default: []].append(v)
        }
        for rule in order {
            lines.append("")
            lines.append("\(rule)：")
            for v in byRule[rule] ?? [] {
                lines.append("- [\(v.isError ? "违规" : "提醒")] \(v.file ?? "—")：\(v.message)")
                if let hint = v.hint, !hint.isEmpty { lines.append("  项目写的提示：\(hint)") }
            }
        }
        if let specPath {
            lines.append("")
            lines.append(".hubagents 的语法和原则见：\(specPath)")
        }
        lines.append("")
        lines.append("请这样处理（先给方案让我确认，再动手）：")
        lines.append("1. 逐条判断：是代码放错了位置、名字不合规范（该改代码），还是规则本身没覆盖到合理的情况（该改 .hubagents/）。依据是项目自己的约定（CLAUDE.md、AGENTS.md、docs/、已有同类文件的写法），不要为了消掉违规去放宽规则。")
        lines.append("2. 改代码时：移动或改名后，同步更新所有引用。")
        lines.append("3. 改规则时：说明为什么现在的规则不对，改动写进 .hubagents/ 并在 title / hint 里写清出处。")
        lines.append("4. 改完在项目根运行 `\(hubagents) check` 确认这些条目消失，并告诉我结果。")
        lines.append("5. 不要自动提交，改动交给我评审。")
        return lines.joined(separator: "\n")
    }

    /// 已接入的项目要改规则：给项目 AI 的事实（声明文件在哪、当前结论），要改什么由人补。
    public static func editPrompt(project: String, projectPath: String, files: [String],
                                  report: GuardReport?, hubagents: String, specPath: String?) -> String {
        var lines: [String] = []
        lines.append("项目 \(project)（\(projectPath)）的 Hub 规范检查规则要调整。")
        lines.append("")
        lines.append("事实：")
        lines.append("- 规则文件：\(files.map { ".hubagents/\($0)" }.joined(separator: "、"))")
        if let report {
            lines.append("- 当前检查结论：\(report.summary.errors) 条违规、\(report.summary.warnings) 条提醒")
            var counts: [String: Int] = [:]
            for v in report.violations { counts[v.rule, default: 0] += 1 }
            if !counts.isEmpty {
                lines.append("- 按规则：\(counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "、"))")
            }
        }
        if let specPath {
            lines.append("- .hubagents 的语法和原则见：\(specPath)")
        }
        lines.append("")
        lines.append("我想改的是：（在这里写）")
        lines.append("")
        lines.append("要求：规则只来自项目已写明的约定，title / hint 注明出处；改完在项目根运行 `\(hubagents) check` 和 `\(hubagents) map` 确认，告诉我违规和提醒怎么变了；不要自动提交。")
        return lines.joined(separator: "\n")
    }
}
