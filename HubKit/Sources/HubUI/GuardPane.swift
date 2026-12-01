import HubCore
import SwiftUI

/// 「规范检查」页。
///
/// 上半是总览（一项目一行），选中一个已接入的项目后下半是它的详情：
/// 报警 → 最近拦截 → 违规（按规则分组）→ 模块目录 → 预算表。
/// 顺序按「先看要处理的、再看全貌」排：人打开这页通常是被报警叫来的。
struct GuardPane: View {
    @Bindable var guards: GuardStore
    @State private var selection: String?
    @State private var showNotIntegrated = false
    @State private var showAllBudgets = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom) {
                PaneHeader(title: "规范检查", subtitle: subtitle)
                Button {
                    guards.refreshAll()
                } label: {
                    Label("全部重新检查", systemImage: "arrow.clockwise")
                }
                .padding(.trailing, 20)
                .padding(.bottom, 14)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        overview { path, anchor in
                            selection = path
                            jump(proxy, to: anchor)
                        }
                        if let path = shownPath, let entry = guards.entry(path), !entry.isIntegrated {
                            GuardOnboardingCard(
                                entry: entry, state: guards.drafts[path],
                                onLoad: { guards.loadDraft(path: path) },
                                onReload: { guards.loadDraft(path: path, force: true) },
                                onWrite: {
                                    selection = path
                                    guards.writeDraft(path: path)
                                }
                            )
                            .id(GuardAnchor.detail)
                        }
                        if let path = shownPath, let entry = guards.entry(path), entry.isIntegrated {
                            GuardDetail(
                                entry: entry, showAllBudgets: $showAllBudgets,
                                onRefresh: { guards.refresh(path: path) },
                                onAcknowledge: { guards.acknowledge(path: path) },
                                onJump: { jump(proxy, to: $0) },
                                onApprove: {
                                    // 钉住当前项目：不钉的话详情会自动跳到下一个「待确认」的项目，
                                    // 它的「允许运行」按钮恰好出现在同一位置 —— 连点一下就误批了别的仓库
                                    // （实测发生过）。
                                    selection = path
                                    guards.approve(path: path)
                                }
                            )
                            .id(GuardAnchor.detail)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
        .onAppear {
            guards.refreshAll()
            consumeFocus()
        }
        .onChange(of: guards.focusRequest) { consumeFocus() }
    }

    private var subtitle: String {
        let integrated = guards.integrated
        let bad = integrated.filter { $0.status == .violations }.count
        let failed = integrated.filter { $0.status == .failed }.count
        var parts = ["\(integrated.count) 个已接入", "\(guards.notIntegrated.count) 个未接入"]
        if bad > 0 { parts.append("\(bad) 个有违规") }
        if failed > 0 { parts.append("\(failed) 个检查出错") }
        return parts.joined(separator: " · ")
    }

    /// 详情区显示哪个项目。人点过就跟人走；没点过就跟着「最需要看的」走 ——
    /// 打开这页通常是被报警叫来的，第一眼就该是出问题的那个，而不是列表第一行。
    private var shownPath: String? {
        if let selection { return selection }
        let integrated = guards.integrated
        return (integrated.first { $0.pendingTrust != nil }
            ?? integrated.first { !$0.alarms.isEmpty }
            ?? integrated.first { $0.status == .violations || $0.status == .failed }
            ?? integrated.first)?.path
    }

    /// 跳到详情里的某一节。等一拍再滚：刚切换项目时详情还没换上来，立即滚会滚到旧内容上。
    private func jump(_ proxy: ScrollViewProxy, to anchor: String) {
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(anchor, anchor: .top) }
        }
    }

    private func consumeFocus() {
        guard let path = guards.focusRequest else { return }
        selection = path
        guards.focusRequest = nil
    }

    // MARK: 总览

    /// - Parameter onJump: 点了某个项目的数字或黄字：选中它并跳到对应那一节。
    private func overview(onJump: @escaping (String, String) -> Void) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("项目").frame(maxWidth: .infinity, alignment: .leading)
                    Text("违规").frame(width: 50, alignment: .trailing)
                    Text("提醒").frame(width: 50, alignment: .trailing)
                    Text("最近检查").frame(width: 110, alignment: .trailing)
                    Text("状态").frame(width: 84, alignment: .leading).padding(.leading, 12)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)

                if guards.integrated.isEmpty {
                    Text("还没有项目接入。项目根下有 .hubagents/structure.yaml 就算接入，点下面未接入的项目可以生成初稿。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
                ForEach(guards.integrated) { entry in
                    Divider()
                    overviewRow(entry, onJump: onJump)
                }

                Divider().padding(.top, 2)
                WideDisclosure(isExpanded: $showNotIntegrated) {
                    ForEach(guards.notIntegrated) { entry in
                        HStack {
                            Text(entry.name).font(.system(size: 12))
                            if GuardManifest.hasLegacyOnly(projectPath: entry.path) {
                                Text("有旧版 .claude/guard.json，不算接入")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("接入…").font(.system(size: 11)).foregroundStyle(IslandTheme.busy)
                            GuardStatusBadge(status: .notIntegrated)
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(
                            shownPath == entry.path ? IslandTheme.busy.opacity(0.14) : .clear,
                            in: .rect(cornerRadius: 8)
                        )
                        .contentShape(.rect)
                        .onTapGesture { onJump(entry.path, GuardAnchor.detail) }
                    }
                } label: {
                    Text("未接入（\(guards.notIntegrated.count)）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
        }
    }

    private func overviewRow(_ entry: GuardStore.Entry, onJump: @escaping (String, String) -> Void) -> some View {
        let report = entry.report
        return HStack {
            HStack(spacing: 8) {
                GuardLight(status: entry.status)
                Text(entry.name).font(.system(size: 13, weight: .medium))
                if entry.pressureCount > 0 {
                    GuardPressureChip(count: entry.pressureCount)
                        .onTapGesture { onJump(entry.path, GuardAnchor.pressure) }
                }
                if !entry.alarms.isEmpty {
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(IslandTheme.danger)
                        .help(entry.alarms.joined(separator: "\n"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(report.map { "\($0.summary.errors)" } ?? "—")
                .foregroundStyle((report?.summary.errors ?? 0) > 0 ? IslandTheme.danger : .primary)
                .frame(width: 50, alignment: .trailing)
            Text(report.map { "\($0.summary.warnings)" } ?? "—")
                .frame(width: 50, alignment: .trailing)
            Group {
                if let at = entry.checkedAt {
                    Text(at, format: .dateTime.hour().minute().second())
                } else {
                    Text("—")
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 110, alignment: .trailing)
            GuardStatusBadge(status: entry.status)
                .frame(width: 84, alignment: .leading)
                .padding(.leading, 12)
        }
        .font(.system(size: 12)).monospacedDigit()
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .background(
            shownPath == entry.path ? IslandTheme.busy.opacity(0.14) : .clear,
            in: .rect(cornerRadius: 8)
        )
        .contentShape(.rect)
        .onTapGesture {
            // 有问题的项目点一下直接跳到问题所在；没问题的跳到详情顶部。
            let anchor = entry.status == .violations ? GuardAnchor.violations : GuardAnchor.detail
            onJump(entry.path, anchor)
        }
    }
}

// MARK: - 详情

private struct GuardDetail: View {
    let entry: GuardStore.Entry
    @Binding var showAllBudgets: Bool
    let onRefresh: () -> Void
    let onAcknowledge: () -> Void
    let onJump: (String) -> Void
    var onApprove: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(entry.name).font(.system(size: 18, weight: .semibold, design: .rounded))
                GuardStatusBadge(status: entry.status)
                    .onTapGesture { if entry.status == .violations { onJump(GuardAnchor.violations) } }
                if entry.pressureCount > 0 {
                    GuardPressureChip(count: entry.pressureCount)
                        .onTapGesture { onJump(GuardAnchor.pressure) }
                }
                Spacer()
                if entry.checking { ProgressView().controlSize(.small) }
                Button("重新检查", systemImage: "arrow.clockwise", action: onRefresh)
                    .disabled(entry.checking)
            }

            if let command = entry.pendingTrust { trustCard(command) }
            if !entry.alarms.isEmpty { alarms }
            if let failure = entry.failure { failureCard(failure) }
            if !entry.recentEvents.isEmpty { events }
            if let report = entry.report {
                violations(report)
                modules(report)
                budgets(report)
            }
            GuardConfigSection(entry: entry)
        }
    }

    /// 第一次执行前（或命令变了之后）要人确认：规范检查会执行仓库里写的命令。
    private func trustCard(_ command: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label("这个项目的规范检查会执行仓库里写的命令，确认后才会运行", systemImage: "hand.raised.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(IslandTheme.busy)
                Text(command)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                Text("命令来自项目的 .claude/guard.json 或 .hubagents/；若 .hubagents/project.yaml 里有扩展命令，也一并执行。这些文件以后有改动，会再请你确认一次。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Button("允许运行", action: onApprove)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var alarms: some View {
        Card {
            HStack(alignment: .top) {
                Image(systemName: "bell.badge.fill").foregroundStyle(IslandTheme.danger)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(entry.alarms.enumerated()), id: \.offset) { _, alarm in
                        Text(alarm).font(.system(size: 12))
                    }
                }
                Spacer()
                Button("知道了", action: onAcknowledge)
            }
        }
    }

    private func failureCard(_ reason: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Label("检查出错 —— 引擎没有给出报告，这不代表代码有违规",
                      systemImage: "exclamationmark.octagon.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(GuardLight.failedColor)
                Text(reason)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var events: some View {
        Section {
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(entry.recentEvents.prefix(8).enumerated()), id: \.offset) { i, event in
                        if i > 0 { Divider() }
                        GuardEventRow(event: event)
                    }
                }
            }
        } header: {
            sectionTitle("最近拦截", count: entry.recentEvents.count)
        }
    }

    private enum ViolationLine {
        case single(GuardViolation)
        case folded(GuardMisplacedGroup, [GuardViolation])
    }

    /// 同一条规则下，落在同一个同形目录组里的违规合成一行（放在第一条的位置）。
    private func foldedItems(_ items: [GuardViolation], _ report: GuardReport) -> [ViolationLine] {
        var groupOf: [String: GuardMisplacedGroup] = [:]
        for group in GuardMisplacedGroup.collect(report.directories) where group.isFolded {
            for path in group.paths { groupOf[path] = group }
        }
        var out: [ViolationLine] = []
        var placed: Set<String> = []
        for item in items {
            guard let group = groupOf[item.file ?? ""] else { out.append(.single(item)); continue }
            guard placed.insert(group.id).inserted else { continue }
            let members = Set(group.paths)
            out.append(.folded(group, items.filter { members.contains($0.file ?? "") }))
        }
        return out
    }

    private func violations(_ report: GuardReport) -> some View {
        Section {
            if report.violations.isEmpty {
                Card {
                    Label("没有违规。共查了 \(report.rules.count) 条规则、\(report.summary.files) 个文件。",
                          systemImage: "checkmark.seal.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(IslandTheme.shell)
                }
            } else {
                ForEach(report.violationsByRule, id: \.rule) { group in
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(group.rule)
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                Text(group.title ?? "").font(.system(size: 12))
                                Spacer()
                                Text("\(group.items.count) 条")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                                GuardCopyForAIButton(
                                    prompt: fixPrompt(report, group.items),
                                    title: "复制给 AI 修改",
                                    help: fixCopyHelp
                                )
                            }
                            ForEach(Array(foldedItems(group.items, report).enumerated()), id: \.offset) { _, row in
                                switch row {
                                case .single(let item):
                                    GuardViolationRow(item: item)
                                case .folded(let folded, let items):
                                    GuardFoldedViolationRow(
                                        group: folded, items: items,
                                        prompt: folded.aiPrompt(project: report.project ?? entry.name, report: report,
                                                                fileNames: folded.sampleFileNames(projectPath: entry.path))
                                    )
                                }
                            }
                        }
                    }
                }
            }
        } header: {
            HStack {
                sectionTitle("违规", count: report.violations.count)
                Spacer()
                if !report.violations.isEmpty {
                    GuardCopyForAIButton(
                        prompt: fixPrompt(report, report.violations),
                        title: "全部复制给 AI 修改",
                        help: fixCopyHelp
                    )
                    .padding(.top, 4)
                }
            }
        }
        .id(GuardAnchor.violations)
    }

    private func fixPrompt(_ report: GuardReport, _ items: [GuardViolation]) -> String {
        GuardOnboarding.fixPrompt(
            project: report.project ?? entry.name, projectPath: entry.path, violations: items,
            hubagents: GuardStore.hubagentsCommand ?? "hubagents", specPath: GuardStore.specPath
        )
    }

    private func modules(_ report: GuardReport) -> some View {
        Section {
            GuardTreeSection(report: report, facts: entry.facts, projectPath: entry.path, projectName: report.project ?? entry.name)
        } header: {
            sectionTitle("目录", count: report.directories.isEmpty
                ? (report.tree.isEmpty ? entry.facts.count : report.tree.count)
                : report.directories.count)
        }
    }

    /// 只把「需要注意」的几项摆出来，每项一句人话；健康的全部折叠。
    ///
    /// 原来是 125 行「目录文件数 tools/guard 11/15」的流水账 —— 一屏数字，
    /// 看不出哪项要管、管了有什么用。人只关心：哪几处快撑爆了、为什么要紧、该怎么办。
    private func budgets(_ report: GuardReport) -> some View {
        let all = report.budgetsByPressure
        let pressured = all.filter { $0.level >= .warn }
        return Section {
            VStack(alignment: .leading, spacing: 10) {
                if pressured.isEmpty {
                    Card {
                        Label("所有体量都在安全范围内（共检查 \(all.count) 处：目录文件数、模块行数、出口导出数、单文件行数）",
                              systemImage: "checkmark.seal.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(IslandTheme.shell)
                    }
                }
                ForEach(Array(pressured.enumerated()), id: \.offset) { _, budget in
                    GuardPressureCard(budget: budget, project: entry.name)
                }
                WideDisclosure(isExpanded: $showAllBudgets) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(all.enumerated()), id: \.offset) { i, budget in
                            if i > 0 { Divider() }
                            GuardBudgetRow(budget: budget)
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    Text("全部用量明细（\(all.count) 项，按离上限远近排序）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            // 标题和项目名旁的黄字口径要一致：黄字只数「接近」，这里同时列了超限的，所以标题写全。
            sectionTitle("超限与接近上限", count: pressured.count)
        }
        .id(GuardAnchor.pressure)
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text("\(count)").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }
}

// MARK: - 零件

/// 状态灯。「检查出错」用紫色而不是红色 —— 它是"没有答案"，不是"答案是否定的"。
struct GuardLight: View {
    let status: GuardStore.Status
    static let failedColor = Color.purple

    var color: Color {
        switch status {
        case .clean: return IslandTheme.shell
        case .warnings: return IslandTheme.waiting
        case .violations: return IslandTheme.danger
        case .failed: return Self.failedColor
        // 待确认：需要人动一下手，用强调色，不和「正常/违规」混。
        case .untrusted: return IslandTheme.busy
        case .checking, .unchecked, .notIntegrated: return Color.secondary.opacity(0.35)
        }
    }

    var body: some View {
        Circle().fill(color).frame(width: 9, height: 9)
    }
}

struct GuardStatusBadge: View {
    let status: GuardStore.Status

    var body: some View {
        Text(status.label)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(status == .notIntegrated ? Color.secondary : GuardLight(status: status).color)
            .background(GuardLight(status: status).color.opacity(0.15), in: .capsule)
    }
}

/// 详情里可以跳过去的几节。
enum GuardAnchor {
    static let detail = "guard.detail"
    static let violations = "guard.violations"
    static let pressure = "guard.pressure"
}

/// 预算接近上限（≥80%，未超）的提示。不是违规，所以不进状态灯。点一下跳到说明。
struct GuardPressureChip: View {
    let count: Int

    var body: some View {
        Label("\(count) 处接近上限", systemImage: "gauge.with.dots.needle.67percent")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(IslandTheme.waiting)
            .underline()
            .contentShape(.rect)
            .pointerStyle(.link)
            .help("体量已超过上限的 80%，还没超限，不算违规。点一下看是哪几处。")
    }
}

private struct GuardViolationRow: View {
    let item: GuardViolation
    /// 折叠组展开后的成员不再各自重复同一句提示，组头已经显示过一次。
    var showHint = true

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(item.isError ? "违规" : "提醒")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(item.isError ? IslandTheme.danger : IslandTheme.waiting)
                Text(item.file ?? "—")
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
            }
            Text(item.message).font(.system(size: 12)).textSelection(.enabled)
            if showHint, let hint = item.hint, !hint.isEmpty {
                Label(hint, systemImage: "lightbulb")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.leading, 4)
    }
}

/// 一组同形目录的违规合成一行：一句话事实 + 复制给 AI；点开看每一条。
private struct GuardFoldedViolationRow: View {
    let group: GuardMisplacedGroup
    let items: [GuardViolation]
    let prompt: () -> String
    @State private var open = GuardRealTreeView.openForScreenshot

    init(group: GuardMisplacedGroup, items: [GuardViolation], prompt: @autoclosure @escaping () -> String) {
        self.group = group
        self.items = items
        self.prompt = prompt
    }

    var body: some View {
        let isError = items.contains(where: \.isError)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(isError ? "违规" : "提醒")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isError ? IslandTheme.danger : IslandTheme.waiting)
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                Text(group.summary).font(.system(size: 12))
                Spacer(minLength: 8)
                GuardCopyForAIButton(prompt: prompt(), help: misplacedCopyHelp)
            }
            .contentShape(.rect)
            .onTapGesture { open.toggle() }
            if let hint = items.compactMap(\.hint).first(where: { !$0.isEmpty }) {
                Label(hint, systemImage: "lightbulb")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if open {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    GuardViolationRow(item: item, showHint: false).padding(.leading, 16)
                }
            }
        }
        .padding(.leading, 4)
    }
}

