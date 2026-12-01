import Foundation

// 规范检查（guard 协议 v1）的数据模型。
//
// 协议全文在被接入项目的仓库里（artux-v2：docs/architecture/07-guard-protocol.md）。
// **Hub 不重写任何规则**，只做三件事：调用 report 命令、展示结果、报警。
// 所以这里只有解码和几条纯判定，没有一条规则本身。
//
// 解码一律宽松：协议约定「加字段不算不兼容，消费方要忽略不认识的字段」，
// Codable 默认就忽略多余字段；可能缺的字段全部做成可选，缺了不至于整份报告作废。

/// 接入的判定和检查命令。
///
/// **接入 = 项目根有 `.hubagents/structure.yaml`**，规则写在那里、跟着项目的 git 走。
/// 旧的 `.claude/guard.json` 单独存在不算接入（它的规则在项目自己的脚本里，Hub 看不到声明）；
/// 已接入的项目里有它时，只用来指定检查命令（迁移并行期）。
public struct GuardManifest: Codable, Equatable, Sendable {
    public let `protocol`: Int
    /// 在项目根执行的报告命令。
    public let report: String
    public let explain: String?
    /// 拦截事件流，相对项目根。
    public let events: String?

    public static let relativePath = ".claude/guard.json"

    public static let declarationPath = ".hubagents/structure.yaml"

    /// 有没有接入：只看 `.hubagents/structure.yaml`。
    public static func isDeclared(projectPath: String) -> Bool {
        FileManager.default.fileExists(atPath: (projectPath as NSString).appendingPathComponent(declarationPath))
    }

    /// 只有旧的 guard.json、没有 `.hubagents/`：未接入，界面上提一句免得人以为漏扫了。
    public static func hasLegacyOnly(projectPath: String) -> Bool {
        !isDeclared(projectPath: projectPath)
            && FileManager.default.fileExists(atPath: (projectPath as NSString).appendingPathComponent(relativePath))
    }

    public init(protocol: Int, report: String, explain: String? = nil, events: String? = nil) {
        self.protocol = `protocol`
        self.report = report
        self.explain = explain
        self.events = events
    }

    /// 读项目根下的声明。文件不存在 = nil（未接入，不是错误）；
    /// 文件在但解析不了单独抛出来，界面要把它显示成「检查出错」而不是「未接入」——
    /// 写坏了声明的项目，和压根没接入的项目，要分开看。
    /// - Parameter hubagents: 通用检查器的命令（不含参数）。项目没有 guard.json、但有 `.hubagents/`
    ///   时，用它合成一份声明。传 nil = 不认 `.hubagents/`。
    ///
    /// **guard.json 优先**：两者都有时（迁移并行期）只用 guard.json —— 同一个问题会被新旧两套
    /// 各报一次（LAYOUT 和 HA-LAYOUT），并行比对放在 CI 里做，不同时接进 Hub。
    public static func load(projectPath: String, hubagents: String? = nil) throws -> GuardManifest? {
        let root = URL(fileURLWithPath: projectPath)
        guard isDeclared(projectPath: projectPath) else { return nil }
        let url = root.appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(GuardManifest.self, from: data)
        }
        guard let hubagents else { return nil }
        // 项目自己装了固定版本就用项目的，否则用 Hub 带的那一份。
        let local = root.appendingPathComponent("node_modules/.bin/hubagents")
        let command = FileManager.default.isExecutableFile(atPath: local.path) ? "node_modules/.bin/hubagents" : hubagents
        return GuardManifest(protocol: 1, report: "\(command) check", explain: "\(command) explain",
                             events: "runtime/hubagents/events.jsonl")
    }
}

/// 一条违规或提醒。报告和事件流共用这个结构。
public struct GuardViolation: Codable, Hashable, Sendable {
    public let rule: String
    /// `error` 或 `warn`。
    public let severity: String
    /// 仓库相对路径；预算类违规时是目录。
    public let file: String?
    public let message: String
    public let hint: String?

    public var isError: Bool { severity != "warn" }

    public init(rule: String, severity: String, file: String?, message: String, hint: String?) {
        self.rule = rule
        self.severity = severity
        self.file = file
        self.message = message
        self.hint = hint
    }
}

public struct GuardRule: Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let errors: Int
    public let warnings: Int
}

/// 体量用量的三档。
public enum GuardLevel: Int, Comparable, Sendable {
    case normal = 0
    case warn = 1
    case over = 2

