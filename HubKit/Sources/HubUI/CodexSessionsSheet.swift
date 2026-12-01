import HubProjects
import SwiftUI

/// 按会话挑着删 Codex 的会话记录。
///
/// 「7 天前全删」太粗：有的老会话还想留着 resume，有的昨天的会话一个就 1.8 GB。
/// 这里一行一个会话（子代理并进主会话），按大小排，让人自己挑。
struct CodexSessionsSheet: View {
    /// 真删过东西才回调 —— 只是打开看看再关掉，主页面不该跟着重新统计
    /// （重新统计会清空所有数字转圈，看起来像在清理）。
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [CodexSession] = []
    @State private var selected: Set<String> = []
    @State private var loading = true
    @State private var deleting = false
    @State private var confirming = false
    @State private var search = ""
    @State private var result: CleanupOutcome?
    @State private var didDelete = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loading {
                ProgressView("正在读取 Codex 会话…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sessions.isEmpty {
                ContentUnavailableView("没有 Codex 会话记录", systemImage: "tray")
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(width: 720, height: 560)
        .task { await reload() }
        // 用 alert 不用 confirmationDialog：后者在 macOS 的 sheet 里取消按钮不一定画出来，
        // 用户只看得到一个红色的「删除」。
        .alert(
            "删除 \(selected.count) 个会话，约 \(CleanupFormat.size(selectedBytes))？",
            isPresented: $confirming
        ) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { Task { await deleteSelected() } }
        } message: {
            Text("删了不能恢复，这些会话也没法再 resume。Codex 侧栏里可能还留着标题，点开会提示找不到记录。")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Codex 会话").font(.system(size: 17, weight: .bold))
            Text("\(sessions.count) 个会话，共 \(CleanupFormat.size(sessions.reduce(0) { $0 + $1.bytes }))。子代理的记录并在它所属的会话里。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("搜标题或项目", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Button("勾选 7 天前的") {
                    let cutoff = Date().addingTimeInterval(-7 * 86_400)
                    selected.formUnion(visible.filter { $0.updated < cutoff }.map(\.id))
                }
                Button("全不选") { selected = [] }
                Spacer()
            }
        }
        .padding(16)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(visible) { session in
                    sessionRow(session)
                }
            }
            .padding(12)
        }
    }

    private func sessionRow(_ session: CodexSession) -> some View {
        let recent = Date().timeIntervalSince(session.updated) < 86_400
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { selected.contains(session.id) },
                set: { on in
                    if on { selected.insert(session.id) } else { selected.remove(session.id) }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(session.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if recent {
                        Text("24 小时内用过")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(IslandTheme.waiting, in: .capsule)
                    }
                }
                Text(meta(session))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(CleanupFormat.size(session.bytes))
                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .foregroundStyle(session.bytes > 500_000_000 ? .primary : .secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(
            selected.contains(session.id) ? IslandTheme.busy.opacity(0.12) : IslandTheme.surface,
            in: .rect(cornerRadius: 8, style: .continuous)
        )
        .contentShape(.rect)
        .onTapGesture {
            if selected.contains(session.id) { selected.remove(session.id) } else { selected.insert(session.id) }
        }
        .help(session.cwd)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let result {
                if let error = result.error {
                    Text("腾出 \(CleanupFormat.size(result.freed))，但\(error)")
                        .foregroundStyle(IslandTheme.danger)
                } else {
                    Text("已腾出 \(CleanupFormat.size(result.freed))").foregroundStyle(IslandTheme.shell)
                }
            } else {
                Text("已选 \(selected.count) 个，\(CleanupFormat.size(selectedBytes))")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("关闭") {
                if didDelete { onDeleted() }
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Button(deleting ? "正在删除…" : "删除所选") { confirming = true }
                .buttonStyle(.borderedProminent)
                .tint(IslandTheme.danger)
                .disabled(selected.isEmpty || deleting)
        }
        .font(.system(size: 12))
        .padding(16)
    }

    // MARK: - 数据

    private var visible: [CodexSession] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return sessions }
        return sessions.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.cwd.localizedCaseInsensitiveContains(q)
        }
    }

    private var selectedBytes: Int64 {
        sessions.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes }
    }

    private func meta(_ session: CodexSession) -> String {
        var parts = [session.projectName, CleanupFormat.relative(session.updated)]
        if session.subagents > 0 { parts.append("含 \(session.subagents) 个子代理") }
        return parts.joined(separator: " · ")
    }

    private func reload() async {
        loading = true
        sessions = await Task.detached { CodexSessions.load() }.value
        selected.formIntersection(sessions.map(\.id))
        loading = false
    }

    private func deleteSelected() async {
        deleting = true
        let chosen = sessions.filter { selected.contains($0.id) }
        result = await Task.detached { CodexSessions.delete(chosen) }.value
        didDelete = true
        selected = []
        deleting = false
        await reload()
    }
}

/// 清理页和会话弹窗共用的格式化。
enum CleanupFormat {
    static func size(_ bytes: Int64) -> String {
        // ByteCountFormatter 会把 0 写成 "Zero KB" / "0 bytes"，一列数字里很扎眼。
        guard bytes > 0 else { return "0" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func relative(_ date: Date) -> String {
        guard date > .distantPast else { return "时间未知" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
