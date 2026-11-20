import Foundation
import HubCore
import HubProbe
import HubProjects
import Observation

/// 规范检查的状态仓库：每个项目一份最近结论，外加报警判定。
///
/// ## 只做三件事：调用、展示、报警
///
/// 规则全在各项目自己的仓库里（`.claude/guard.json` 指过去的那个命令）。
/// 这里不认识任何一条规则，也不替项目改任何文件 —— 协议 v1 的分工就是这样定的，
/// 以后别的项目照同一份协议接入，Hub 一行都不用改。
///
/// ## 什么时候检查
///
/// 打开页面、手动刷新、该项目的会话收工（Stop）。**不定时轮询 report**：
/// 代码只在会话干活时变，收工那一刻查一次就够了；定时跑只是在空转 node。
/// 事件流（拦截记录）是另一回事 —— 拦截发生在回合中间，要即时，所以那个轮询。
@Observable
@MainActor
public final class GuardStore {

    public struct Entry: Identifiable, Sendable {
        public var id: String { path }
        public let name: String
        public let path: String
        /// nil = 未接入。
        public var manifest: GuardManifest?
        /// guard.json 在但读不了。和「未接入」分开显示。
        public var manifestError: String?
        public var outcome: GuardOutcome?
        public var checkedAt: Date?
        public var checking = false
        /// 文件里现存的拦截事件，最新在前。
        public var recentEvents: [GuardEvent] = []
        /// 检查器没给 `directories` 时，Hub 从 git 读到的目录事实（只读、不下结论）。
        public var facts: [GuardDirectory] = []
        /// 还没确认过的检查命令（非 nil = 等人点「允许运行」，期间一次都不执行）。
        public var pendingTrust: String?
        /// 由检查结论引出的报警（出现违规、检查出错、体量接近上限）。
        /// 恢复干净时清掉 —— 状态本身已经回去了，再挂着就是误报。
        public var reportAlarms: [String] = []
        /// 拦截事件引出的报警。**恢复干净时不清**，只有点「知道了」才清：
        /// 一次写入被拦，文件根本没落盘，报告当然是干净的 —— 若跟着「恢复正常」一起清，
        /// 人就永远看不到「刚才有 AI 想往错的地方写」。联调第 6 项就是这么暴露的。
        public var blockAlarms: [String] = []

        /// 还没被人看过的全部报警。
        public var alarms: [String] { reportAlarms + blockAlarms }

        public var isIntegrated: Bool { manifest != nil || manifestError != nil }

        public var report: GuardReport? {
            if case .report(let report) = outcome { return report }
            return nil
        }

        public var failure: String? {
            if let manifestError { return manifestError }
            if case .failed(let reason) = outcome { return reason }
            return nil
        }

        /// 进了提醒档、还没超限的预算数。
        public var pressureCount: Int {
            report?.budgets.filter { $0.level == .warn }.count ?? 0
        }

        public var status: Status {
            if !isIntegrated { return .notIntegrated }
            if pendingTrust != nil { return .untrusted }
            if failure != nil { return .failed }
            guard let report else { return checking ? .checking : .unchecked }
            if report.summary.errors > 0 { return .violations }
            // 状态灯只认引擎的结论。预算进了提醒档但没超限，引擎不算违规也不算提醒，
            // 这里也不把灯变黄 —— 否则干净的仓库会因为一个 23/25 的出口常年亮黄灯，
            // 黄灯就失去意义了。接近上限单独显示（`pressureCount`）。
            if report.summary.warnings > 0 { return .warnings }
            return .clean
        }
    }

    public enum Status: Sendable {
        case notIntegrated, untrusted, unchecked, checking, clean, warnings, violations, failed

        public var label: String {
            switch self {
            case .notIntegrated: return "未接入"
            case .untrusted: return "待确认"
            case .unchecked: return "未检查"
            case .checking: return "检查中"
            case .clean: return "正常"
            case .warnings: return "有提醒"
            case .violations: return "有违规"
            case .failed: return "检查出错"
            }
        }
    }

    /// 通用检查器（hubagents）的命令。原型阶段用 claude-hub 仓库里的那一份；
    /// 可以用环境变量 `HUB_HUBAGENTS` 覆盖。找不到就不认 `.hubagents/` 项目。
    public nonisolated static var hubagentsCommand: String? {
        if let env = ProcessInfo.processInfo.environment["HUB_HUBAGENTS"], !env.isEmpty { return env }
        let dev = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/code/claude-hub/hubagents/bin/hubagents.mjs").path
        return FileManager.default.fileExists(atPath: dev) ? "node '\(dev)'" : nil
    }

    /// 通知的 sessionId 前缀。点击通知时 app 靠它区分「跳会话」和「打开规范检查」。
    public static let notificationPrefix = "guard:"

    public private(set) var entries: [Entry] = []

