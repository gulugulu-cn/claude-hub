import AppKit
import HubProjects
import SwiftUI

/// 清理页某一项的详情：具体会删掉哪些东西、各占多少，可以只勾其中几行删。
///
/// 一行写着「Go 编译缓存 13 GB」，人还是不敢点 —— 要能看到里面到底是什么，
/// 而且常常只想删最大的那一两个。
struct CleanupDetailSheet: View {
    let target: CleanupTarget
    /// 真删过东西才回调，让主页面重新统计。只是看看就关掉的话不该触发。
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rows: [CleanupDetail] = []
    @State private var selected: Set<CleanupDetail.Handle> = []
    @State private var loading = true
    @State private var deleting = false
    @State private var confirming = false
    @State private var didDelete = false
    @State private var result: CleanupOutcome?
    @State private var blocker: String?

    /// 几十万个文件的目录全列出来没有意义，列前 200 大的，剩下的合成一行。
    private let limit = 200

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loading {
                ProgressView("正在统计…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailableView("没有可清理的内容", systemImage: "checkmark.circle")
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(rows.prefix(limit)) { detailRow($0) }
                        if rows.count > limit {
                            let rest = rows.dropFirst(limit)
                            Text("另有 \(rest.count) 项，共 \(CleanupFormat.size(rest.reduce(0) { $0 + $1.bytes }))。要一起删就用主页面的整项清理。")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .padding(.top, 6)
                        }
                    }
                    .padding(12)
                }
            }
            Divider()
            footer
        }
        .frame(width: 680, height: 520)
        .task { await reload() }
        .alert(
            "删除 \(selected.count) 项，约 \(CleanupFormat.size(selectedBytes))？",
            isPresented: $confirming
        ) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { Task { await deleteSelected() } }
        } message: {
            Text(target.risk == .safe ? "都是缓存，删了工具会自己重建。" : "删了不能恢复。")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(target.title).font(.system(size: 17, weight: .bold))
            Text(target.detail)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !loading {
                HStack(spacing: 8) {
                    Text("\(rows.count) 项，共 \(CleanupFormat.size(rows.reduce(0) { $0 + $1.bytes }))")
                        .font(.system(size: 11, weight: .medium))
                    if let blocker {
                        Text("\(blocker)在运行，先退出才能删")
                            .font(.system(size: 11)).foregroundStyle(IslandTheme.waiting)
                    }
                    Spacer()
                    if !rows.isEmpty, blocker == nil {
                        Button("全选") { selected = Set(rows.prefix(limit).map(\.handle)) }
                        Button("全不选") { selected = [] }
                    }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func detailRow(_ row: CleanupDetail) -> some View {
        let isOn = selected.contains(row.handle)
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { selected.contains(row.handle) },
                set: { on in
                    if on { selected.insert(row.handle) } else { selected.remove(row.handle) }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(blocker != nil || deleting)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                if !row.note.isEmpty {
                    Text(row.note)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            Text(CleanupFormat.size(row.bytes))
                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .foregroundStyle(row.bytes > 500_000_000 ? .primary : .secondary)
            if let path = row.path {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("在访达中显示")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(
            isOn ? IslandTheme.busy.opacity(0.12) : IslandTheme.surface,
            in: .rect(cornerRadius: 8, style: .continuous)
        )
        .contentShape(.rect)
        .onTapGesture {
            guard blocker == nil, !deleting else { return }
            if isOn { selected.remove(row.handle) } else { selected.insert(row.handle) }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let result {
                if let error = result.error {
                    Text("腾出 \(CleanupFormat.size(result.freed))，但\(error)")
                        .foregroundStyle(IslandTheme.danger)
                        .lineLimit(2)
                } else {
                    Text("已腾出 \(CleanupFormat.size(result.freed))").foregroundStyle(IslandTheme.shell)
                }
            } else {
                Text("已选 \(selected.count) 项，\(CleanupFormat.size(selectedBytes))")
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
                .disabled(selected.isEmpty || deleting || blocker != nil)
        }
        .font(.system(size: 12))
        .padding(16)
    }

    private var selectedBytes: Int64 {
        rows.filter { selected.contains($0.handle) }.reduce(0) { $0 + $1.bytes }
    }

    private func reload() async {
        loading = true
        let target = target
        let (loaded, blocked) = await Task.detached {
            (DiskCleanup.details(target), DiskCleanup.blocker(for: target))
        }.value
        rows = loaded
        blocker = blocked
        selected.formIntersection(rows.map(\.handle))
        loading = false
    }

    private func deleteSelected() async {
        deleting = true
        let target = target
        let chosen = rows.filter { selected.contains($0.handle) }
        result = await Task.detached { DiskCleanup.clean(chosen, of: target) }.value
        didDelete = true
        selected = []
        deleting = false
        await reload()
    }
}