    public static func < (a: GuardLevel, b: GuardLevel) -> Bool { a.rawValue < b.rawValue }
}

public struct GuardBudget: Codable, Hashable, Sendable {
    /// `dir-files` / `module-lines` / `index-exports` / `file-lines`。
    public let kind: String
    public let target: String
    public let value: Double
    public let limit: Double
    /// 存在时：超过它是提醒、超过 limit 是违规。
    public let warnAt: Double?

    public init(kind: String, target: String, value: Double, limit: Double, warnAt: Double? = nil) {
        self.kind = kind
        self.target = target
        self.value = value
        self.limit = limit
        self.warnAt = warnAt
    }

    public var ratio: Double { limit > 0 ? value / limit : 0 }

    /// 一句话说清「这个数意味着什么」：现在多少、项目定的上限、离违规还差多少。
    ///
    /// 光给 `tools/guard 11/15` 没人看得懂 —— 维护者原话是「开发本身都看不懂这个价值」。
    ///
    /// **只换算，不评价。** 早先这里还附了一句 Hub 自己写的「该怎么办」（比如「导出变多说明
    /// 该拆模块了」），按种类一刀切。维护者指出那不是项目的意思：artux-v2 的 contract 包
    /// 本来就是全仓唯一的契约出口，导出多是设计如此，Hub 却在劝它拆。规则和解释都该来自项目，
    /// 所以评估交回项目里的 AI —— 见 `aiPrompt(project:)`。
    public var headline: String {
        let v = Int(value), l = Int(limit)
        let left = l - v
        let distance = value > limit ? "已超出 \(-left)，算违规" : left == 0 ? "已到上限，再加 1 就违规" : "再加 \(left) 就违规"
        switch kind {
        case "dir-files": return "这个目录已有 \(v) 个文件（上限 \(l)），\(distance)"
        case "index-exports": return "这个模块对外导出了 \(v) 项（上限 \(l)），\(distance)"
        case "module-lines": return "这个模块源码共 \(v) 行（上限 \(l)），\(distance)"
        case "file-lines":
            let warn = warnAt.map { "，提醒线 \(Int($0))" } ?? ""
            return "这个文件有 \(v) 行（上限 \(l)\(warn)），\(distance)"
        default: return "\(kind)：\(v) / \(l)，\(distance)"
        }
    }

    /// 复制回项目、交给项目里的 AI 评估用的一段话。
    ///
    /// 只给事实（哪里、多少、上限是项目定的），不给结论 —— 判断「设计如此该豁免」还是
    /// 「该收窄或拆分」要看这个项目的架构约定，那只有项目里的 AI 读得到。
    public func aiPrompt(project: String?) -> String {
        let name = project.map { "\($0) 的" } ?? ""
        return """
        \(name)规范检查提示：`\(target)` \(headline)。
        这个上限是本项目规则引擎里定的（kind = \(kind)），不是外部标准。

        请结合本项目的架构约定（AGENTS.md / docs/architecture）评估，先给结论和理由，不要直接改代码：
        1. 这是设计如此吗？如果是，说明理由，并建议在规则里为它登记豁免、写明原因。
        2. 如果不是，指出哪些内容不该在这里，建议怎么收窄或拆分，以及是否已有可复用的现成实现。
        """
    }

    /// 着色档位。协议的建议：低于 0.8 正常，0.8 到 1 提醒，超过 1 违规。
    ///
    /// 刚好等于上限算提醒不算违规（「超过」才违规）——目录上限 15 时放 15 个文件
    /// 引擎不报，这里也不能显示成红的。
    public var level: GuardLevel {
        if value > limit { return .over }
        if let warnAt { return value > warnAt ? .warn : .normal }
        return ratio >= 0.8 ? .warn : .normal
    }
}

/// 模块目录里的一项。
public struct GuardModule: Codable, Hashable, Sendable {
    public let path: String
    /// `module` / `package` / `app`。
    public let kind: String
    /// `kernel` / `domain` / `package` / `app`。
    public let layer: String
    public let files: Int
    public let lines: Int
    public let errors: Int
    public let warnings: Int
}

public struct GuardSummary: Codable, Hashable, Sendable {
    public let errors: Int
    public let warnings: Int
    public let files: Int
}