    /// 外部（点了通知）要求把某个项目摆到眼前。主窗口盯着它切页。
    public var focusRequest: String?

    /// 未接入项目的接入初稿（`hubagents init` 预览），按项目路径缓存。
    public enum DraftState: Sendable {
        case loading
        case ready(GuardDraft)
        case failed(String)
        /// 正在写入；写完项目就进了已接入列表，这条状态随之删掉。
        case writing(GuardDraft)
    }

    public private(set) var drafts: [String: DraftState] = [:]

    /// 规范语法文档（给项目 AI 的提示里引用）。和 hubagents 同一份开发仓库。
    public nonisolated static var specPath: String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/code/claude-hub/docs/hubagents/SPEC.md").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    @ObservationIgnored private let projects: ProjectStore
    @ObservationIgnored private let notifications: HubNotificationCenter?
    /// 一个项目可能有两个事件流：旧引擎（guard.json 指的）和 hubagents 的（迁移并行期两者共存）。
    @ObservationIgnored private var tails: [String: [GuardEventTail]] = [:]
    /// nil = 不要求确认（测试用）。app 里一定传。
    @ObservationIgnored private let trust: GuardTrustStore?
    /// 检查进行中又来了一次触发（比如连着两次收工）：跑完再补一次，不并发跑。
    @ObservationIgnored private var rerun: Set<String> = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// 事件流的轮询间隔。拦截通知要「即时」，两秒内到就够；
    /// 每次只是对已接入的几个项目 stat 一下，文件没变不读。
    private let pollInterval: Duration = .seconds(2)

    public init(projects: ProjectStore, notifications: HubNotificationCenter?, trust: GuardTrustStore? = nil) {
        self.projects = projects
        self.notifications = notifications
        self.trust = trust
    }

    // MARK: - 发现

    /// 按 projects.yaml 重建列表，已有的检查结果保留。
    public func discover() {
        let old = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var seenPaths: Set<String> = []
        var next: [Entry] = []
        for project in projects.projects {
            let path = project.expandedPath
            guard seenPaths.insert(path).inserted else { continue }
            var entry = old[path] ?? Entry(name: project.name, path: path)
            do {
                entry.manifest = try GuardManifest.load(projectPath: path, hubagents: Self.hubagentsCommand)
                entry.manifestError = nil
            } catch {
                entry.manifest = nil
                entry.manifestError = "guard.json 读不了：\(error.localizedDescription)"
            }
            let urls = Self.eventURLs(path: path, manifest: entry.manifest)
            if urls.isEmpty {
                tails[path] = nil
                entry.recentEvents = []
            } else {
                if tails[path]?.map(\.url) != urls {
                    tails[path] = urls.map { url in
                        var tail = GuardEventTail(url: url)
                        _ = tail.poll()   // 已有的是历史，只记账
                        return tail
                    }
                }
                entry.recentEvents = Self.recent(tails[path] ?? [])
            }
            if entry.manifest == nil, entry.manifestError == nil {
                entry.outcome = nil
                entry.checkedAt = nil
                entry.reportAlarms = []
                entry.blockAlarms = []
            }
            next.append(entry)
        }
        // 已接入的排前面，组内保持 projects.yaml 的顺序。
        entries = next.filter(\.isIntegrated) + next.filter { !$0.isIntegrated }
    }

