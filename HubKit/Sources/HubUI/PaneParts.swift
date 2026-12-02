import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

/// 各状态有几个会话。颜色和岛上小人脚下那根条是同一套。
struct SidebarStatus: View {
    let store: SessionStore

    private var counts: [(SessionStatus, Int)] {
        [SessionStatus.busy, .waiting, .shell, .idle].compactMap { status in
            let count = store.sessions.filter { $0.status == status }.count
            return count > 0 ? (status, count) : nil
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            if counts.isEmpty {
                Text("没有会话").foregroundStyle(.tertiary)
            }
            ForEach(counts, id: \.0) { status, count in
                HStack(spacing: 4) {
                    Capsule().fill(IslandTheme.color(for: status)).frame(width: 12, height: 4)
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }
                .help(Self.label(status))
            }
        }
        .font(.system(size: 11, weight: .medium))
        .fixedSize()
    }

    private static func label(_ status: SessionStatus) -> String {
        switch status {
        case .busy: return "正在干活"
        case .waiting: return "在等你"
        case .shell: return "在跑命令"
        case .idle, .unknown: return "空闲"
        }
    }
}

/// 页面大标题。28pt rounded 是 iOS 26 的大标题语言。
struct PaneHeader: View {
    /// nil = 嵌在别的页里（比如「密钥」的页签），外面已经有大标题，只留说明。
    let title: String?
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Text(title)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
            }
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, title == nil ? 10 : 20)
        .padding(.bottom, 12)
    }
}

/// git 状态芯片。
struct GitChip: View {
    let info: GitInfo?

    var body: some View {
        guard let info else { return AnyView(EmptyView()) }
        return AnyView(
            HStack(spacing: 6) {
                if let branch = info.branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if info.changeCount > 0 {
                    Text("+\(info.changeCount)")
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(IslandTheme.waiting)
                }
                if info.ahead > 0 {
                    Text("↑\(info.ahead)")
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(IslandTheme.busy)
                }
                if info.behind > 0 {
                    Text("↓\(info.behind)")
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(IslandTheme.busy)
                }
                if !info.hasUpstream {
                    Text("无远端")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
        )
    }
}

/// 项目行最左边那颗状态点。
///
/// 三态，不是两态：没会话（灰实心）、有会话且终端连着（蓝实心）、
/// 有会话但终端全关了（蓝空心）。第三态以前和第二态长得一模一样 ——
/// 用户关掉终端后仍看到亮着的蓝点，认定界面在骗人。它没骗人，
/// 进程确实还在跑，但**「在跑」和「你还找得到它」是两件事**，
/// 一颗点表达不了两件事。
struct SessionDot: View {
    let running: Int
    let detached: Int

    private var allDetached: Bool { running > 0 && detached == running }

    var body: some View {
        Group {
            if running == 0 {
                Circle().fill(Color.secondary.opacity(0.3))
            } else if allDetached {
                Circle().strokeBorder(IslandTheme.busy.opacity(0.65), lineWidth: 1.6)
            } else {
                Circle().fill(IslandTheme.busy)
            }
        }
        .frame(width: 8, height: 8)
        .help(SessionDot.tooltip(running: running, detached: detached))
    }

    static func tooltip(running: Int, detached: Int) -> String {
        guard running > 0 else { return "没有会话在跑" }
        guard detached > 0 else { return "\(running) 个会话在跑" }
        if detached == running {
            return "\(running) 个会话还在后台跑，但终端已经关了。tmux 里还留着，重新打开即可接上。"
        }
        return "\(running) 个会话在跑，其中 \(detached) 个的终端已经关了（进程仍在后台）。"
    }
}

/// 内容区卡片。**实心，不用玻璃** —— 大面积玻璃在长时间阅读区会疲劳，
/// 而且每张卡片都要采样一次背景，9 张就是 9 次。玻璃留给 sidebar 和 toolbar
/// （那是系统自己给的）。
struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(IslandTheme.surface, in: .rect(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(IslandTheme.hairline)
            }
    }
}