/// `report` 命令的标准输出。
public struct GuardReport: Codable, Sendable {
    public let `protocol`: Int
    public let project: String?
    public let generatedAt: String?
    public let summary: GuardSummary
    public let violations: [GuardViolation]
    public let rules: [GuardRule]
    public let budgets: [GuardBudget]
    public let tree: [GuardModule]
    public let protected: [String]
    /// 磁盘上实际存在的目录（含未提交、被忽略的）。协议 v1 的新增字段，旧引擎没有。
    /// 没有时 Hub 用 git 自己读事实补上（`GuardFacts`），见 `realTree(facts:)`。
    public let directories: [GuardDirectory]

    enum CodingKeys: String, CodingKey {
        case `protocol`, project, generatedAt, summary, violations, rules, budgets, tree, protected, directories
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.protocol = try c.decode(Int.self, forKey: .protocol)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        generatedAt = try c.decodeIfPresent(String.self, forKey: .generatedAt)
        summary = try c.decode(GuardSummary.self, forKey: .summary)
        violations = try c.decodeIfPresent([GuardViolation].self, forKey: .violations) ?? []
        rules = try c.decodeIfPresent([GuardRule].self, forKey: .rules) ?? []
        budgets = try c.decodeIfPresent([GuardBudget].self, forKey: .budgets) ?? []
        tree = try c.decodeIfPresent([GuardModule].self, forKey: .tree) ?? []
        protected = try c.decodeIfPresent([String].self, forKey: .protected) ?? []
        directories = try c.decodeIfPresent([GuardDirectory].self, forKey: .directories) ?? []
    }

    /// 离上限最近的排前面。协议说引擎已经排好了，这里再排一次不依赖它。
    public var budgetsByPressure: [GuardBudget] {
        budgets.sorted { $0.ratio > $1.ratio }
    }

    /// 已达提醒档（含违规档）的预算。
    public var pressuredBudgets: [GuardBudget] {
        budgets.filter { $0.level >= .warn }
    }

    /// 违规按规则分组，组的顺序跟 `rules` 里的顺序走，规则表里没有的排最后。
    public var violationsByRule: [(rule: String, title: String?, items: [GuardViolation])] {
        let order = Dictionary(
            rules.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a }
        )
        let titles = Dictionary(rules.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        let grouped = Dictionary(grouping: violations, by: \.rule)
        return grouped.keys
            .sorted { (order[$0] ?? .max, $0) < (order[$1] ?? .max, $1) }
            .map { ($0, titles[$0], grouped[$0] ?? []) }
    }

    /// 一个模块的体量档位：归它管的预算里最紧的那个。
    /// 模块自己带了违规计数的，直接算违规 —— 那是引擎的结论，比比值更权威。
    ///
    /// 「归它管」= 包含这条预算路径的**最深**那个模块是它。tree 里 `apps/api`
    /// 和 `apps/api/src/domains/browser` 同时在，browser 超限不能把整个 api 也染红 ——
    /// 那样一个子目录出事，所有上层格子跟着全红，人就找不到真正出事的那格了。
    public func level(of module: GuardModule) -> GuardLevel {
        if module.errors > 0 { return .over }
        let worst = budgets
            .filter { owner(of: $0.target) == module.path }
            .map(\.level)
            .max() ?? .normal
        if module.warnings > 0 { return max(worst, .warn) }
        return worst
    }

