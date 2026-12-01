import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

struct UsagePane: View {
    /// 默认 7 天而不是全部。
    ///
    /// `~/.claude/projects` 实测有近 1 GB / 341 个 jsonl，全量首扫要好几十秒。
    /// 打开页面就卡住不出数，用户读到的是"这个功能没做"。7 天视图靠 mtime
    /// 过滤掉绝大多数文件，首屏两秒内出结果；想看全量再自己切。
    @State private var range: UsageRange = .week7
    @State private var summary: UsageSummary = .empty
    @State private var loading = false
    @State private var scanned = 0
    @State private var total = 0

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(
                title: "用量",
                subtitle: "\(summary.totalSessions) 个会话 · \(summary.totalMessages) 条消息"
            )

            Picker("", selection: $range) {
                ForEach(UsageRange.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            // 全量首扫要读近 1 GB。没有进度的话用户没法区分"在算"和"坏了"。
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(total > 0 ? "正在统计 \(scanned)/\(total) 个会话文件…" : "正在统计…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }

            HStack(spacing: 10) {
                statTile("输入", summary.totalInput, IslandTheme.busy)
                statTile("输出", summary.totalOutput, IslandTheme.shell)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(summary.projects) { usage in
                        Card {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(usage.projectName)
                                        .font(.system(size: 13, weight: .semibold,
                                                      design: .rounded))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(format(usage.totalTokens))
                                        .font(.system(size: 12)).monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                GeometryReader { proxy in
                                    let maxTokens = summary.projects.first?.totalTokens ?? 1
                                    let ratio = max(
                                        0.01, Double(usage.totalTokens) / Double(max(maxTokens, 1))
                                    )
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [
                                                    IslandTheme.busy.opacity(0.85),
                                                    IslandTheme.busy.opacity(0.35),
                                                ],
                                                startPoint: .leading, endPoint: .trailing
                                            )
                                        )
                                        .frame(width: proxy.size.width * ratio)
                                }
                                .frame(height: 6)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .task(id: range) { await reload() }
    }

    private func statTile(_ label: String, _ value: Int, _ color: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(format(value))
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        }
    }

    private func format(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fk", Double(value) / 1_000) }
        return "\(value)"
    }

    private func reload() async {
        loading = true
        scanned = 0
        total = 0
        let range = self.range

        // 解析要扫近 1 GB 的 jsonl，必须放后台；进度回调也从后台线程来，
        // 所以要显式跳回 MainActor 再更新 @State。
        let result = await Task.detached(priority: .userInitiated) {
            UsageStats.collect(range: range) { done, count in
                Task { @MainActor in
                    scanned = done
                    total = count
                }
            }
        }.value

        summary = result
        loading = false
    }
}