private struct GuardEventRow: View {
    let event: GuardEvent

    static func localTime(_ iso: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return iso }
        return date.formatted(.dateTime.month().day().hour().minute().second())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(event.isBlocked ? "已阻止" : "待确认")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(event.isBlocked ? IslandTheme.danger : IslandTheme.waiting)
                Text(event.gateLabel).font(.system(size: 11, weight: .medium))
                Text(event.subject)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                // 事件里是 UTC 字符串，总览的检查时间是本地时间 —— 同一屏差 8 小时会看错。
                Text(Self.localTime(event.at)).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            ForEach(Array(event.violations.enumerated()), id: \.offset) { _, v in
                Text("\(v.rule)：\(v.message)").font(.system(size: 11))
                if let hint = v.hint, !hint.isEmpty {
                    Label(hint, systemImage: "lightbulb")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private func levelColor(_ level: GuardLevel) -> Color {
    switch level {
    case .normal: return IslandTheme.shell
    case .warn: return IslandTheme.waiting
    case .over: return IslandTheme.danger
    }
}

/// 目录区：「真实目录」（磁盘上有什么画什么）和「模块链路」（项目声明的模块）两种看法。
///
/// 真实目录是为了抓 AI 在开发目录里随手建的东西：未登记的目录、没提交的文件、被 .gitignore
/// 藏起来的目录。只看声明过的模块时，这些永远看不见。有需要关注的东西时默认先给真实目录。
private struct GuardTreeSection: View {
    let report: GuardReport
    let facts: [GuardDirectory]
    let projectPath: String
    let projectName: String
    @State private var mode: Mode?

    enum Mode: String, CaseIterable { case real = "真实目录", modules = "模块链路" }

    var body: some View {
        let roots = report.realTree(facts: facts)
        let attention = roots.reduce(0) { $0 + ($1.needsAttention ? 1 : 0) }
        let current = mode ?? (attention > 0 || report.tree.isEmpty ? .real : .modules)
        return VStack(alignment: .leading, spacing: 8) {
            if !roots.isEmpty && !report.tree.isEmpty {
                Picker("", selection: Binding(get: { current }, set: { mode = $0 })) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            Card {
                if current == .real, !roots.isEmpty {
                    GuardRealTreeView(roots: roots, report: report, judged: !report.directories.isEmpty,
                                      projectPath: projectPath, projectName: projectName)
                } else {
                    GuardTreeView(report: report)
                }
            }
        }
    }
}

/// 真实目录树。默认只展开「需要关注」的路径（未登记、未声明的忽略、未提交、有违规），
/// 其余折叠 —— 一个仓库几百个目录，全展开等于没画。
private struct GuardRealTreeView: View {
    let roots: [GuardRealNode]
    let report: GuardReport
    /// true = 状态来自检查器（项目声明）；false = 只有 Hub 从 git 读到的事实，不判对错。
    let judged: Bool
    let projectPath: String
    let projectName: String
    @State private var toggled: [String: Bool] = [:]
    /// 展开了的同形目录组。默认收起：16 行同样的东西只占一行。
    @State private var openGroups: Set<String> = []
    /// 截图用：`HUB_GUARD_OPEN_GROUPS=1` 让组默认展开，不用驱动鼠标去点（窗口常在别的桌面空间）。
    static let openForScreenshot = ProcessInfo.processInfo.environment["HUB_GUARD_OPEN_GROUPS"] == "1"

    private func isOpen(_ group: GuardMisplacedGroup) -> Bool {
        openGroups.contains(group.id) != Self.openForScreenshot
    }

    /// 每个最上层错位目录所在的组（折叠的和单个的都有），用来出「复制给 AI」的提示。
    private var groups: [String: GuardMisplacedGroup] {
        var out: [String: GuardMisplacedGroup] = [:]
        for group in GuardMisplacedGroup.collect(report.directories) {
            for path in group.paths { out[path] = group }
        }
        return out
    }

    private func isOpen(_ node: GuardRealNode) -> Bool {
        toggled[node.path] ?? (node.needsAttention && !(node.info?.isIgnored ?? false))
    }

    private enum Item {
        case node(GuardRealNode)
        case group(GuardMisplacedGroup, [GuardRealNode])
    }

    private struct Row: Identifiable {
        let item: Item
        let prefix: String
        /// 这个目录自己所在的未折叠组（出「复制给 AI」用）。在 `rows` 里查好带出来：
        /// `groups` 是全量分组的计算属性，每行再查一次 = 每行都把上千个目录重分一遍组，
        /// claude-hub 默认展开 1185 行时打开页面要卡好几秒（实测）。
        var copyGroup: GuardMisplacedGroup? = nil
        var id: String {
            switch item {
            case .node(let node): return node.path
            case .group(let group, _): return "group:" + group.id
            }
        }
    }

    private var rows: [Row] {
        let groups = self.groups
        var out: [Row] = []
        // fold = false：正在展开一个组的成员，不能再把它们折回同一个组（否则无限递归）。
        func walk(_ nodes: [GuardRealNode], _ lead: String, top: Bool, fold: Bool = true) {
            // 同一层里属于同一个折叠组的兄弟，合成一项放在第一个成员的位置。
            var items: [Item] = []
            var placed: Set<String> = []
            for node in nodes {
                if fold, let group = groups[node.path], group.isFolded {
                    guard placed.insert(group.id).inserted else { continue }
                    let members = Set(group.paths)
                    items.append(.group(group, nodes.filter { members.contains($0.path) }))
                } else {
                    items.append(.node(node))
                }
            }
            for (i, item) in items.enumerated() {
                let last = i == items.count - 1
                var row = Row(item: item, prefix: top ? "" : lead + (last ? "└─ " : "├─ "))
                if case .node(let node) = item, let group = groups[node.path], !group.isFolded { row.copyGroup = group }
                out.append(row)
                let next = top ? "" : lead + (last ? "   " : "│  ")
                switch item {
                case .node(let node):
                    if isOpen(node) { walk(node.children, next, top: false) }
                case .group(let group, let members):
                    if isOpen(group) { walk(members, next, top: false, fold: false) }
                }
            }
        }
        walk(roots, "", top: true)
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            summary
            // 懒加载：大仓库默认展开上千行（claude-hub 1185 行），一次性全排版要近一秒。
            // 行高固定 22，滚到下面「超限与接近上限」时位置估算也是准的。
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    switch row.item {
                    case .node(let node): rowView(node, prefix: row.prefix, copyGroup: row.copyGroup)
                    case .group(let group, _): groupRow(group, prefix: row.prefix)
                    }
                }
            }
        }
    }

    /// 顶部一行事实汇总：有几个未登记目录、几个未声明的忽略、几个未提交文件。
    private var summary: some View {
        let all = flatten(roots)
        let stray = all.filter { $0.info?.status == "stray" }.count
        let undeclared = all.filter { $0.info?.status == "ignored-undeclared" }.count
        let ignored = all.filter { $0.info?.isIgnored ?? false }.count
        let untracked = roots.reduce(0) { $0 + $1.untracked }
        var parts: [String] = []
        if stray > 0 { parts.append("\(stray) 个未登记目录") }
        if undeclared > 0 { parts.append("\(undeclared) 个被忽略但未声明") }
        if untracked > 0 { parts.append("\(untracked) 个文件未提交") }
        // 没有检查器结论时不能说「没有未登记目录」—— 那是判断，Hub 没资格下。只说事实。
        if parts.isEmpty { parts.append(judged ? "没有未登记目录，没有未提交文件" : "没有未提交文件") }
        if ignored > 0 { parts.append("\(ignored) 个被 .gitignore 忽略的目录") }
        return VStack(alignment: .leading, spacing: 2) {
            Text(parts.joined(separator: " · ")).font(.system(size: 12))
            if !judged {
                Text("这个项目的检查器没有给出目录结论，下面只是从 git 读到的事实（未提交、被忽略），不判断目录该不该存在。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func flatten(_ nodes: [GuardRealNode]) -> [GuardRealNode] {
        nodes.flatMap { [$0] + flatten($0.children) }
    }

    private func rowView(_ node: GuardRealNode, prefix: String, copyGroup: GuardMisplacedGroup?) -> some View {
        let open = isOpen(node)
        let status = node.info?.status
        let tint: Color = status == "stray" ? IslandTheme.danger
            : status == "ignored-undeclared" ? IslandTheme.waiting
            : node.errors > 0 ? IslandTheme.danger : node.warnings > 0 ? IslandTheme.waiting : IslandTheme.shell
        return HStack(spacing: 6) {
            Text(prefix).font(.system(size: 12, design: .monospaced)).foregroundStyle(.tertiary)
            if node.children.isEmpty {
                Color.clear.frame(width: 10)
            } else {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
            }
            if node.info?.isIgnored ?? false {
                Image(systemName: "eye.slash").font(.system(size: 9)).foregroundStyle(.tertiary).frame(width: 8)
            } else {
                Circle().fill(tint).frame(width: 7, height: 7)
            }
            Text(node.name)
                .font(.system(size: 12, weight: node.module == nil ? .regular : .medium, design: .monospaced))
                .foregroundStyle((node.info?.isIgnored ?? false) ? .tertiary : node.module == nil ? .secondary : .primary)
            if let module = node.module, !module.layer.isEmpty { tag(module.layer, .secondary, .quaternary) }
            switch status {
            case "stray": tag("未登记目录", IslandTheme.danger, IslandTheme.danger.opacity(0.15))
            case "ignored-undeclared": tag("被忽略·项目未声明", IslandTheme.waiting, IslandTheme.waiting.opacity(0.15))
            case "ignored": tag("已忽略·项目已声明", .secondary, .quaternary)
            default: EmptyView()
            }
            Spacer(minLength: 8)
            if node.untracked > 0 {
                Text("\(node.untracked) 个未提交")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(IslandTheme.busy)
            }
            if node.errors + node.warnings > 0 {
                Text([node.errors > 0 ? "\(node.errors) 违规" : nil, node.warnings > 0 ? "\(node.warnings) 提醒" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(node.errors > 0 ? IslandTheme.danger : IslandTheme.waiting)
            }
            if let group = copyGroup {
                GuardCopyForAIButton(prompt: group.aiPrompt(project: projectName, report: report,
                                                            fileNames: group.sampleFileNames(projectPath: projectPath)),
                                     help: misplacedCopyHelp)
            }
            Text(node.info.map { info in
                // 被忽略但没声明的：显示「有多大」，250MB 的编译产物和 500KB 的日志处理优先级完全不同。
                if let bytes = info.bytes {
                    return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                }
                return info.files > 0 ? "\(info.files) 文件" : ""
            } ?? "")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
        .frame(height: 22)
        .background(status == "stray" ? IslandTheme.danger.opacity(0.08) : status == "ignored-undeclared" ? IslandTheme.waiting.opacity(0.08) : .clear)
        .contentShape(.rect)
        .onTapGesture {
            guard !node.children.isEmpty else { return }
            toggled[node.path] = !open
        }
        .help(node.path)
    }

    /// 折叠后的同形目录组：一行写清在哪、几个、什么形状、多大；点一下展开成员。
    private func groupRow(_ group: GuardMisplacedGroup, prefix: String) -> some View {
        let open = isOpen(group)
        let stray = group.status == "stray"
        let tint = stray ? IslandTheme.danger : IslandTheme.waiting
        return HStack(spacing: 6) {
            Text(prefix).font(.system(size: 12, design: .monospaced)).foregroundStyle(.tertiary)
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
            Image(systemName: "square.stack.3d.up").font(.system(size: 9)).foregroundStyle(tint).frame(width: 8)
            Text("\(group.shape) × \(group.members.count)")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
            Text("\(GuardMisplacedGroupName.first(group)) … \(GuardMisplacedGroupName.last(group))")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            tag(stray ? "未登记目录" : "被忽略·项目未声明", tint, tint.opacity(0.15))
            Spacer(minLength: 8)
            GuardCopyForAIButton(prompt: group.aiPrompt(project: projectName, report: report,
                                                        fileNames: group.sampleFileNames(projectPath: projectPath)),
                                 help: misplacedCopyHelp)
            Text(group.bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
                 ?? (group.files > 0 ? "\(group.files) 文件" : ""))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
        .frame(height: 22)
        .background(tint.opacity(0.08))
        .contentShape(.rect)
        .onTapGesture {
            if openGroups.remove(group.id) == nil { openGroups.insert(group.id) }
        }
        .help(group.summary)
    }

    private func tag(_ text: String, _ fg: some ShapeStyle, _ bg: some ShapeStyle) -> some View {
        Text(text)
            .font(.system(size: 10))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(bg, in: .capsule)
            .foregroundStyle(fg)
    }
}

/// 目录链路图：按真实路径层级画，带连接线。
///
/// 每一行最左边是 `├─` / `└─` 连接线，点的颜色是这一格自己的体量档位；
/// 纯目录（不是登记的模块）的点取下面最紧的那个，这样从根往下顺着红点就能
/// 一路找到出事的那一格。目录可以点击折叠。
private struct GuardTreeView: View {
    let report: GuardReport
    @State private var collapsed: Set<String> = []
    /// 点开了「问题」的节点：在它下面直接列出落在这棵子树里的违规和体量问题。
    @State private var opened: Set<String> = []

    private var roots: [GuardTreeNode] { report.directoryTree }

    private struct Row: Identifiable {
        let node: GuardTreeNode
        /// 连接线前缀，每层 3 个字符宽。
        let prefix: String
        var id: String { node.path }
    }

    private var rows: [Row] {
        var out: [Row] = []
        func walk(_ nodes: [GuardTreeNode], _ lead: String, top: Bool) {
            for (i, node) in nodes.enumerated() {
                let last = i == nodes.count - 1
                out.append(Row(node: node, prefix: top ? "" : lead + (last ? "└─ " : "├─ ")))
                guard !collapsed.contains(node.path) else { continue }
                walk(node.children, top ? "" : lead + (last ? "   " : "│  "), top: false)
            }
        }
        walk(roots, "", top: true)
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                rowView(row)
                if opened.contains(row.node.path) {
                    issues(under: row.node.path)
                }
            }
        }
    }

    private func inSubtree(_ file: String?, _ path: String) -> Bool {
        guard let file else { return false }
        return file == path || file.hasPrefix(path + "/")
    }

    /// 这棵子树里的问题：违规（含提醒）+ 超限/接近上限的体量。直接复用详情里的同款卡片文案。
    private func issues(under path: String) -> some View {
        let violations = report.violations.filter { inSubtree($0.file, path) }
        let budgets = report.budgetsByPressure.filter { $0.level >= .warn && inSubtree($0.target, path) }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(violations.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 6) {
                    Text(item.rule)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(item.isError ? IslandTheme.danger : IslandTheme.waiting)
                    GuardViolationRow(item: item)
                }
            }
            ForEach(Array(budgets.enumerated()), id: \.offset) { _, budget in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(budget.target)  \(Int(budget.value)) / \(Int(budget.limit))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(levelColor(budget.level))
                    HStack {
                        Text(budget.headline).font(.system(size: 12))
                        Spacer()
                        GuardCopyForAIButton(prompt: budget.aiPrompt(project: report.project))
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 8))
        .padding(.leading, 40)
        .padding(.vertical, 4)
    }

    private func rowView(_ row: Row) -> some View {
        let node = row.node
        let dotLevel = node.module == nil ? node.level : node.ownLevel
        let folded = collapsed.contains(node.path)
        return HStack(spacing: 6) {
            Text(row.prefix)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.tertiary)
            if node.children.isEmpty {
                Color.clear.frame(width: 10)
            } else {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
            }
            // 模块自己没事、下级出了事：空心圈。实心 = 问题就在这一格，空心 = 顺着往下找。
            // 只用实心绿点的话，同一行左边是绿点、右边写着「1 违规」，看着自相矛盾。
            if node.module != nil, node.level > node.ownLevel {
                Circle().strokeBorder(levelColor(node.level), lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                    .help("自身正常，下级有问题")
            } else {
                Circle().fill(levelColor(dotLevel)).frame(width: 7, height: 7)
            }
            Text(node.name)
                .font(.system(size: 12, weight: node.module == nil ? .regular : .medium,
                              design: .monospaced))
                .foregroundStyle(node.module == nil ? .secondary : .primary)
            if let module = node.module, !module.layer.isEmpty {
                Text(module.layer)
                    .font(.system(size: 10))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: .capsule)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if node.errors + node.warnings > 0 || node.level >= .warn {
                let open = opened.contains(node.path)
                Button {
                    if open { opened.remove(node.path) } else { opened.insert(node.path) }
                } label: {
                    Label(issueText(node), systemImage: open ? "chevron.up.circle.fill" : "chevron.down.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(levelColor(node.errors > 0 ? .over : node.level))
                }
                .buttonStyle(.plain)
                .help(open ? "收起" : "看看这里具体是什么问题")
            }
            if let module = node.module {
                Text("\(module.files) 文件 · \(module.lines) 行")
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 110, alignment: .trailing)
            } else {
                Text(folded ? "已折叠 \(node.children.count) 项" : "")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .frame(width: 110, alignment: .trailing)
            }
        }
        .frame(height: 22)
        .background(dotLevel == .normal ? Color.clear : levelColor(dotLevel).opacity(0.10))
        .contentShape(.rect)
        .onTapGesture {
            guard !node.children.isEmpty else { return }
            if folded { collapsed.remove(node.path) } else { collapsed.insert(node.path) }
        }
        .help(node.path)
    }

    private func issueText(_ node: GuardTreeNode) -> String {
        var parts: [String] = []
        if node.errors > 0 { parts.append("\(node.errors) 违规") }
        if node.warnings > 0 { parts.append("\(node.warnings) 提醒") }
        if parts.isEmpty, node.level >= .warn { parts.append("接近上限") }
        return parts.joined(separator: " · ")
    }
}

/// 一处接近上限的体量：一句「现在怎样、离违规多远」，外加「复制给 AI 评估」。
///
/// 不写 Hub 自己的「该怎么办」：要不要拆、是不是设计如此，只有项目自己的约定说了算。
private struct GuardPressureCard: View {
    let budget: GuardBudget
    let project: String?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Circle().fill(levelColor(budget.level)).frame(width: 7, height: 7)
                    Text(budget.target)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    ProgressView(value: min(budget.ratio, 1))
                        .tint(levelColor(budget.level))
                        .frame(width: 80)
                    Text("\(Int(budget.value)) / \(Int(budget.limit))")
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(levelColor(budget.level))
                }
                HStack {
                    Text(budget.headline).font(.system(size: 12))
                    Spacer()
                    GuardCopyForAIButton(prompt: budget.aiPrompt(project: project))
                }
            }
        }
    }
}

/// 把一段评估请求复制到剪贴板，粘进项目里的 Claude 会话。复制后短暂显示「已复制」。
struct GuardCopyForAIButton: View {
    /// 点击时才生成：错位目录的提示要现读目录里的文件名，不能每次重绘都读盘。
    let prompt: () -> String
    var title = "复制给 AI 评估"
    var help = "复制这条提示的事实（位置、数量、项目定的上限），粘贴到这个项目的 Claude 会话里，由它结合项目约定判断该豁免还是该拆。"
    @State private var copied = false