    /// 把扁平的 `tree` 还原成目录层级，给「目录链路图」用。
    ///
    /// 平铺的格子看不出谁在谁下面 —— artux-v2 里 `apps/api/src/domains/channels`
    /// 和 `packages/channels` 在格子里是两个一模一样的「channels」。
    public var directoryTree: [GuardTreeNode] {
        let modules = Dictionary(tree.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // 先按路径段建出完整的前缀树。
        final class Builder {
            var children: [String: Builder] = [:]
            var order: [String] = []
            func child(_ name: String) -> Builder {
                if let existing = children[name] { return existing }
                let made = Builder()
                children[name] = made
                order.append(name)
                return made
            }
        }
        let root = Builder()
        for module in tree {
            var node = root
            for segment in module.path.split(separator: "/") { node = node.child(String(segment)) }
        }
        func convert(_ name: String, _ builder: Builder, parent: String) -> GuardTreeNode {
            var label = name
            var path = parent.isEmpty ? name : parent + "/" + name
            var current = builder
            // 压缩单链：不是模块、又只有一个孩子的中间目录（如 `src`）并进下一段，
            // 显示成 `src/domains` 一行，而不是多一层只有一个箭头的空壳。
            while modules[path] == nil, current.order.count == 1, let only = current.order.first,
                  let next = current.children[only] {
                label += "/" + only
                path += "/" + only
                current = next
            }
            let kids = current.order.compactMap { key in
                current.children[key].map { convert(key, $0, parent: path) }
            }
            let module = modules[path]
            let ownLevel = module.map { level(of: $0) } ?? .normal
            return GuardTreeNode(
                name: label, path: path, module: module, ownLevel: ownLevel,
                level: ([ownLevel] + kids.map(\.level)).max() ?? .normal,
                errors: (module?.errors ?? 0) + kids.reduce(0) { $0 + $1.errors },
                warnings: (module?.warnings ?? 0) + kids.reduce(0) { $0 + $1.warnings },
                children: kids
            )
        }
        return root.order.compactMap { key in root.children[key].map { convert(key, $0, parent: "") } }
    }

    /// 真实目录树。优先用检查器给的 `directories`；没有就用 Hub 从 git 读到的事实。
    /// 违规按文件路径叠到各级目录上（检查器自己算过的就用它的数）。
    public func realTree(facts: [GuardDirectory]) -> [GuardRealNode] {
        let dirs = directories.isEmpty ? facts : directories
        guard !dirs.isEmpty else { return [] }
        let byPath = Dictionary(dirs.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let modules = Dictionary(tree.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // 所有出现过的目录路径（含祖先），建成前缀树。
        var all = Set<String>()
        for d in dirs {
            let parts = d.path.split(separator: "/").map(String.init)
            for i in 1...max(parts.count, 1) where !parts.isEmpty { all.insert(parts.prefix(i).joined(separator: "/")) }
        }
        let fromReport = !directories.isEmpty
        func countViolations(under path: String) -> (Int, Int) {
            let prefix = path + "/"
            let hits = violations.filter { ($0.file ?? "") == path || ($0.file ?? "").hasPrefix(prefix) }
            return (hits.filter(\.isError).count, hits.filter { !$0.isError }.count)
        }
        // 先按父目录分组：逐个节点去全集里筛孩子是平方级的，几千个目录时界面会卡。
        var childrenOf: [String: [String]] = [:]
        for path in all {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            childrenOf[parent, default: []].append(path)
        }
        func build(_ parent: String) -> [GuardRealNode] {
            let kids = (childrenOf[parent] ?? []).sorted()
            return kids.map { path in
                let children = build(path)
                let info = byPath[path]
                let (e, w): (Int, Int) = fromReport && info != nil
                    ? (info!.errors, info!.warnings) : countViolations(under: path)
                let ownStray = (info?.status == "stray" || info?.status == "ignored-undeclared") ? 1 : 0
                return GuardRealNode(
                    name: String(path.split(separator: "/").last ?? ""),
                    path: path, info: info, module: modules[path],
                    errors: e, warnings: w,
                    untracked: (info?.pending ?? 0) + children.reduce(0) { $0 + $1.untracked },
                    strays: ownStray + children.reduce(0) { $0 + $1.strays },
                    children: children
                )
            }
        }
        return build("")
    }

    /// 包含这个路径的最深模块。
    func owner(of target: String) -> String? {
        tree.map(\.path)
            .filter { target == $0 || target.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
    }

    public static func decode(_ data: Data) throws -> GuardReport {
        try JSONDecoder().decode(GuardReport.self, from: data)
    }
}

/// 一个真实存在的目录，以及关于它的事实。
///
/// `status` 是检查器的结论（项目声明说了算）：
/// - `ok`：在声明之内；`stray`：声明里没有这个位置（AI 随手建的目录多半是这个）；
/// - `ignored`：被 .gitignore 忽略、项目声明过（构建产物、运行时目录……）；
/// - `ignored-undeclared`：被 .gitignore 藏着、项目没声明过；
/// - `nil`：没有检查器的结论，只有 Hub 从 git 读到的事实。
public struct GuardDirectory: Codable, Hashable, Sendable {
    public let path: String
    public let status: String?
    public let files: Int
    public let untracked: Int
    /// 已跟踪、但有未提交改动的文件数。「留下没提交的东西」包括改了没提交的。
    public let modified: Int
    public let errors: Int
    public let warnings: Int
    public let slot: String?
    /// 被忽略但没声明的条目有多大（字节）。只统计，不读内容。
    public let bytes: Int?

    enum CodingKeys: String, CodingKey { case path, status, files, untracked, modified, errors, warnings, slot, bytes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        files = try c.decodeIfPresent(Int.self, forKey: .files) ?? 0
        untracked = try c.decodeIfPresent(Int.self, forKey: .untracked) ?? 0
        modified = try c.decodeIfPresent(Int.self, forKey: .modified) ?? 0
        errors = try c.decodeIfPresent(Int.self, forKey: .errors) ?? 0
        warnings = try c.decodeIfPresent(Int.self, forKey: .warnings) ?? 0
        slot = try c.decodeIfPresent(String.self, forKey: .slot)
        bytes = try c.decodeIfPresent(Int.self, forKey: .bytes)
    }

    /// 未提交的总数：新文件 + 改了没提交的。
    public var pending: Int { untracked + modified }

    public init(path: String, status: String?, files: Int, untracked: Int, modified: Int = 0, errors: Int = 0, warnings: Int = 0, slot: String? = nil, bytes: Int? = nil) {
        self.path = path
        self.status = status
        self.files = files
        self.untracked = untracked
        self.modified = modified
        self.errors = errors
        self.warnings = warnings
        self.slot = slot
        self.bytes = bytes
    }

    public var isIgnored: Bool { status?.hasPrefix("ignored") ?? false }
}

/// 真实目录树的一个节点：磁盘上有什么画什么，再叠上检查结论。
public struct GuardRealNode: Hashable, Sendable {
    public let name: String
    public let path: String
    public let info: GuardDirectory?
    public let module: GuardModule?
    /// 子树合计。`untracked` 是未提交总数（新文件 + 改了没提交的）。
    public let errors: Int
    public let warnings: Int
    public let untracked: Int
    /// 子树里有没有未登记 / 未声明的忽略目录。
    public let strays: Int
    public let children: [GuardRealNode]

    /// 这个节点或它下面有没有需要人看的东西。目录树默认只展开这些路径。
    public var needsAttention: Bool { errors + warnings + untracked + strays > 0 }
}

/// 目录链路图里的一个节点：一个模块，或者一层把模块串起来的目录。
public struct GuardTreeNode: Hashable, Sendable {
    /// 显示名。被压缩的单链会是 `src/domains` 这种多段。
    public let name: String
    public let path: String
    /// nil = 纯目录，不是 tree 里登记的模块。
    public let module: GuardModule?
    /// 只算自己的档位。模块格子的颜色用它 —— `apps/api` 自己没事，不能因为
    /// 下面的 browser 超限就把 api 这个点也画红（同 `GuardReport.level(of:)` 的理由）。
    public let ownLevel: GuardLevel
    /// 自己和所有下级里最紧的档位 —— 子目录出事，路径上每一层都要看得出来。
    public let level: GuardLevel
    /// 自己和所有下级的违规 / 提醒合计。
    public let errors: Int
    public let warnings: Int
    public let children: [GuardTreeNode]
}

/// 事件流里的一行：某个关口拦下了东西。
public struct GuardEvent: Codable, Hashable, Sendable {
    /// UUID。老的事件可能没有，见 `dedupKey`。
    public let id: String?
    public let `protocol`: Int?
    public let at: String
    /// `write` / `stop` / `bash` / `commit`。
    public let gate: String
    /// `blocked` / `asked`。
    public let action: String
    public let file: String?
    public let command: String?
    public let session: String?
    public let violations: [GuardViolation]

    enum CodingKeys: String, CodingKey {
        case id, `protocol`, at, gate, action, file, command, session, violations
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        self.protocol = try c.decodeIfPresent(Int.self, forKey: .protocol)
        at = try c.decode(String.self, forKey: .at)
        gate = try c.decode(String.self, forKey: .gate)
        action = try c.decode(String.self, forKey: .action)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        violations = try c.decodeIfPresent([GuardViolation].self, forKey: .violations) ?? []
    }

    public var isBlocked: Bool { action == "blocked" }

    /// 去重用的键。有 id 用 id；没有就用整行内容 —— 同一时刻同一关口同一文件
    /// 的两次拦截在事实上就是同一件事，合并掉没有损失。
    public func dedupKey(line: String) -> String { id ?? line }

    public var gateLabel: String {
        switch gate {
        case "write": return "写入"
        case "stop": return "收工"
        case "bash": return "命令行"
        case "commit": return "提交"
        default: return gate
        }
    }

    /// 被拦的对象，给通知和列表一行看懂用。
    public var subject: String {
        if let file { return file }
        if let command { return command }
        return violations.compactMap(\.file).first ?? "—"
    }

    /// 解析 JSON Lines。坏行跳过 —— 一行写坏不能让整个事件流失明。
    public static func parse(lines text: String) -> [(event: GuardEvent, key: String)] {
        let decoder = JSONDecoder()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { raw in
            let line = String(raw)
            guard let event = try? decoder.decode(GuardEvent.self, from: Data(line.utf8)) else {
                return nil
            }
            return (event, event.dedupKey(line: line))
        }
    }
}

/// 一次检查的结论。
///
/// **「有违规」和「检查出错」必须是两种状态。** 前者是引擎给了答案、答案是否定的；
/// 后者是没有答案。塌缩成同一个红灯的话，引擎坏掉会被当成代码有问题，
/// 而真正的违规又会被当成引擎在闹 —— 两头都失去信任。
public enum GuardOutcome: Sendable {
    case report(GuardReport)
    case failed(String)

    public static let supportedProtocol = 1

    /// 按协议解读一次 report 命令的执行结果。
    ///
    /// - 退出码 0 / 1：解析 stdout。解析不了也算出错 —— 协议明确要求这条兜底
    ///   （引擎早期语法错误时就是以 1 退出、stdout 为空的）。
    /// - 其他退出码、没跑起来、超时：出错，带上 stderr 末尾给人看。
    public static func interpret(
        status: Int32, stdout: String, stderr: String,
        launched: Bool = true, timedOut: Bool = false
    ) -> GuardOutcome {
        if !launched { return .failed("命令没跑起来：\(tail(stderr))") }
        if timedOut { return .failed("检查超时，已终止") }
        guard status == 0 || status == 1 else {
            let detail = tail(stderr)
            return .failed(detail.isEmpty ? "引擎以退出码 \(status) 结束" : detail)
        }
        let report: GuardReport
        do {
            report = try GuardReport.decode(Data(stdout.utf8))
        } catch {
            let detail = tail(stderr)
            return .failed("报告解析不了（退出码 \(status)）" + (detail.isEmpty ? "" : "：\(detail)"))
        }
        guard report.protocol == supportedProtocol else {
            return .failed("报告协议版本 \(report.protocol)，Hub 只认 \(supportedProtocol)")
        }
        return .report(report)
    }

    /// stderr 的最后几行。堆栈很长，界面上只要开头那句和最后几行。
    static func tail(_ text: String, lines: Int = 8) -> String {
        let all = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard all.count > lines else { return all.joined(separator: "\n") }
        // 引擎约定第一行是「规则引擎自身出错：…」，那句最有用，保留。
        return ([all[0], "…"] + all.suffix(lines - 1)).joined(separator: "\n")
    }
}

/// 两次检查之间该不该报警。纯函数，状态由调用方保存。
public enum GuardAlert: Equatable, Sendable {
    /// 从零违规变成有违规。
    case violationsAppeared(errors: Int)
    /// 从有违规回到零违规。
    case recovered
    /// 检查出错（上一次不是出错）。
    case failed(String)
    /// 有预算新进入提醒档。
    case budgetPressure([String])
    /// 新冒出来的错位目录（未登记 / 被忽略但未声明），只含最上层的。
    /// 不论违规数原来是不是零都报：已有违规的项目再多一个，同样是新情况。
    /// 程序运行时写错位置的东西钩子拦不住，第一时间知道是唯一的补救。
    case misplacedAppeared([String])

    /// - Parameter previous: 上一次的结论。nil = 这是 app 启动后第一次检查，
    ///   **不报警**：每次启动都把老问题重喊一遍只会让人把通知关掉。
    ///   状态灯照样是红的，人打开页面就能看见。
    public static func between(_ previous: GuardOutcome?, _ current: GuardOutcome) -> [GuardAlert] {
        guard let previous else { return [] }
        switch (previous, current) {
        case (.failed, .failed):
            return []
        case (_, .failed(let reason)):
            return [.failed(reason)]
        case (.failed, .report(let now)):
            // 引擎修好了：有违规就照实报；没违规就是恢复 —— 「检查出错」的报警必须跟着清掉。
            // 早先这里返回空，结果状态回到正常、报警条却还挂着「检查出错」（联调第 9 项）。
            return now.summary.errors > 0 ? [.violationsAppeared(errors: now.summary.errors)] : [.recovered]
        case (.report(let before), .report(let now)):
            var alerts: [GuardAlert] = []
            if before.summary.errors == 0, now.summary.errors > 0 {
                alerts.append(.violationsAppeared(errors: now.summary.errors))
            } else if before.summary.errors > 0, now.summary.errors == 0 {
                alerts.append(.recovered)
            }
            let old = Set(before.pressuredBudgets.map { "\($0.kind) \($0.target)" })
            // 只报提醒档：进了违规档的已经算在 violationsAppeared 里了。
            let fresh = now.budgets
                .filter { $0.level == .warn && !old.contains("\($0.kind) \($0.target)") }
                .map(\.target)
            if !fresh.isEmpty { alerts.append(.budgetPressure(fresh)) }
            // 上一份报告没有 directories（旧引擎）时没有比较基准：全部当「新」会把老问题重喊一遍。
            if !before.directories.isEmpty {
                let known = Set(GuardMisplacedGroup.roots(before.directories).map(\.path))
                let appeared = GuardMisplacedGroup.roots(now.directories).map(\.path).filter { !known.contains($0) }
                if !appeared.isEmpty { alerts.append(.misplacedAppeared(appeared)) }
            }
            return alerts
        }
    }
}

// MARK: - 错位目录（未登记 / 被忽略但未声明）

/// 同一处、同一形状的一批错位目录。
///
/// 程序把日志写错了位置，会每天在同一个父目录下多出一个 `2026-09-04/` 这样的目录：
/// 逐个列 16 行看不出是同一件事。这里按事实折叠 —— 同一个父目录、同一种状态、名字的「形状」
/// （数字换成 `#`）相同 —— 不推断它们是什么（日期、日志都是推断，留给项目的 AI）。
public struct GuardMisplacedGroup: Hashable, Sendable {
    /// 父目录，"" = 仓库根。
    public let parent: String
    /// 引擎给的状态：`stray` 或 `ignored-undeclared`。
    public let status: String
    /// 名字的形状，数字换成 `#`：`2026-09-04` → `####-##-##`。
    public let shape: String
    /// 成员目录，按路径排好序。
    public let members: [GuardDirectory]

    /// 至少这么多个才折叠。两个同形目录一眼就看得清，不值得折叠。
    public static let foldThreshold = 3
    public static let statuses: Set<String> = ["stray", "ignored-undeclared"]

    public var isFolded: Bool { members.count >= Self.foldThreshold }
    public var id: String { "\(status)|\(parent)|\(shape)|\(members.first?.path ?? "")" }
    public var paths: [String] { members.map(\.path) }
    public var files: Int { members.reduce(0) { $0 + $1.files } }
    /// 只有被忽略的条目带字节数；一个都没有时是 nil。
    public var bytes: Int? {
        let known = members.compactMap(\.bytes)
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    public static func shape(of name: String) -> String {
        String(name.map { $0.isNumber ? "#" : $0 })
    }

    /// 只取最上层的错位目录：`scratch/` 已经错位，它下面的 `scratch/a/` 不再单算。
    public static func roots(_ directories: [GuardDirectory]) -> [GuardDirectory] {
        let misplaced = directories.filter { statuses.contains($0.status ?? "") }
        let paths = Set(misplaced.map(\.path))
        return misplaced.filter { dir in
            var parts = dir.path.split(separator: "/").dropLast()
            while !parts.isEmpty {
                if paths.contains(parts.joined(separator: "/")) { return false }
                parts = parts.dropLast()
            }
            return true
        }
    }

    /// 全部错位目录分组：够数的折叠成一组，不够数的每个单独一组。顺序按第一个成员的路径。
    public static func collect(_ directories: [GuardDirectory]) -> [GuardMisplacedGroup] {
        var buckets: [String: [GuardDirectory]] = [:]
        var keys: [String: (String, String, String)] = [:]
        for dir in roots(directories) {
            let parent = dir.path.split(separator: "/").dropLast().joined(separator: "/")
            let name = String(dir.path.split(separator: "/").last ?? "")
            let s = shape(of: name)
            let key = "\(dir.status ?? "")|\(parent)|\(s)"
            buckets[key, default: []].append(dir)
            keys[key] = (parent, dir.status ?? "", s)
        }
        var out: [GuardMisplacedGroup] = []
        for (key, dirs) in buckets {
            let (parent, status, s) = keys[key]!
            let sorted = dirs.sorted { $0.path < $1.path }
            if sorted.count >= foldThreshold {
                out.append(GuardMisplacedGroup(parent: parent, status: status, shape: s, members: sorted))
            } else {
                out += sorted.map { GuardMisplacedGroup(parent: parent, status: status, shape: s, members: [$0]) }
            }
        }
        return out.sorted { ($0.members.first?.path ?? "") < ($1.members.first?.path ?? "") }
    }

    private static func name(_ path: String) -> String {
        String(path.split(separator: "/").last ?? Substring(path))
    }

    /// 一句话事实：「server/ 下 16 个同形目录（####-##-##，2026-03-18 … 2026-11-17），共 532 KB」。
    public var summary: String {
        let size = bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        guard isFolded, let first = members.first, let last = members.last else {
            let path = members.first?.path ?? ""
            let facts = [files > 0 ? "\(files) 个文件" : nil, size].compactMap { $0 }
            return facts.isEmpty ? "\(path)/" : "\(path)/（\(facts.joined(separator: "，"))）"
        }
        let place = parent.isEmpty ? "仓库根下" : "\(parent)/ 下"
        return "\(place) \(members.count) 个同形目录（\(shape)，\(Self.name(first.path)) … \(Self.name(last.path))）"
            + (size.map { "，共 \($0)" } ?? "")
    }

    public var statusLabel: String {
        status == "stray" ? "未登记目录" : "被 .gitignore 忽略、项目未声明"
    }

    /// 复制回项目、交给项目里的 AI 查根因用的一段话。
    ///
    /// 只放事实：在哪、多少、形状、大小、里面出现过的文件名、项目已声明的忽略位置、检查器转述的项目原话。
    /// 不说「这是日志」「是某个程序写错了」—— 那是要项目的 AI 去查证的结论。
    public func aiPrompt(project: String?, report: GuardReport, fileNames: [String]) -> String {
        let who = project.map { "\($0) 的" } ?? ""
        var lines: [String] = ["\(who)规范检查发现：\(summary)。", "状态：\(statusLabel)（规则引擎给出的结论）。"]
        if isFolded {
            lines.append("目录清单：" + paths.joined(separator: "、"))
        }
        if !fileNames.isEmpty {
            lines.append("里面出现过的文件名（只列名字，没读内容）：" + fileNames.joined(separator: "、"))
        }
        let declared = report.directories
            .filter { $0.status == "ignored" }
            .map { $0.path + "/" }
        if !declared.isEmpty {
            lines.append("项目已声明的忽略位置（运行时 / 构建 / 本地文件）：" + declared.joined(separator: "、"))
        }
        let own = Set(paths)
        let quoted = report.violations
            .filter { own.contains($0.file ?? "") }
            .compactMap { v in v.hint.flatMap { $0.isEmpty ? nil : "\(v.rule)：\($0)" } }
        if let hint = quoted.first {
            lines.append("项目在 .hubagents 里写的说明（原话）：\(hint)")
        }
        lines.append("")
        lines.append("请结合本项目的代码和配置查明，先给结论和依据，不要直接改代码：")
        lines.append("1. 这些是哪个程序、哪份配置写出来的？")
        lines.append("2. 它们应该在哪里？")
        lines.append("3. 从源头怎么修（只加进 .gitignore 不算修）？如果它们本来就该在这里，建议在 .hubagents 里怎么声明。")
        return lines.joined(separator: "\n")
    }

    /// 成员目录里出现过的文件名：去重、排序，最多 `limit` 个。只读目录项，不读内容；
    /// 最多看 `scanCap` 个条目，大目录不会卡住界面。
    public func sampleFileNames(projectPath: String, limit: Int = 20, scanCap: Int = 2000) -> [String] {
        var names = Set<String>()
        var seen = 0
        let fm = FileManager.default
        for path in paths {
            let url = URL(fileURLWithPath: projectPath).appendingPathComponent(path)
            guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in walker {
                seen += 1
                if seen > scanCap { break }
                if (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    names.insert(file.lastPathComponent)
                }
            }
            if seen > scanCap { break }
        }
        return Array(names.sorted().prefix(limit))
    }
}
