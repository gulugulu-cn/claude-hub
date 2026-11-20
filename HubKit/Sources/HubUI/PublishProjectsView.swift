import AppKit
import HubProjects
import HubPublisher
import SwiftUI

/// 选仓库，看清要发的是哪个提交，配好怎么发，然后让 AI 出计划、打包。
struct PublishProjectsView: View {
    @Bindable var publisher: PublisherStore
    @Bindable var projects: ProjectStore

    @Binding var selection: String?
    @State private var filter = ""
    /// 分组要读每个项目的 `.git`，不能每次重绘都算一遍。
    @State private var repos: [PublishRepo] = []

    private var visibleRepos: [PublishRepo] {
        guard !filter.isEmpty else { return repos }
        return repos.filter { repo in
            repo.name.localizedCaseInsensitiveContains(filter)
                || repo.checkouts.contains { $0.project.name.localizedCaseInsensitiveContains(filter) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            if let repo = repos.first(where: { $0.id == selection }) {
                RepoPublishDetail(publisher: publisher, projects: projects, repo: repo)
                    .id(repo.id)
            } else {
                PublishStyle.placeholder("shippingbox", "在左边选一个要发布的项目")
            }
        }
        .onAppear(perform: regroup)
        .onChange(of: projects.projects) { _, _ in regroup() }
    }

    private func regroup() {
        repos = RepoGrouping.group(projects.projects)
        if selection == nil || !repos.contains(where: { $0.id == selection }) {
            selection = repos.first?.id
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            TextField("搜索", text: $filter)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(selection: $selection) {
                ForEach(visibleRepos) { repo in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.name).lineLimit(1)
                        Text(caption(for: repo))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)
                    .tag(repo.id)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 230)
    }

    /// worktree 并进了仓库，这里说明有几个，免得以为项目不见了。
    private func caption(for repo: PublishRepo) -> String {
        if repo.checkouts.count > 1 { return "\(repo.checkouts.count) 个工作区" }
        guard let project = repo.checkouts.first?.project else { return "" }
        // 登记过但目录已经删了的（清掉的 worktree）和「不是 git 仓库」是两回事。
        if projects.isMissing(project) { return "目录不存在" }
        return projects.git(for: project)?.branch ?? "不是 git 仓库"
    }
}

private struct RepoPublishDetail: View {
    @Bindable var publisher: PublisherStore
    let projects: ProjectStore
    let repo: PublishRepo

    @State private var sourceID = ""
    @State private var snapshot: CheckoutSnapshot?
    @State private var loading = true
    @State private var fetching = false
    @State private var fetchError: String?

    private var config: ProjectPublishConfig { publisher.config(forKey: repo.id) }
    private var session: PublishSession? { publisher.sessions[repo.id] }
    private var stage: PublishSession.Stage { session?.stage ?? .idle }

    private var checkout: PublishRepo.Checkout? {
        repo.checkouts.first { $0.id == sourceID } ?? repo.checkouts.first
    }

    private var sourcePath: String? {
        checkout.map { ProjectKey.key(for: $0.project) }
    }

    private func binding<Value>(_ path: WritableKeyPath<ProjectPublishConfig, Value>) -> Binding<Value> {
        Binding(
            get: { config[keyPath: path] },
            set: { new in
                var updated = config
                updated[keyPath: path] = new
                publisher.setConfig(updated, forKey: repo.id)
            }
        )
    }

