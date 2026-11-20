import AppKit
import HubCore
import SwiftUI

// 接入与规范配置：未接入项目的「接入」卡片，已接入项目的「规范配置」一节。
//
// 规则写在项目仓库的 .hubagents/ 里、跟着 git 走评审，Hub 不另存一份，也不内嵌 YAML 编辑器：
// 「打开」交给系统编辑器，「改什么」交给项目里的 AI（它读得到项目自己的约定）。
// Hub 只在人点「写入」时往项目里写东西，而且只写一次初稿 —— 已有 .hubagents/ 时检查器拒绝覆盖。

/// 未接入项目的详情：初稿事实、预览、写入、交给 AI 完善。
struct GuardOnboardingCard: View {
    let entry: GuardStore.Entry
    let state: GuardStore.DraftState?
    let onLoad: () -> Void
    let onReload: () -> Void
    let onWrite: () -> Void
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(entry.name).font(.system(size: 18, weight: .semibold, design: .rounded))
                GuardStatusBadge(status: .notIntegrated)
                Spacer()
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("接入规范检查")
                        .font(.system(size: 13, weight: .semibold))
                    Text("先按仓库现状生成一份初稿：每个顶层目录照现状放行，接上就是 0 违规。它还不是规范 —— 每个项目的规范不同，下一步复制给这个项目的 AI，让它按项目自己的约定收紧。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    content
                }
            }
        }
        .onAppear(perform: onLoad)
        .onChange(of: entry.path) { onLoad() }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case nil, .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在读取仓库现状…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 6) {
                Label("生成初稿失败", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GuardLight.failedColor)
                Text(reason)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("重试", action: onReload)
            }
        case .ready(let draft):
            draftView(draft, writing: false)
        case .writing(let draft):
            draftView(draft, writing: true)
        }
    }

    private func draftView(_ draft: GuardDraft, writing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            facts(draft)
            DisclosureGroup(isExpanded: $showFiles) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(draft.orderedFiles, id: \.name) { file in
                        Text(".hubagents/\(file.name)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        ScrollView {
                            Text(file.text)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                        .padding(8)
                        .background(.background, in: .rect(cornerRadius: 8))
                    }
                }
                .padding(.top, 6)
            } label: {
                Text("预览初稿（\(draft.orderedFiles.map(\.name).joined(separator: "、"))）")
                    .font(.system(size: 12))
            }
            HStack(spacing: 12) {
                Button(action: onWrite) {
                    Label(writing ? "正在写入…" : "写入 .hubagents 初稿", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(writing)
                .help("在 \(entry.path)/.hubagents/ 写入上面两份文件，不提交。之后这个项目就进入「已接入」列表。")
                GuardCopyForAIButton(
                    prompt: GuardOnboarding.refinePrompt(
                        project: entry.name, projectPath: entry.path, draft: draft, written: false,
                        hubagents: GuardStore.hubagentsCommand ?? "hubagents", specPath: GuardStore.specPath),
                    title: "复制给 AI 接入",
                    help: "不经 Hub 写入：复制初稿和仓库事实，粘贴到这个项目的 Claude 会话里，由它写进 .hubagents/ 并按项目约定收紧。")
                Spacer()
                Button("重新生成", action: onReload)
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .disabled(writing)
            }
        }
    }

    private func facts(_ draft: GuardDraft) -> some View {
        let f = draft.facts
        let languages = draft.languages.isEmpty ? "未识别" : draft.languages.joined(separator: "、")
        return VStack(alignment: .leading, spacing: 4) {
            fact("框架", draft.framework == "unknown" ? "未识别" : draft.framework)
            fact("语言", languages)
            fact("文件", "已跟踪 \(f.trackedFiles) 个，根目录 \(f.rootFiles) 个，顶层目录 \(f.topDirs.count) 个")
            if !f.buildDirs.isEmpty || !f.junkFiles.isEmpty {
                fact("已声明为构建产物 / 杂物", (f.buildDirs.map { "\($0)/" } + f.junkFiles).joined(separator: "、"))
            }
            if !f.undeclaredIgnored.isEmpty {
                let shown = f.undeclaredIgnored.prefix(6).joined(separator: "、")
                let more = f.undeclaredIgnored.count > 6 ? " 等 \(f.undeclaredIgnored.count) 项" : ""
                fact("被忽略、未声明（接入后显示为提醒）", shown + more)
            }
            if !f.skipped.isEmpty {
                fact("名字带花括号、没能写进初稿", f.skipped.joined(separator: "、"))
            }
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary).frame(width: 210, alignment: .leading)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
    }
}

/// 已接入项目的「规范配置」：.hubagents/ 下有哪些文件、能不能被检查器读懂、交给 AI 改。
struct GuardConfigSection: View {
    let entry: GuardStore.Entry
    @State private var files: [ConfigFile] = []

    struct ConfigFile: Hashable {
        let name: String
        let lines: Int
        let modified: Date?
        var url: URL
    }

    private var directory: URL {
        URL(fileURLWithPath: entry.path).appendingPathComponent(".hubagents")
    }

    var body: some View {
        Group {
            if !files.isEmpty {
                Section {
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(files, id: \.self) { file in
                                HStack(spacing: 10) {
                                    Text(".hubagents/\(file.name)")
                                        .font(.system(size: 12, design: .monospaced))
                                    Text("\(file.lines) 行").font(.system(size: 11)).foregroundStyle(.secondary)
                                    if let at = file.modified {
                                        Text(at, format: .dateTime.month().day().hour().minute())
                                            .font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("打开") { Self.open(file.url) }
                                        .buttonStyle(.borderless)
                                        .font(.system(size: 11))
                                }
                            }
                            Divider()
                            Text(validity)
                                .font(.system(size: 11))
                                .foregroundStyle(entry.status == .failed ? GuardLight.failedColor : .secondary)
                            HStack(spacing: 12) {
                                GuardCopyForAIButton(
                                    prompt: GuardOnboarding.editPrompt(
                                        project: entry.report?.project ?? entry.name, projectPath: entry.path,
                                        files: files.map(\.name), report: entry.report,
                                        hubagents: GuardStore.hubagentsCommand ?? "hubagents", specPath: GuardStore.specPath),
                                    title: "复制给 AI 修改规范",
                                    help: "复制规则文件位置和当前检查结论，粘贴到这个项目的 Claude 会话里，补上你想改什么，由它按项目约定改 .hubagents/。")
                                Button("在 Finder 中显示") {
                                    NSWorkspace.shared.activateFileViewerSelecting([directory])
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11))
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("规范配置").font(.system(size: 13, weight: .semibold))
                        Text("规则在项目仓库里，跟着 git 评审；改动后下次检查生效").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: entry.checkedAt) { reload() }
        .onChange(of: entry.path) { reload() }
    }

    private var validity: String {
        switch entry.status {
        case .failed: return "检查出错，见上方。配置写错时，那里会给出文件和行号。"
        case .untrusted: return "规则文件改过，等你在上方确认后才会重新检查。"
        default: return entry.report != nil ? "检查器能读懂这份配置。" : "还没检查过。"
        }
    }

    private func reload() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        files = names.filter { $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") }.sorted().map { name in
            let url = directory.appendingPathComponent(name)
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count - (text.hasSuffix("\n") ? 1 : 0)
            let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            return ConfigFile(name: name, lines: lines, modified: modified, url: url)
        }
    }

    /// 交给系统默认编辑器；.yaml 没有关联程序时退回「文本编辑」。
    private static func open(_ url: URL) {
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
