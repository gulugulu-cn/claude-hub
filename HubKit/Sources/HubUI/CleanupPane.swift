import HubProjects
import SwiftUI

/// 「清理」页：量出 Claude / Codex / 构建缓存各占多少，勾选后一键清掉。
///
/// 纯缓存默认勾上，会丢东西的（旧会话、生成图片、虚拟机镜像、闲置镜像）默认不勾 ——
/// 一键清理要是能顺手删掉还想 resume 的会话，用户只会用一次。
struct CleanupPane: View {
    private let catalog = DiskCleanup.catalog()

    @State private var estimates: [String: CleanupEstimate] = [:]
    @State private var blockers: [String: String] = [:]
    @State private var selected: Set<String> = []
    @State private var outcomes: [String: CleanupOutcome] = [:]
    @State private var freeSpace: Int64?
    @State private var scanning = false
    @State private var cleaning: String?
    @State private var confirming = false
    @State private var lastFreed: Int64?
    @State private var pickingCodexSessions = false
    @State private var detailTarget: CleanupTarget?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(
                title: "清理",
                subtitle: "Claude、Codex 自己长出来的缓存和旧会话，以及各种构建缓存。"
            )

            HStack(spacing: 10) {
                statTile("磁盘剩余", freeSpace.map(size) ?? "—", IslandTheme.shell)
                statTile("已选可腾出", size(selectedBytes), IslandTheme.busy)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            HStack(spacing: 10) {
                if let lastFreed {
                    Text("刚才腾出了 \(size(lastFreed))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(IslandTheme.shell)
                } else if scanning {
                    ProgressView().controlSize(.small)
                    Text("正在统计…").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新统计") { Task { await scan() } }
                    .disabled(scanning || cleaning != nil)
                Button(cleaning == nil ? "清理所选" : "正在清理…") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || scanning || cleaning != nil)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(CleanupGroup.allCases, id: \.self) { group in
                        Text(group.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, group == .claude ? 0 : 10)
                            .padding(.leading, 4)
                        ForEach(catalog.filter { $0.group == group }) { row($0) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .task { await scan() }
        .sheet(item: $detailTarget) { target in
            CleanupDetailSheet(target: target, onDeleted: { Task { await scan() } })
        }
        .sheet(isPresented: $pickingCodexSessions) {
            CodexSessionsSheet(onDeleted: { Task { await scan() } })
        }
        .alert(
            "清理 \(selected.count) 项，约 \(size(selectedBytes))？",
            isPresented: $confirming
        ) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) { Task { await cleanSelected() } }
        } message: {
            Text(confirmMessage)
        }
    }

    // MARK: - 行

    private func row(_ target: CleanupTarget) -> some View {
        let estimate = estimates[target.id]
        let blocker = blockers[target.id]
        let usable = estimate.map { $0.unavailable == nil && $0.bytes > 0 } == true && blocker == nil
        return Card {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { selected.contains(target.id) },
                    set: { on in
                        if on { selected.insert(target.id) } else { selected.remove(target.id) }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!usable || cleaning != nil)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(target.title).font(.system(size: 13, weight: .semibold))
                        riskTag(target.risk)
                    }
                    Text(target.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let outcome = outcomes[target.id] {
                        outcomeLine(outcome)
                    }
                    HStack(spacing: 6) {
                        Button("详情") { detailTarget = target }
                        if target.id == "codex-sessions" {
                            Button("按会话挑选…") { pickingCodexSessions = true }
                                .disabled(cleaning != nil)
                        }
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }

                Spacer(minLength: 8)

                trailing(target, estimate: estimate, blocker: blocker)
            }
        }
    }

    @ViewBuilder
    private func trailing(_ target: CleanupTarget, estimate: CleanupEstimate?, blocker: String?) -> some View {
        if cleaning == target.id {
            ProgressView().controlSize(.small)
        } else if let estimate {
            VStack(alignment: .trailing, spacing: 2) {
                Text(estimate.unavailable == nil ? size(estimate.bytes) : "—")
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(estimate.bytes > 1_000_000_000 ? .primary : .secondary)
                if let note = estimate.unavailable ?? blocker.map({ "\($0)在运行" }) {
                    Text(note).font(.system(size: 10)).foregroundStyle(IslandTheme.waiting)
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func riskTag(_ risk: CleanupRisk) -> some View {
        Text(risk == .safe ? "缓存" : "会丢东西")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(risk == .safe ? IslandTheme.shell : IslandTheme.waiting, in: .capsule)
    }

    @ViewBuilder
    private func outcomeLine(_ outcome: CleanupOutcome) -> some View {
        if let error = outcome.error {
            Text("腾出 \(size(outcome.freed))，但\(error)")
                .font(.system(size: 11)).foregroundStyle(IslandTheme.danger)
        } else {
            Text("已腾出 \(size(outcome.freed))")
                .font(.system(size: 11)).foregroundStyle(IslandTheme.shell)
        }
    }

    private func statTile(_ label: String, _ value: String, _ color: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        }
    }

    // MARK: - 数据

    private var selectedBytes: Int64 {
        selected.reduce(0) { $0 + (estimates[$1]?.bytes ?? 0) }
    }

    private var confirmMessage: String {
        let careful = catalog.filter { selected.contains($0.id) && $0.risk == .careful }
        guard !careful.isEmpty else { return "都是缓存，删了工具会自己重建。" }
        return "其中「" + careful.map(\.title).joined(separator: "」「")
            + "」删了不能恢复。"
    }

    private func size(_ bytes: Int64) -> String {
        CleanupFormat.size(bytes)
    }

    /// 每一项各自在后台量、量完一项亮一项 —— `go-build` 这种几十万个小文件的目录
    /// 要量好几秒，不能让它把整页都卡在转圈上。
    private func scan() async {
        scanning = true
        lastFreed = nil
        estimates = [:]
        blockers = [:]
        freeSpace = await Task.detached { DiskCleanup.freeSpace() }.value

        await withTaskGroup(of: (String, CleanupEstimate, String?).self) { group in
            for target in catalog {
                group.addTask {
                    (target.id, DiskCleanup.measure(target), DiskCleanup.blocker(for: target))
                }
            }
            for await (id, estimate, blocker) in group {
                estimates[id] = estimate
                blockers[id] = blocker
            }
        }

        // 默认只勾纯缓存，且只勾量得出、有东西、没被挡住的。
        selected = Set(catalog.filter { target in
            guard target.risk == .safe, blockers[target.id] == nil,
                  let e = estimates[target.id], e.unavailable == nil
            else { return false }
            return e.bytes > 0
        }.map(\.id))
        scanning = false
    }

    private func cleanSelected() async {
        let before = await Task.detached { DiskCleanup.freeSpace() }.value
        outcomes = [:]
        // 一项一项串行清：Docker 和大目录同时删会互相抢 IO，也没法显示"正在清哪一项"。
        for target in catalog where selected.contains(target.id) {
            cleaning = target.id
            outcomes[target.id] = await Task.detached { DiskCleanup.clean(target) }.value
        }
        cleaning = nil

        let after = await Task.detached { DiskCleanup.freeSpace() }.value
        await scan()
        // 以磁盘真实变化为准；拿不到时退回各项自报的和。
        if let before, let after, after > before {
            lastFreed = after - before
        } else {
            lastFreed = outcomes.values.reduce(0) { $0 + $1.freed }
        }
    }
}
