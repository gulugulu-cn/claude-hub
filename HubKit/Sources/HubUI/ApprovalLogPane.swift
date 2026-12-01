import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

struct ApprovalLogPane: View {
    let approvals: ApprovalCoordinator

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(
                title: "审批日志",
                subtitle: "记录所有被识别为高风险的操作。看一周就知道该不该开启拦截。"
            )

            if approvals.log.isEmpty {
                ContentUnavailableView(
                    "还没有记录",
                    systemImage: "checkmark.shield",
                    description: Text("高风险操作发生时会记在这里")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(approvals.log) { entry in
                            Card {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 8) {
                                        Text(entry.risk == .irreversible ? "不可逆" : "危险")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(
                                                entry.risk == .irreversible
                                                    ? IslandTheme.danger : IslandTheme.waiting,
                                                in: .capsule
                                            )
                                        Text(entry.projectName)
                                            .font(.system(size: 13, weight: .semibold))
                                        Text(entry.toolName)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(verdictLabel(entry))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(verdictColor(entry))
                                        Text(entry.timestamp, style: .time)
                                            .font(.system(size: 11)).monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(entry.command)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private func verdictLabel(_ entry: ApprovalLogEntry) -> String {
        switch entry.verdict {
        case "allow": return "已允许"
        case "deny": return "已拒绝"
        case "timeout": return "超时拒绝"
        default: return entry.intercepted ? entry.verdict : "未拦截"
        }
    }

    private func verdictColor(_ entry: ApprovalLogEntry) -> Color {
        switch entry.verdict {
        case "deny", "timeout": return IslandTheme.danger
        case "allow": return IslandTheme.shell
        default: return .secondary
        }
    }
}