    init(prompt: @autoclosure @escaping () -> String, title: String? = nil, help: String? = nil) {
        self.prompt = prompt
        if let title { self.title = title }
        if let help { self.help = help }
    }

    var body: some View {
        Button {
            Clipboard.copy(prompt())
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Label(copied ? "已复制" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11))
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}

/// 整行都能点的折叠组。
///
/// macOS 的 `DisclosureGroup` 只有那个小三角能点，点文字没反应 —— 「未接入（52）」这种
/// 一行字的入口，人一定是去点字的。这里把三角和标题做成一个整行宽的按钮。
struct WideDisclosure<Content: View, Label: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label

    init(isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content, @ViewBuilder label: @escaping () -> Label) {
        _isExpanded = isExpanded
        self.content = content
        self.label = label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    label()
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if isExpanded {
                content()
            }
        }
    }
}

private let fixCopyHelp = "复制这些条目的事实（规则、位置、检查器原话、项目写的提示），粘贴到这个项目的 Claude 会话里，由它按项目约定判断是改代码还是改规则。"

private let misplacedCopyHelp = "复制这些目录的事实（位置、数量、大小、里面的文件名、项目已声明的忽略位置），粘贴到这个项目的 Claude 会话里，由它查是哪个程序、哪份配置写出来的。"

private struct GuardBudgetRow: View {
    let budget: GuardBudget

    private var kindLabel: String {
        switch budget.kind {
        case "dir-files": return "目录文件数"
        case "module-lines": return "模块行数"
        case "index-exports": return "出口导出数"
        case "file-lines": return "单文件行数"
        default: return budget.kind
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(kindLabel)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(budget.target)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            ProgressView(value: min(budget.ratio, 1))
                .tint(levelColor(budget.level))
                .frame(width: 90)
            Text("\(Int(budget.value)) / \(Int(budget.limit))")
                .font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(budget.level == .normal ? Color.primary : levelColor(budget.level))
                .frame(width: 80, alignment: .trailing)
        }
        .padding(.vertical, 5)
    }
}

/// 组首尾成员的目录名（不含父路径），组行和违规区共用。
private enum GuardMisplacedGroupName {
    static func first(_ group: GuardMisplacedGroup) -> String { name(group.paths.first) }
    static func last(_ group: GuardMisplacedGroup) -> String { name(group.paths.last) }
    private static func name(_ path: String?) -> String {
        String((path ?? "").split(separator: "/").last ?? "")
    }
}