    var body: some View {
        Form {
            sourceSection
            if stage == .idle {
                settingsSection
                startSection
            } else if let session {
                PublishRunSections(session: session)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            let saved = repo.checkouts.first { ProjectKey.key(for: $0.project) == config.sourcePath }
            sourceID = (saved ?? repo.checkouts.first)?.id ?? ""
        }
        .task(id: sourceID) { await reload() }
    }

    // MARK: - 发布来源

    private var sourceSection: some View {
        Section {
            if repo.checkouts.count > 1 {
                Picker("工作区", selection: Binding(
                    get: { sourceID },
                    set: { new in
                        sourceID = new
                        binding(\.sourcePath).wrappedValue = repo.checkouts
                            .first { $0.id == new }
                            .map { ProjectKey.key(for: $0.project) }
                    }
                )) {
                    ForEach(repo.checkouts) { checkout in
                        Text(checkout.isMain ? "\(checkout.project.name)（主目录）" : checkout.project.name)
                            .tag(checkout.id)
                    }
                }
                .disabled(stage != .idle)
            }
            if let snapshot {
                snapshotRows(snapshot)
            } else if loading {
                LabeledContent("状态") { ProgressView().controlSize(.small) }
            } else {
                LabeledContent("状态", value: "不是 git 仓库，或者还没有提交")
            }
        } header: {
            Text(repo.name)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
        } footer: {
            if snapshot != nil { remoteFooter }
        }
    }

    @ViewBuilder
    private func snapshotRows(_ snapshot: CheckoutSnapshot) -> some View {
        LabeledContent("分支") {
            Text(snapshot.branch ?? "游离 HEAD").font(.system(.body, design: .monospaced))
        }
        LabeledContent("提交") {
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(snapshot.shortCommit)  \(snapshot.subject)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let date = snapshot.committedAt {
                    Text(date.formatted(.relative(presentation: .named)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        LabeledContent("线上分支") {
            PublishStyle.status(snapshot.onlineSummary, color: onlineColor(snapshot))
        }
        // 上游就是线上分支且已同步时，这一行和上一行说的是同一件事。
        if snapshot.upstream != snapshot.onlineBranch || snapshot.unpushed > 0 || snapshot.unpulled > 0 {
            LabeledContent("远程同步", value: snapshot.pushSummary)
        }
        LabeledContent("版本", value: snapshot.versionSummary)
        if snapshot.changeCount > 0 {
            // 发布导出的是提交，不是工作目录。不说清楚的话，人会以为刚改的东西也发出去了。
            PublishStyle.status(
                "有 \(snapshot.changeCount) 处改动还没提交，不会进入发布包", color: IslandTheme.waiting
            )
        }
    }

    private func onlineColor(_ snapshot: CheckoutSnapshot) -> Color {
        guard snapshot.onlineBranch != nil else { return IslandTheme.idle }
        if snapshot.aheadOfOnline == 0, snapshot.behindOnline == 0 { return IslandTheme.shell }
        return snapshot.behindOnline > 0 ? IslandTheme.waiting : IslandTheme.busy
    }

    private var remoteFooter: some View {
        HStack(spacing: 8) {
            if let fetchError {
                Text("更新失败：\(fetchError)").foregroundStyle(IslandTheme.danger)
            } else if let date = snapshot?.remoteCheckedAt {
                Text("线上分支的信息来自 \(date.formatted(.relative(presentation: .named)))的 git fetch")
            } else {
                Text("还没有 fetch 过，线上分支的信息可能是旧的")
            }
            Spacer()
            if fetching { ProgressView().controlSize(.small) }
            Button("更新", action: fetch).disabled(fetching)
        }
    }

    private func reload() async {
        guard let path = sourcePath else {
            loading = false
            return
        }
        loading = true
        let collected = await Task.detached { GitSnapshot.collect(at: path) }.value
        // 等的时候切走了，这份结果说的是上一个工作区。
        guard path == sourcePath else { return }
        snapshot = collected
        loading = false
    }

    private func fetch() {
        guard let path = sourcePath, !fetching else { return }
        fetching = true
        Task {
            fetchError = await Task.detached { GitSnapshot.fetch(at: path) }.value
            fetching = false
            await reload()
        }
    }

    // MARK: - 怎么发

    private var settingsSection: some View {
        Section {
            Picker("AI 引擎", selection: binding(\.engine)) {
                Text("Claude Code").tag(AgentEngine.claude)
                Text("Codex").tag(AgentEngine.codex)
            }
            Picker("打包方式", selection: binding(\.buildMode)) {
                ForEach(BuildMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if config.buildMode == .remote {
                serverPicker("构建机", servers: publisher.buildServers, selection: binding(\.buildServerID))
            }
            serverPicker("部署到", servers: publisher.servers, selection: binding(\.targetServerID))
            CommitField(title: "部署目录", prompt: "服务器上的绝对路径，例如 /srv/app", value: config.remotePath) {
                binding(\.remotePath).wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            CommitField(title: "健康检查", prompt: "可选，例如 https://example.com/health", value: config.healthCheckURL) {
                binding(\.healthCheckURL).wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            CommitField(title: "部署说明", prompt: "可选：启动命令、容器名、注意事项", value: config.notes, multiline: true) {
                binding(\.notes).wrappedValue = $0
            }
        } header: {
            Text("怎么发")
        } footer: {
            Text("部署说明会交给 AI。不要写密码。")
        }
    }

    @ViewBuilder
    private func serverPicker(_ title: String, servers: [PublishServer], selection: Binding<UUID?>) -> some View {
        if servers.isEmpty {
            LabeledContent(title, value: "先到「服务器」页添加")
        } else {
            Picker(title, selection: selection) {
                Text("未选择").tag(UUID?.none)
                ForEach(servers) { server in
                    Text("\(server.name)（\(server.role.label)）").tag(UUID?.some(server.id))
                }
            }
        }
    }

    // MARK: - 开始

    private var directoryExists: Bool {
        checkout.map { !projects.isMissing($0.project) } ?? false
    }

    private var startProblem: String? {
        if let problem = publisher.startProblem(forKey: repo.id, directoryExists: directoryExists) { return problem }
        if snapshot == nil { return loading ? "正在读取 git 状态" : "这个目录不是 git 仓库，或者还没有提交" }
        return nil
    }

    private var startSection: some View {
        Section {
            HStack(spacing: 12) {
                if let startProblem {
                    PublishStyle.status(startProblem, color: IslandTheme.waiting)
                } else {
                    Text("AI 先读代码出计划，你确认后才会执行。").foregroundStyle(.secondary)
                }
                Spacer()
                Button("生成发布计划", action: start)
                    .buttonStyle(.borderedProminent)
                    .disabled(startProblem != nil)
            }
        } footer: {
            Text(startFooter)
        }
    }

    /// 部署还没接上，如实说，并且把到时要补的配置先列出来。
    private var startFooter: String {
        let pending = publisher.readiness(forKey: repo.id, directoryExists: directoryExists)
            .filter { !$0.requiredForBuild && !$0.passed }
            .compactMap(\.problem)
        var text = "会调用模型，产生费用。目前做到打包出产物为止，不会连接服务器，部署还在开发中。"
        if !pending.isEmpty { text += "部署前还要：" + pending.joined(separator: "；") + "。" }
        return text
    }

    private func start() {
        guard let snapshot, let sourcePath, let checkout else { return }
        publisher.startPublish(
            key: repo.id, projectName: checkout.project.name, sourcePath: sourcePath, snapshot: snapshot
        )
    }
}

/// 一次发布的进度、计划、产物和日志。
private struct PublishRunSections: View {
    let session: PublishSession

    var body: some View {
        progressSection
        if let plan = session.plan { planSection(plan) }
        if !session.artifacts.isEmpty { artifactsSection }
        logSection
    }

    // MARK: - 进度

    private var progressSection: some View {
        Section {
            if let current = stepIndex {
                StageTrack(current: current, running: session.stage.isRunning)
            }
            if let snapshot = session.snapshot {
                LabeledContent("发布内容", value: "\(snapshot.branch ?? "游离 HEAD") · \(snapshot.shortCommit)")
            }
            if !session.toolchains.isEmpty {
                LabeledContent("沙盒里的工具", value: session.toolchains.map(\.name).joined(separator: "、"))
            }
            if session.costUSD > 0 {
                LabeledContent("模型费用", value: String(format: "约 $%.2f", session.costUSD))
            }
            if case .failed(let reason) = session.stage {
                PublishStyle.problem(reason)
            }
            // 确认按钮是灰的时候，原因必须就在按钮旁边，不能让人滚到下面的计划里去找。
            if session.stage == .awaitingApproval, let plan = session.plan, !plan.canBuild {
                PublishStyle.problem(
                    plan.blockers.isEmpty
                        ? "计划里没有打包步骤，没法执行。"
                        : "AI 认为现在发不了：" + plan.blockers.joined(separator: "；")
                )
            }
            if session.stage == .succeeded, !session.buildNotes.isEmpty {
                Text(session.buildNotes).foregroundStyle(.secondary)
            }
            actions
        } header: {
            Text(title)
        }
    }

    private var title: String {
        switch session.stage {
        case .idle: return ""
        case .exporting: return "正在导出源码"
        case .planning: return "AI 正在写计划"
        case .awaitingApproval: return "等你确认计划"
        case .building: return "正在打包"
        case .succeeded: return "打包完成"
        case .failed: return "没有完成"
        case .cancelled: return "已取消"
        }
    }

    private var stepIndex: Int? {
        switch session.stage {
        case .exporting: return 0
        case .planning: return 1
        case .awaitingApproval: return 2
        case .building: return 3
        case .succeeded: return 4
        case .idle, .failed, .cancelled: return nil
        }
    }

    private var actions: some View {
        HStack {
            Spacer()
            switch session.stage {
            case .exporting, .planning, .building:
                Button("取消") { session.cancel() }
            case .awaitingApproval:
                Button("放弃") { session.discard() }
                Button("确认，开始打包") { session.approve() }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.plan?.canBuild != true)
            case .succeeded:
                Button("清理并重来") { session.discard() }
                Button("在 Finder 中显示产物") {
                    if let directory = session.outputDirectory {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
                    }
                }
                .buttonStyle(.borderedProminent)
            case .failed, .cancelled:
                Button("清理并重来") { session.discard() }
            case .idle:
                EmptyView()
            }
        }
    }

    // MARK: - 计划

    private func planSection(_ plan: PublishPlan) -> some View {
        Section("计划") {
            if !plan.summary.isEmpty {
                Text(plan.summary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(plan.blockers, id: \.self) { blocker in
                Label(blocker, systemImage: "xmark.octagon").foregroundStyle(IslandTheme.danger)
            }
            steps(plan.build, title: "打包步骤", dimmed: false)
            if !plan.artifacts.isEmpty {
                LabeledContent("产物", value: plan.artifacts.joined(separator: "、"))
            }
            // 这一版不执行部署步骤。照样显示：人确认的是整份计划，而且能提前看出 AI 理解得对不对。
            steps(plan.deploy, title: "部署步骤（这一版不会执行）", dimmed: true)
            ForEach(plan.risks, id: \.self) { risk in
                Label(risk, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func steps(_ steps: [PublishPlan.Step], title: String, dimmed: Bool) -> some View {
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(index + 1). \(step.title)")
                        if !step.command.isEmpty {
                            Text(step.command)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .opacity(dimmed ? 0.6 : 1)
        }
    }

    // MARK: - 产物

    private var artifactsSection: some View {
        Section {
            ForEach(session.artifacts.prefix(30)) { artifact in
                LabeledContent(artifact.path) {
                    Text("\(ByteCountFormatter.string(fromByteCount: artifact.size, countStyle: .file)) · \(artifact.sha256.prefix(12))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help("SHA-256 \(artifact.sha256)")
                }
            }
            if session.artifacts.count > 30 {
                Text("还有 \(session.artifacts.count - 30) 个文件").foregroundStyle(.secondary)
            }
        } header: {
            Text("产物")
        } footer: {
            Text("大小和校验值是 App 在沙盒外算的。重启 App 一天后，或点「清理并重来」，产物会被删除。")
        }
    }

    // MARK: - 日志

    private var logSection: some View {
        Section("日志") {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(session.log) { line in
                            logText(line).id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 220)
                .onChange(of: session.log.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private func logText(_ line: PublishSession.LogLine) -> some View {
        switch line.kind {
        case .command:
            Text("$ \(line.text)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        case .output:
            Text(line.text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(14)
                .textSelection(.enabled)
        case .message:
            Text(line.text).font(.callout).textSelection(.enabled)
        case .tool, .info:
            Text(line.text).font(.caption).foregroundStyle(.secondary)
        case .error:
            Text(line.text).font(.caption).foregroundStyle(IslandTheme.danger).textSelection(.enabled)
        }
    }
}

/// 导出 → 计划 → 确认 → 打包。一眼看出走到哪了、后面还有什么。
private struct StageTrack: View {
    let current: Int
    let running: Bool

    private let steps = ["导出", "计划", "确认", "打包"]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                HStack(spacing: 5) {
                    marker(index)
                    Text(title).foregroundStyle(index <= current ? .primary : .tertiary)
                }
                if index < steps.count - 1 {
                    Rectangle().fill(.quaternary).frame(height: 1)
                }
            }
        }
    }

    @ViewBuilder
    private func marker(_ index: Int) -> some View {
        if index < current {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(IslandTheme.shell)
        } else if index == current, running {
            ProgressView().controlSize(.small)
        } else if index == current {
            Image(systemName: "circle.inset.filled").foregroundStyle(IslandTheme.busy)
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}

/// 「改完才提交」的表单输入框：回车或失焦才保存，值没变不保存。
/// 每敲一个字就写一次加密库没有必要。
private struct CommitField: View {
    let title: String
    let prompt: String
    let value: String
    var multiline = false
    var onCommit: (String) -> Void

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            TextField("", text: $draft, prompt: Text(prompt), axis: multiline ? .vertical : .horizontal)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .lineLimit(multiline ? 2...8 : 1...1)
                .frame(maxWidth: 320)
                .focused($focused)
                .onSubmit(commit)
        }
        .onAppear { draft = value }
        .onChange(of: value) { _, new in if !focused { draft = new } }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
        .onDisappear(perform: commit)
    }
    private func commit() {
        guard draft != value else { return }
        onCommit(draft)
    }
}