    /// 要盯的事件流：声明里的那个，加上项目有 `.hubagents/` 时 hubagents 的那个（去重）。
    nonisolated static func eventURLs(path: String, manifest: GuardManifest?) -> [URL] {
        let root = URL(fileURLWithPath: path)
        var rels: [String] = []
        if let events = manifest?.events { rels.append(events) }
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(".hubagents").path) {
            rels.append("runtime/hubagents/events.jsonl")
        }
        var seen = Set<String>()
        return rels.filter { seen.insert($0).inserted }.map { root.appendingPathComponent($0) }
    }

    /// 几个事件流合在一起，按时间倒序取最近 20 条。
    nonisolated static func recent(_ tails: [GuardEventTail]) -> [GuardEvent] {
        Array(tails.flatMap { $0.recent(limit: 20) }.sorted { $0.at > $1.at }.prefix(20))
    }

    public var integrated: [Entry] { entries.filter(\.isIntegrated) }
    public var notIntegrated: [Entry] { entries.filter { !$0.isIntegrated } }

    /// 需要人看一眼的项目数（违规或出错）。侧栏角标用。
    public var attentionCount: Int {
        integrated.filter { $0.status == .violations || $0.status == .failed }.count
    }

    public func entry(_ path: String) -> Entry? {
        entries.first { $0.path == path }
    }

    // MARK: - 检查

    public func refreshAll() {
        discover()
        for entry in integrated { refresh(path: entry.path) }
    }

    public func refresh(path: String) {
        guard let index = entries.firstIndex(where: { $0.path == path }) else { return }
        // 每次检查前重读声明：项目改了 report 命令（或者把 guard.json 写坏了），
        // 不能等下一轮 discover 才生效 —— 那一分钟里跑的是旧命令，显示的结论是假的。
        do {
            entries[index].manifest = try GuardManifest.load(projectPath: path, hubagents: Self.hubagentsCommand)
            entries[index].manifestError = nil
        } catch {
            entries[index].manifest = nil
            entries[index].manifestError = "guard.json 读不了：\(error.localizedDescription)"
        }
        guard let manifest = entries[index].manifest else {
            // 声明没了（被删、被改名）= 退出接入，不是检查出错。旧结论、报警、事件流一起丢掉，
            // 否则它掉进「未接入」列表时还背着上一次的红灯和铃铛。
            if entries[index].manifestError == nil { forget(index) }
            return
        }
        // 信任：命令（声明内容）没被确认过就一次都不执行，等人点「允许运行」。
        if let trust {
            let fp = GuardTrustStore.fingerprint(projectPath: path, report: manifest.report)
            guard trust.isTrusted(path: path, fingerprint: fp) else {
                entries[index].pendingTrust = manifest.report
                return
            }
        }
        entries[index].pendingTrust = nil
        if entries[index].checking {
            rerun.insert(path)
            return
        }
        entries[index].checking = true
        Task.detached(priority: .utility) { [weak self] in
            let outcome = GuardRunner.run(manifest: manifest, projectPath: path)
            // 检查器没给真实目录清单（旧引擎）时，用 git 读事实补上：未提交的、被忽略的目录都得看得见。
            var facts: [GuardDirectory] = []
            if case .report(let report) = outcome, report.directories.isEmpty {
                facts = GuardFacts.collect(projectPath: path)
            }
            await self?.finish(path: path, outcome: outcome, facts: facts)
        }
    }

    /// 人确认了这个项目的检查命令：记下指纹并立即跑一次。
    public func approve(path: String) {
        guard let index = entries.firstIndex(where: { $0.path == path }),
              let manifest = entries[index].manifest else { return }
        trust?.approve(path: path, fingerprint: GuardTrustStore.fingerprint(projectPath: path, report: manifest.report))
        entries[index].pendingTrust = nil
        refresh(path: path)
    }

    // MARK: - 接入

    /// 预览初稿（不写盘）。已有结果就不重跑；`force` 用于人点「重新生成」。
    public func loadDraft(path: String, force: Bool = false) {
        guard let command = Self.hubagentsCommand else {
            drafts[path] = .failed("找不到 hubagents 检查器（claude-hub/hubagents），无法生成初稿")
            return
        }
        if !force, let existing = drafts[path] {
            if case .failed = existing {} else { return }
        }
        drafts[path] = .loading
        Task.detached(priority: .utility) { [weak self] in
            let result = GuardInit.run(command: command, projectPath: path, write: false)
            await self?.setDraft(path: path, result: result)
        }
    }

    private func setDraft(path: String, result: Result<GuardDraft, GuardInitError>) {
        switch result {
        case .success(let draft): drafts[path] = .ready(draft)
        case .failure(let error): drafts[path] = .failed(error.message)
        }
    }

    /// 人点了「写入 .hubagents 初稿」：写进项目、重新发现、立即检查。
    ///
    /// 写入后**自动信任**，但只在检查命令就是 Hub 自带的 hubagents 时：初稿里没有扩展命令，
    /// 要执行的只有 Hub 自己的检查器。项目里装了 `node_modules/.bin/hubagents` 时命令来自仓库，
    /// 照旧等人点「允许运行」。之后 project.yaml 被改，指纹变了也照旧要重新确认。
    public func writeDraft(path: String) {
        guard let command = Self.hubagentsCommand, case .ready(let draft) = drafts[path] else { return }
        drafts[path] = .writing(draft)
        Task.detached(priority: .utility) { [weak self] in
            let result = GuardInit.run(command: command, projectPath: path, write: true)
            await self?.didWriteDraft(path: path, command: command, result: result)
        }
    }

    private func didWriteDraft(path: String, command: String, result: Result<GuardDraft, GuardInitError>) {
        if case .failure(let error) = result {
            drafts[path] = .failed(error.message)
            return
        }
        drafts[path] = nil
        discover()
        if let manifest = entry(path)?.manifest, manifest.report == "\(command) check" {
            trust?.approve(path: path, fingerprint: GuardTrustStore.fingerprint(projectPath: path, report: manifest.report))
        }
        refresh(path: path)
    }

    /// 会话收工。`refresh` 会先重读 guard.json，所以这里不按「当前是否已接入」过滤 ——
    /// 过滤的话，刚把声明加回来的项目要等下一轮 discover（最长一分钟）才会重新接入。
    public func sessionDidStop(projectPath: String) {
        refresh(path: projectPath)
    }

    private func finish(path: String, outcome: GuardOutcome, facts: [GuardDirectory] = []) {
        guard let index = entries.firstIndex(where: { $0.path == path }) else { return }
        let previous = entries[index].outcome
        entries[index].outcome = outcome
        entries[index].facts = facts
        entries[index].checkedAt = Date()
        entries[index].checking = false

        let name = entries[index].name
        for alert in GuardAlert.between(previous, outcome) {
            switch alert {
            case .violationsAppeared(let errors):
                let first = entries[index].report?.violations.first { $0.isError }
                let body = first.map { "\($0.rule) · \($0.file ?? "")：\($0.message)" }
                    ?? "\(errors) 条违规"
                raise(index, title: "🔴 \(name) 出现 \(errors) 条违规", body: body)
            case .recovered:
                entries[index].reportAlarms = []
                post(path: path, title: "🟢 \(name) 规范检查恢复正常", body: "违规已清零", sound: false)
            case .failed(let reason):
                raise(index, title: "⚠️ \(name) 规范检查出错", body: reason)
            case .budgetPressure(let targets):
                let more = targets.count > 1 ? " 等 \(targets.count) 处" : ""
                raise(index, title: "🟡 \(name) 体量接近上限",
                      body: "\(targets[0])\(more) 已超过上限的 80%")
            case .misplacedAppeared(let paths):
                // 正文按同形折叠：一次冒出一批同形目录时说「server/ 下 3 个同形目录」，不逐个列。
                let fresh = Set(paths)
                let dirs = entries[index].report?.directories.filter { fresh.contains($0.path) } ?? []
                let groups = GuardMisplacedGroup.collect(dirs)
                let body = groups.count == 1
                    ? groups[0].summary
                    : "\(groups.first?.summary ?? paths[0]) 等 \(paths.count) 处"
                raise(index, title: "🟡 \(name) 出现 \(paths.count) 个未登记或未声明的目录", body: body)
            }
        }

        if rerun.remove(path) != nil { refresh(path: path) }
    }

    private func forget(_ index: Int) {
        let path = entries[index].path
        entries[index].outcome = nil
        entries[index].checkedAt = nil
        entries[index].reportAlarms = []
        entries[index].blockAlarms = []
        entries[index].recentEvents = []
        tails[path] = nil
        rerun.remove(path)
    }

    // MARK: - 拦截事件流

    public func start() {
        // 启动时先跑一遍拿基线。不跑的话，主窗口没打开前所有项目都是「未检查」，
        // 之后第一次检查没有上一次可比，0 → 有违规的跳变就永远报不出来 ——
        // 联调验收第 2 项就是这么漏掉的。基线本身不报警（见 `GuardAlert.between`）。
        refreshAll()
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(2))
                guard let self else { return }
                ticks += 1
                // 每分钟重新发现一次：新登记的项目、新加的 guard.json 不用重启 app。
                if ticks % 30 == 0 { self.discover() }
                self.pollEvents()
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func pollEvents() {
        for path in Array(tails.keys) {
            guard var list = tails[path] else { continue }
            var fresh: [GuardEvent] = []
            for i in list.indices { fresh += list[i].poll() }
            tails[path] = list
            guard !fresh.isEmpty,
                  let index = entries.firstIndex(where: { $0.path == path })
            else { continue }
            entries[index].recentEvents = Self.recent(list)
            for event in fresh where event.isBlocked {
                let reason = event.violations.first
                    .map { "\($0.rule)：\($0.message)" } ?? "被拦下了"
                raise(
                    index,
                    title: "⛔️ \(entries[index].name) \(event.gateLabel)被拦截",
                    body: "\(event.subject)\n\(reason)",
                    distinct: event.id ?? event.at,
                    fromEvent: true
                )
            }
        }
    }

    // MARK: - 报警

    public func acknowledge(path: String) {
        guard let index = entries.firstIndex(where: { $0.path == path }) else { return }
        entries[index].reportAlarms = []
        entries[index].blockAlarms = []
    }

    private func raise(_ index: Int, title: String, body: String, distinct: String? = nil, fromEvent: Bool = false) {
        if fromEvent {
            entries[index].blockAlarms.append(title)
        } else {
            entries[index].reportAlarms.append(title)
        }
        post(path: entries[index].path, title: title, body: body, distinct: distinct)
    }

    private func post(path: String, title: String, body: String, sound: Bool = true, distinct: String? = nil) {
        // 每条都换 identifier：同一项目连着两次报警，第二次不能静默替换第一次。
        notifications?.post(
            title: title, body: body,
            sessionId: Self.notificationPrefix + path,
            sound: sound,
            distinctBy: distinct ?? "\(Date().timeIntervalSince1970)"
        )
    }
}
