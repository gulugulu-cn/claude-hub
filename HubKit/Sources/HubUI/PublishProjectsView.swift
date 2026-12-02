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
    /// 发布进度抽屉开着没有。开始发布时自动打开，人可以收起来去看别的项目。
    @State private var runDrawerOpen = false

    private var selectedSession: PublishSession? { selection.flatMap { publisher.sessions[$0] } }
    private var selectedRunActive: Bool { (selectedSession?.stage ?? .idle) != .idle }

    private var visibleRepos: [PublishRepo] {
        guard !filter.isEmpty else { return repos }
        return repos.filter { repo in
            repo.name.localizedCaseInsensitiveContains(filter)
                || repo.checkouts.contains { $0.project.name.localizedCaseInsensitiveContains(filter) }
        }
    }

    var body: some View {
        // 抽屉开着时整块换成进度页，而不是盖在发布页上面：底下的分组表单是 AppKit 画的，
        // 叠在下面会把分隔线和行背景透到抽屉上，按钮像被挡住一样。
        ZStack(alignment: .leading) {
            if runDrawerOpen, selectedRunActive, let session = selectedSession, let key = selection {
                runDrawer(session: session, key: key)
                    .transition(.move(edge: .leading))
            } else {
                HStack(spacing: 0) {
                    sidebar
                    Divider()
                    if let repo = repos.first(where: { $0.id == selection }) {
                        RepoPublishDetail(publisher: publisher, projects: projects, repo: repo, openRun: { runDrawerOpen = true })
                            .id(repo.id)
                    } else {
                        PublishStyle.placeholder("shippingbox", "在左边选一个要发布的项目")
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: runDrawerOpen && selectedRunActive)
        .onAppear {
            regroup()
            runDrawerOpen = selectedRunActive
        }
        .onChange(of: projects.projects) { _, _ in regroup() }
        // 点了发布就打开；结束后人点「清理」回到空闲，抽屉跟着收起。
        .onChange(of: selectedRunActive) { _, active in runDrawerOpen = active }
        .onChange(of: selection) { _, _ in runDrawerOpen = selectedRunActive }
    }

    private func runDrawer(session: PublishSession, key: String) -> some View {
        let config = publisher.config(forKey: key)
        return PublishRunDrawer(
            session: session,
            projectName: repos.first { $0.id == key }?.name ?? "",
            approveProblem: publisher.approveProblem(forKey: key),
            deployProblem: publisher.deployProblem(forKey: key),
            targetName: publisher.servers.first { $0.id == config.targetServerID }?.name,
            approve: {
                if session.holds.isEmpty { publisher.approve(key: key) } else { publisher.continueHeld(key: key) }
            },
            deploy: { publisher.deploy(key: key) },
            close: { runDrawerOpen = false }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func regroup() {
        repos = RepoGrouping.group(projects.projects)
        if selection == nil || !repos.contains(where: { $0.id == selection }) {
            selection = (repos.first { publisher.config(forKey: $0.id).targetServerID != nil } ?? repos.first)?.id
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            TextField("搜索", text: $filter)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(selection: $selection) {
                // 五十多个项目里真正要发布的就几个，配好的放最上面，不用每次去翻。
                let configured = visibleRepos.filter { publisher.config(forKey: $0.id).targetServerID != nil }
                let others = visibleRepos.filter { publisher.config(forKey: $0.id).targetServerID == nil }
                if !configured.isEmpty {
                    Section("已配置发布") { ForEach(configured, content: row) }
                }
                Section(configured.isEmpty ? "项目" : "其他项目") { ForEach(others, content: row) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 230)
    }

    private func row(_ repo: PublishRepo) -> some View {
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
    let openRun: () -> Void

    @State private var sourceID = ""
    @State private var snapshot: CheckoutSnapshot?
    @State private var loading = true
    @State private var fetching = false
    @State private var fetchError: String?
    @State private var showSettings = false
    /// 要合并的 PR 号，人填的原文。
    @State private var prText = ""
    /// 按回车就加一，触发一轮马上查（不等防抖）。
    @State private var submitCount = 0
    @State private var skipDebounce = false
    /// 按 PR 号存的检查结果。改输入时只查新出现的号，已经查过的不重查；按回车全部重查。
    @State private var prChecks: [Int: PRCheck] = [:]
    @State private var repoSlug: String?
    @State private var auth: GitHubAuth?
    /// 按格式算出的标签信息。nil = 没配格式，或者当前提交已有标签又不合 PR（不打新标签）。
    @State private var tagState: ReleaseTagger.TagState?
    /// 要打的标签名：预填算出来的下一个，人可以改。
    @State private var tagDraft = ""
    /// 还在问远程有哪些标签。问完之前不让发：号可能还会变。
    @State private var checkingRemoteTags = false
    /// 线上那次发布的提交对应的标签。
    @State private var onlineTag: String?
    /// 已合并的 PR 在不在线上：true 已上线、false 还没上线、没有 = 判断不了（本地没这个提交，或者 Hub 不知道线上是哪个）。
    @State private var prLive: [Int: Bool] = [:]
    /// 当前提交是不是已经在线上（等于或早于线上那个）。
    @State private var headLive: Bool?
    /// 线上那个之后，当前提交上还有几个提交没上线。
    @State private var aheadOfLive: Int?
    /// 已经在线上，人还是点了「仍要重新发布」。改输入就收回。
    @State private var forceRepublish = false
    /// GitHub 上的部署历史，新的在前。
    @State private var history: [GitHubDeployments.Entry] = []
    /// 读不到 GitHub 部署历史的原因。nil = 读到了（或还没读）。
    @State private var historyError: String?
    @State private var historyLoading = false

    private var config: ProjectPublishConfig { publisher.config(forKey: repo.id) }
    /// 这次要打的标签。没配格式时是 nil。
    private var nextTag: String? {
        guard tagState != nil else { return nil }
        let trimmed = tagDraft.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var session: PublishSession? { publisher.sessions[repo.id] }
    private var stage: PublishSession.Stage { session?.stage ?? .idle }
    private var targetServer: PublishServer? { publisher.servers.first { $0.id == config.targetServerID } }
    private var prNumbers: [Int] { ReleaseTagger.parsePRNumbers(prText) }
    /// 真要合的：去掉查过、已经合进目标分支的。没查完的先算要合。
    private var prsToMerge: [Int] { prNumbers.filter { prChecks[$0]?.alreadyMerged != true } }

    /// 线上跑的版本，给人看的名字。
    private var liveLabel: String {
        guard let online else { return "" }
        return online.tag ?? onlineTag ?? String(online.commit.prefix(7))
    }

    /// 线上现在跑的版本：本机记录和 GitHub 部署历史里，目标服务器最近一次上线成功的那个，取较新的。
    /// 只看本机的话，同事从他电脑上发过的这里不知道。
    private var online: LiveVersion? {
        let local = onlineRun.map {
            LiveVersion(commit: $0.commit, tag: $0.tag, server: $0.deployServer ?? "", at: $0.deployedAt ?? $0.startedAt, by: nil)
        }
        let remote = targetServer
            .flatMap { GitHubDeployments.liveByEnvironment(history)[$0.name] }
            .flatMap { entry -> LiveVersion? in
                guard !entry.commit.isEmpty else { return nil }
                let isCommit = entry.ref.count >= 7 && entry.commit.hasPrefix(entry.ref)
                return LiveVersion(commit: entry.commit, tag: isCommit ? nil : entry.ref, server: entry.environment,
                                   at: entry.statusAt ?? entry.createdAt, by: entry.creator)
            }
        guard let remote else { return local }
        guard let local else { return remote }
        // 同一个提交优先用本机的：标签信息更全。
        if local.commit == remote.commit { return local }
        return (remote.at ?? .distantPast) > (local.at ?? .distantPast) ? remote : local
    }

    /// 要发的东西线上已经有了：填的 PR 全都在线上，或者没填 PR、当前提交就是（或早于）线上那个。
    /// 这时再发就是同一个版本重复部署，不给发布按钮。
    private var alreadyLive: Bool {
        guard online != nil else { return false }
        if prNumbers.isEmpty {
            return prText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && headLive == true
        }
        return prNumbers.allSatisfy { prLive[$0] == true }
    }

    private var checkout: PublishRepo.Checkout? {
        repo.checkouts.first { $0.id == sourceID } ?? repo.checkouts.first
    }

    private var sourcePath: String? {
        checkout.map { ProjectKey.key(for: $0.project) }
    }

    var body: some View {
        Form {
            sourceSection
            if stage == .idle {
                publishSection
            } else if let session {
                // 进度和日志在左边的抽屉里；这里只留一行，抽屉收起来时能找回去。
                Section("发布") {
                    HStack(spacing: 8) {
                        if session.stage.isRunning { ProgressView().controlSize(.small) }
                        Text(session.stage.isRunning ? "发布进行中" : "发布停下了，结果和下一步在进度里")
                        Spacer()
                        Button("查看进度", action: openRun)
                    }
                }
            }
            DeployHistorySection(
                entries: history, error: historyError, loading: historyLoading, repoSlug: repoSlug,
                local: checkout.map { PublishRunSummary.deployHistory(project: $0.project.name) } ?? [],
                reload: { Task { await loadHistory() } }
            )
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
        // 发布结束回到空闲时重读：合过 PR、工作区切到了新提交，页面上的「当前版本」不能还是旧的。
        .task(id: "\(sourceID)|\(stage == .idle)") { await reload() }
        // 合并完工作区就换了提交，发布进行中也要更新。
        .onChange(of: session?.mergedPullRequests.count ?? 0) { _, count in
            if count > 0 { Task { await reload() } }
        }
        .task(id: "\(prText)|\(submitCount)") { await inspectPRs() }
        // 合过的 PR 查回来、工作区换了提交、线上换了版本，都要重新判断「是不是已经在线上」。
        .task(id: liveCheckKey) { await checkLive() }
        // 发布结束（回到空闲、或上线有了结论）就重读：刚发的那条要出现在历史里。
        .task(id: "\(sourceID)|\(stage == .idle)|\(session?.stage == .deployed)") { await loadHistory() }
        .task(id: online?.commit ?? "") { await lookUpOnlineTag() }
        .onChange(of: prText) { _, _ in forceRepublish = false }
        // 填没填 PR 也要算进来：当前提交已有标签时不打新标签，但一旦要合 PR 就得打下一个。
        .task(id: "\(config.tagFormat)|\(snapshot?.commit ?? "")|\(prsToMerge.isEmpty)|\(stage == .idle)") { await computeNextTag() }
        .onChange(of: showSettings) { _, open in
            // 可能刚在设置里登录了 GitHub 或换了账号：关掉设置就按新状态重查。
            guard !open, !prNumbers.isEmpty else { return }
            skipDebounce = true
            submitCount += 1
        }
        .sheet(isPresented: $showSettings) {
            PublishSettingsSheet(publisher: publisher, repoID: repo.id, projectName: repo.name, sourcePath: sourcePath)
        }
    }

    // MARK: - 发布来源

    private var sourceSection: some View {
        Section {
            if repo.checkouts.count > 1 {
                Picker("工作区", selection: Binding(
                    get: { sourceID },
                    set: { new in
                        sourceID = new
                        var updated = config
                        updated.sourcePath = repo.checkouts.first { $0.id == new }.map { ProjectKey.key(for: $0.project) }
                        publisher.setConfig(updated, forKey: repo.id)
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
            if let online {
                // 「当前版本」是本地工作区，线上可能落后好几个版本；两个放在一起，不会把本地的当成线上的。
                LabeledContent("线上版本") {
                    HStack(spacing: 6) {
                        Text((online.tag ?? onlineTag).map { "\($0)（\(online.commit.prefix(7))）" } ?? String(online.commit.prefix(7)))
                        if let at = online.at {
                            Text("· \(online.server)").foregroundStyle(.secondary)
                            if let by = online.by, !by.isEmpty { Text("· \(by)").foregroundStyle(.secondary) }
                            Text(at, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .lineLimit(1)
                }
                .help("最近一次上线成功的版本：本机记录和 GitHub 部署历史（团队里谁从 Hub 发的都算）里较新的那个。不用 Hub 发的看不到。")
                // Hub 只知道自己发的。远程出现了更新的标签，多半是有人从别处发过，摆出来别让人误以为线上还是旧的。
                if let newer = tagState?.latest, let liveTag = online.tag ?? onlineTag, newer != liveTag {
                    LabeledContent("") {
                        PublishStyle.status("之后还有 \(newer)，不是从 Hub 发的；线上可能已经是它", color: IslandTheme.waiting)
                    }
                }
            }
            LabeledContent("部署到") {
                HStack(spacing: 8) {
                    if let targetServer, config.remotePath.hasPrefix("/") {
                        Text("\(targetServer.name)（\(targetServer.role.label)）· \(config.remotePath)")
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        PublishStyle.status("还没配", color: IslandTheme.waiting)
                    }
                }
            }
            if let targetServer {
                ServerStatusRows(publisher: publisher, server: targetServer)
            }
        } header: {
            HStack {
                Text(repo.name)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Label("发布设置", systemImage: "gearshape")
                }
                .disabled(stage.isRunning)
            }
        } footer: {
            if snapshot != nil { remoteFooter }
        }
    }

    @ViewBuilder
    private func snapshotRows(_ snapshot: CheckoutSnapshot) -> some View {
        LabeledContent("当前版本") {
            VStack(alignment: .trailing, spacing: 2) {
                Text(currentVersion(snapshot)).lineLimit(1)
                Text("\(snapshot.branch ?? "游离 HEAD") · \(snapshot.subject)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        if snapshot.behindOnline > 0 || snapshot.aheadOfOnline > 0 {
            LabeledContent("线上分支") {
                PublishStyle.status(snapshot.onlineSummary, color: onlineColor(snapshot))
            }
        }
        if snapshot.changeCount > 0 {
            // 发布导出的是提交，不是工作目录。不说清楚的话，人会以为刚改的东西也发出去了。
            PublishStyle.status(
                "有 \(snapshot.changeCount) 处改动还没提交，不会进入发布包", color: IslandTheme.waiting
            )
        }
    }

    private func currentVersion(_ snapshot: CheckoutSnapshot) -> String {
        if let tag = snapshot.tag, snapshot.commitsSinceTag == 0 { return "\(tag)（\(snapshot.shortCommit)）" }
        if let tag = snapshot.tag { return "\(snapshot.shortCommit)（\(tag) 之后 \(snapshot.commitsSinceTag) 个提交）" }
        return snapshot.shortCommit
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
                Text("远程信息来自 \(date.formatted(.relative(presentation: .named)))")
            } else {
                Text("还没有 fetch 过，远程信息可能是旧的")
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
        publisher.refreshLastRuns()
    }

    /// 线上那个提交上挂的标签。线上版本可能来自 GitHub 的记录，读回来之后才知道提交，所以单独跟着提交走。
    private func lookUpOnlineTag() async {
        guard let path = sourcePath, let commit = online?.commit, !commit.isEmpty else {
            onlineTag = nil
            return
        }
        let tags = await Task.detached { ReleaseTagger.tags(pointingAt: commit, repository: path) }.value
        guard !Task.isCancelled else { return }
        // 一个提交可能挂了好几个标签（b70d8b2 上有 167.1 和 169.1）：取规则里最大的那个，不是字母序第一个。
        onlineTag = ReleaseTagger.latestTag(format: config.tagFormat, existing: tags) ?? tags.last
    }

    /// 读 GitHub 上的部署历史。不是 GitHub 仓库、没登录 gh 就说原因，页面照常用本机记录。
    private func loadHistory() async {
        guard let path = sourcePath else { return }
        historyLoading = true
        defer { historyLoading = false }
        let known = repoSlug
        let result = await Task.detached { () -> (String?, Result<[GitHubDeployments.Entry], ReleaseError>?) in
            guard let slug = known ?? GitHubCLI.repoSlug(repository: path) else { return (nil, nil) }
            return (slug, GitHubDeployments.list(repoSlug: slug))
        }.value
        guard !Task.isCancelled else { return }
        if repoSlug == nil { repoSlug = result.0 }
        switch result.1 {
        case nil:
            history = []
            historyError = "origin 不是 github.com，部署历史只记在这台电脑上"
        case .success(let entries):
            history = entries
            historyError = nil
        case .failure(let error):
            historyError = error.message
        }
    }

    /// 这个工作区最近一次上线成功的记录：线上现在跑的版本。
    private var onlineRun: PublishRunSummary? {
        checkout.flatMap { publisher.lastDeployed[$0.project.name] }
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

    // MARK: - 发布

    private var directoryExists: Bool {
        checkout.map { !projects.isMissing($0.project) } ?? false
    }

    /// 合并要往哪个分支合：远程默认分支（origin/release → release）。
    private var baseBranch: String? {
        snapshot?.onlineBranch.map { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : $0 }
    }

    private var publishProblem: String? {
        if let problem = publisher.publishProblem(forKey: repo.id, directoryExists: directoryExists) { return problem }
        if snapshot == nil { return loading ? "正在读取 git 状态" : "这个目录不是 git 仓库，或者还没有提交" }
        // 填了东西却一个号都没认出来：人想合 PR，不能悄悄变成「发布当前版本」。
        if prNumbers.isEmpty, !prText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "没认出 PR 号，写成 321, 322 或粘贴 PR 链接"
        }
        if checkingRemoteTags { return "正在核对远程标签，确认版本号" }
        if let tagState, let problem = tagState.problem(with: tagDraft) { return problem }
        if !prNumbers.isEmpty {
            // gh 要联网查，慢的时候好几秒。查完之前别把「还不知道」说成「找不到」。
            guard let auth else { return "正在检查 GitHub 登录" }
            if repoSlug == nil { return "找不到 GitHub 仓库（origin 不是 github.com）" }
            switch auth {
            case .notInstalled: return "要合并 PR 得先装 gh，到发布设置里看"
            case .loggedOut: return "要合并 PR 得先登录 GitHub，到发布设置里登录"
            case .noPushAccess(let login, let repo): return "\(login) 没有 \(repo) 的写权限"
            case .loggedIn: break
            }
            let pending = prNumbers.filter { prChecks[$0] == nil }
            if !pending.isEmpty { return "正在检查 " + pending.map { "#\($0)" }.joined(separator: "、") }
            // 每个 PR 的问题上面已经逐行列了，这里只说结论，不再重复第一条。
            let bad = prNumbers.filter { prChecks[$0]?.problem != nil }.count
            if bad > 0 { return bad == prNumbers.count ? "这些 PR 都不能合，原因见上面" : "有 \(bad) 个 PR 不能合，原因见上面" }
            if snapshot?.changeCount ?? 0 > 0 { return "工作区有没提交的改动，合并后切不过去" }
        }
        return nil
    }

    /// 配置没齐的问题由设置里解决，按钮旁边直接给入口。
    private var problemOpensSettings: Bool {
        // 等钥匙串授权时配置只是还没读到，去设置里也看不到东西。
        if publisher.vaultState == .pending { return false }
        return publisher.publishProblem(forKey: repo.id, directoryExists: directoryExists) != nil
            || auth == .notInstalled || auth == .loggedOut
    }

    private var publishTitle: String {
        let server = targetServer?.name ?? "服务器"
        if !prsToMerge.isEmpty { return "合并并发布到 \(server)" }
        if let nextTag { return "发布 \(nextTag) 到 \(server)" }
        if let snapshot { return "发布 \(currentVersion(snapshot)) 到 \(server)" }
        return "发布"
    }

    private var publishSection: some View {
        Section {
            TextField("要合并的 PR", text: $prText, prompt: Text("例如 321, 322 或粘贴 PR 链接，填完自动检查；不填就发当前版本"))
                .onSubmit {
                    skipDebounce = true
                    submitCount += 1
                }
                .textFieldStyle(.roundedBorder)
            // 按人填的顺序一行一个，查完一个亮一个；没查完的先占着位置转圈，不让人对着空白干等。
            ForEach(prNumbers, id: \.self) { number in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let check = prChecks[number] {
                        Image(systemName: check.problem == nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(check.problem == nil ? IslandTheme.shell : IslandTheme.danger)
                        Text("#\(number) \(check.info?.title ?? "")").lineLimit(1)
                        Spacer()
                        if let problem = check.problem {
                            Text(problem).font(.caption).foregroundStyle(IslandTheme.danger).lineLimit(2)
                        } else if check.alreadyMerged, prLive[number] == true {
                            Text("已合并，已在线上 \(liveLabel)").font(.caption).foregroundStyle(IslandTheme.shell)
                        } else if check.alreadyMerged, prLive[number] == false {
                            Text("已合并，还没上线").font(.caption).foregroundStyle(IslandTheme.waiting)
                        } else {
                            Text(check.alreadyMerged ? "已合并，跳过" : "可合并").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView().controlSize(.mini)
                        Text("#\(number)").foregroundStyle(.secondary)
                        Spacer()
                        Text(auth == nil ? "等 GitHub 登录检查" : "检查中…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let tagState {
                LabeledContent("将打标签") {
                    HStack(spacing: 8) {
                        // 看着像一段文字时没人想到能改：带个笔的图标，提示语直接说可以改。
                        Image(systemName: "pencil").foregroundStyle(.secondary)
                        TextField("", text: $tagDraft, prompt: Text(tagState.next ?? "标签名"))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .frame(width: 160)
                        if tagDraft != tagState.next, let next = tagState.next {
                            Button("恢复 \(next)") { tagDraft = next }.buttonStyle(.link)
                        }
                    }
                }
                .help("可以直接改。打包成功后才会打，并推到远程。")
                LabeledContent("标签规则") {
                    HStack(spacing: 8) {
                        Text("\(config.tagFormat) · 上一个 \(tagState.latest ?? "无")（含远程）")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("改规则") { showSettings = true }.buttonStyle(.link)
                    }
                }
                .help("{n} 是自动递增的数字：取本地和远程已有标签里最大的号加一。")
            } else if config.tagFormat.isEmpty, snapshot != nil, publisher.vaultState != .pending {
                LabeledContent("标签规则") {
                    HStack(spacing: 8) {
                        Text("没设，发布不打标签").font(.caption).foregroundStyle(.secondary)
                        Button("设置规则") { showSettings = true }.buttonStyle(.link)
                    }
                }
            }
            if alreadyLive, !forceRepublish {
                alreadyLiveRow
            } else {
                HStack(spacing: 12) {
                    if let publishProblem {
                        PublishStyle.status(publishProblem, color: IslandTheme.waiting)
                        if problemOpensSettings {
                            Button("去设置") { showSettings = true }
                        }
                    } else if forceRepublish {
                        PublishStyle.status("线上已经是 \(liveLabel)，这次是重新部署同一个版本", color: IslandTheme.waiting)
                    }
                    Spacer()
                    Button(publishTitle, action: publish)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .modifier(PublishStyle.HoverFeedback())
                        .disabled(publishProblem != nil)
                }
            }
        } header: {
            Text("发布")
        } footer: {
            if !alreadyLive || forceRepublish {
                publishFooter
            }
        }
    }

    private var publishFooter: some View {
        Text(prsToMerge.isEmpty
            ? "点一下就开始：AI 看这次改了什么决定发前端、后端还是都发，然后打包、上传、部署、检查。计划可疑时会停下让你看；替换线上之后出错会自动回滚。会调用模型，产生费用。"
            : "点一下就开始：按顺序合并这些 PR，拉最新代码，AI 决定发哪几块，打包成功后打标签，再上传、部署、检查。PR 有一个不能合就一个都不合。")
    }

    /// 已经在线上时代替发布按钮：说清楚线上是哪个版本，不让人重复部署。
    /// 留一个不起眼的「仍要重新发布」：服务器被人动过、要原样再装一遍时用得上。
    private var alreadyLiveRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(IslandTheme.shell)
                Text(prNumbers.isEmpty ? "当前版本已部署在 \(liveLabel)，不用再发" : "这些 PR 已部署在 \(liveLabel)，不用再发")
                Spacer()
                Button("仍要重新发布…") { forceRepublish = true }
                    .buttonStyle(.link)
                    .help("线上已经是这个版本。只有服务器被改动过、要原样再装一遍时才需要。")
            }
            if !prNumbers.isEmpty, let ahead = aheadOfLive, ahead > 0 {
                Text("工作区当前提交比线上多 \(ahead) 个提交还没上线。要发它们，清空上面的 PR 号再发布。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var liveCheckKey: String {
        let merged = prChecks.values.compactMap { $0.info?.mergeCommit }.sorted().joined(separator: ",")
        return "\(online?.commit ?? "")|\(snapshot?.commit ?? "")|\(merged)"
    }

    /// 拿 Hub 最近一次上线成功的提交，判断当前提交和填的 PR 是不是已经包含在里面（git merge-base --is-ancestor）。
    /// 本地没有的提交判断不了，就当不知道 —— 不能因为没 fetch 就说「已上线」挡住发布。
    private func checkLive() async {
        guard let path = sourcePath, let live = online?.commit, !live.isEmpty, let head = snapshot?.commit else {
            prLive = [:]
            headLive = nil
            aheadOfLive = nil
            return
        }
        let merged = prChecks.values.compactMap { check -> (Int, String)? in
            guard check.alreadyMerged, let commit = check.info?.mergeCommit else { return nil }
            return (check.number, commit)
        }
        let result = await Task.detached { () -> ([Int: Bool], Bool?, Int?) in
            var prs: [Int: Bool] = [:]
            for (number, commit) in merged {
                prs[number] = ReleaseTagger.isIncluded(commit, in: live, repository: path)
            }
            return (
                prs,
                ReleaseTagger.isIncluded(head, in: live, repository: path),
                ReleaseTagger.commitsAhead(of: live, head: head, repository: path)
            )
        }.value
        guard !Task.isCancelled else { return }
        prLive = result.0
        headLive = result.1
        aheadOfLive = result.2
    }

    private func inspectPRs() async {
        let numbers = prNumbers
        guard !numbers.isEmpty, let path = sourcePath else { return }
        let force = skipDebounce
        // 边打字边查太频繁，停一下再查；按了回车就不等，而且全部重查（PR 状态可能刚变）。
        if !force { try? await Task.sleep(for: .milliseconds(600)) }
        skipDebounce = false
        guard !Task.isCancelled else { return }
        if force {
            prChecks = [:]
            auth = nil
        }

        // 登录状态和仓库名查一次就记住：每敲一个字都去问 GitHub 又慢又浪费。
        if auth == nil {
            let result = await Task.detached { () -> (String?, GitHubAuth) in
                let slug = GitHubCLI.repoSlug(repository: path)
                return (slug, GitHubCLI.auth(repoSlug: slug))
            }.value
            guard !Task.isCancelled else { return }
            repoSlug = result.0
            auth = result.1
        }
        guard let slug = repoSlug, case .loggedIn = auth else { return }

        // 几个 PR 一起查，谁先回来谁先显示。输入变了这个任务会被取消，迟到的结果直接丢掉。
        let base = baseBranch ?? "main"
        let todo = numbers.filter { prChecks[$0] == nil }
        await withTaskGroup(of: PRCheck.self) { group in
            for number in todo {
                group.addTask {
                    PRBatch.inspect(numbers: [number], repoSlug: slug, base: base).first
                        ?? PRCheck(number: number, info: nil, problem: "没查到结果")
                }
            }
            for await check in group {
                guard !Task.isCancelled else { return }
                prChecks[check.number] = check
            }
        }
    }

    private func computeNextTag() async {
        let format = config.tagFormat
        guard !format.isEmpty, let path = sourcePath else {
            tagState = nil
            checkingRemoteTags = false
            return
        }
        // 当前提交已经有标签、又不合 PR：发的就是这个标签，不另打。
        // 填的 PR 全都合过了也一样：要发的还是这个提交，再打一个标签就是同一提交两个版本号。
        if prsToMerge.isEmpty, let snapshot, snapshot.tag != nil, snapshot.commitsSinceTag == 0 {
            tagState = nil
            checkingRemoteTags = false
            return
        }
        // 先用本地标签马上算出来，再问远程校正。以前只等远程，要十几秒，
        // 这段时间按钮写着「发布 b70d8b2」，点下去就发了一个不打标签的版本。
        checkingRemoteTags = true
        defer { if !Task.isCancelled { checkingRemoteTags = false } }
        let local = await Task.detached { ReleaseTagger.tagState(format: format, repository: path, includeRemote: false) }.value
        guard !Task.isCancelled else { return }
        apply(local)
        let full = await Task.detached { ReleaseTagger.tagState(format: format, repository: path) }.value
        guard !Task.isCancelled else { return }
        apply(full)
    }

    private func apply(_ state: ReleaseTagger.TagState?) {
        // 人改过的名字不要被重算冲掉；还是旧的预填值（或空）才换成新算出来的。
        if tagDraft.isEmpty || tagDraft == tagState?.next { tagDraft = state?.next ?? "" }
        tagState = state
    }

    private func publish() {
        guard publishProblem == nil, let snapshot, let sourcePath, let checkout else { return }
        let numbers = prNumbers
        var release: PublishSession.ReleaseSteps?
        if let repoSlug = repoSlug ?? GitHubCLI.repoSlug(repository: sourcePath), !numbers.isEmpty || nextTag != nil {
            // 标签说明留空，打标签时按「上个标签以来合进来的所有 PR」写：别人顺手合进 release 的也在里面，
            // 只写这次填的号会让人以为这个版本只有这几个改动。
            release = .init(
                repoSlug: repoSlug, pullRequests: numbers, branch: baseBranch ?? "main",
                tagName: nextTag, tagMessage: ""
            )
        } else if let nextTag {
            release = .init(repoSlug: "", pullRequests: [], branch: baseBranch ?? "main", tagName: nextTag, tagMessage: "")
        }
        publisher.startPublish(
            key: repo.id, projectName: checkout.project.name, sourcePath: sourcePath, snapshot: snapshot,
            release: release, oneClick: true
        )
        prText = ""
        tagDraft = ""
    }
}

/// 发布页上目标服务器的地址和体检结果：发之前看一眼机器在不在、磁盘够不够。
///
/// 体检就是「服务器」页的测试连接（只读命令），这里打开页面时数据超过 10 分钟就自动再查一次。
private struct ServerStatusRows: View {
    @Bindable var publisher: PublisherStore
    let server: PublishServer

    /// 地址栏填的是域名时解析出来的 IP。
    @State private var resolved: [String] = []

    private static let staleAfter: TimeInterval = 10 * 60

    private var health: ServerHealth? { publisher.health(serverID: server.id) }
    private var running: Bool { publisher.connectionStates[server.id] == .running }

    var body: some View {
        LabeledContent("地址") {
            Text(addressText)
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
        }
        LabeledContent("服务器状态") {
            HStack(spacing: 10) {
                status
                if running {
                    ProgressView().controlSize(.small)
                } else if publisher.canTestConnection(serverID: server.id) {
                    Button(health == nil ? "体检" : "刷新") { publisher.testConnection(serverID: server.id) }
                        .help("连上去看负载、内存、磁盘和容器，只跑只读命令")
                }
            }
        }
        .task(id: server.id) { await refresh() }
    }

    private var addressText: String {
        var parts = [server.user.isEmpty ? server.host : "\(server.user)@\(server.host)" + (server.port == 22 ? "" : ":\(server.port)")]
        if !server.hostIsIPAddress, !resolved.isEmpty { parts.append("解析为 " + resolved.joined(separator: "、")) }
        if let inner = health?.primaryAddress, inner != server.host, !resolved.contains(inner) { parts.append("内网 \(inner)") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var status: some View {
        if let health {
            HStack(spacing: 12) {
                if let load = health.load {
                    HealthChip(title: "负载", fraction: health.loadFraction,
                               value: String(format: "%.2f", load) + (health.cpus.map { "/\($0)核" } ?? ""))
                }
                if let fraction = health.memoryFraction {
                    HealthChip(title: "内存", fraction: fraction, value: "\(Int(fraction * 100))%")
                }
                if let percent = health.diskUsedPercent {
                    HealthChip(title: "磁盘", fraction: health.diskFraction, value: "\(percent)%" + (health.diskFreeKB.map {
                        " 剩" + ByteCountFormatter.string(fromByteCount: Int64($0) * 1024, countStyle: .file)
                    } ?? ""))
                }
                if let containers = health.containers {
                    Text("\(containers) 个容器").foregroundStyle(.secondary)
                }
                if let checked = publisher.healthCheckedAt[server.id] {
                    Text(checked, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .lineLimit(1)
        } else if running {
            Text("正在体检…").foregroundStyle(.secondary)
        } else if case .finished(let outcome) = publisher.connectionStates[server.id] {
            PublishStyle.status(Self.describe(outcome), color: IslandTheme.danger)
        } else if !publisher.canTestConnection(serverID: server.id) {
            Text("到「服务器」页选好 Key、固定指纹后才能体检").foregroundStyle(.secondary)
        }
    }

    private static func describe(_ outcome: SSHConnectionTest.Outcome) -> String {
        switch outcome {
        case .connected: return ""
        case .hostKeyChanged: return "服务器指纹变了，已拒绝连接"
        case .keyRejected: return "服务器不接受这把 Key"
        case .unreachable(let reason): return "连不上：\(reason)"
        case .failed(let reason): return "体检失败：\(reason)"
        }
    }

    private func refresh() async {
        let host = server.host
        if !server.hostIsIPAddress, !host.isEmpty {
            resolved = await Task.detached { PublishServer.resolve(host) }.value
        } else {
            resolved = []
        }
        let checked = publisher.healthCheckedAt[server.id]
        let stale = checked.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? true
        if stale, publisher.canTestConnection(serverID: server.id) {
            publisher.testConnection(serverID: server.id)
        }
    }
}

/// 一项体检数值，前面一个小色条：绿 / 黄（≥70%）/ 红（≥90%）。
private struct HealthChip: View {
    let title: String
    let fraction: Double?
    let value: String

    var body: some View {
        HStack(spacing: 5) {
            if let fraction {
                Capsule().fill(.quaternary).frame(width: 28, height: 5)
                    .overlay(alignment: .leading) {
                        Capsule().fill(color(fraction)).frame(width: 28 * min(max(fraction, 0.04), 1), height: 5)
                    }
            }
            Text("\(title) \(value)").monospacedDigit()
        }
    }

    private func color(_ fraction: Double) -> Color {
        fraction >= 0.9 ? IslandTheme.danger : fraction >= 0.7 ? IslandTheme.waiting : IslandTheme.shell
    }
}

/// 线上跑的版本，不管是从本机记录还是 GitHub 部署历史得来的。
private struct LiveVersion: Equatable {
    var commit: String
    var tag: String?
    var server: String
    var at: Date?
    /// 谁发的（GitHub 登录名）。本机记录没有。
    var by: String?
}

/// 部署历史：GitHub 上团队所有人从 Hub 发的记录。不是 GitHub 仓库、或者读不到时退回本机记录。
private struct DeployHistorySection: View {
    let entries: [GitHubDeployments.Entry]
    let error: String?
    let loading: Bool
    let repoSlug: String?
    let local: [PublishRunSummary]
    let reload: () -> Void

    @State private var expanded = false
    private static let collapsedCount = 5

    private var usesLocal: Bool { error != nil }

    var body: some View {
        Section {
            if usesLocal {
                if let error { PublishStyle.status("读不到 GitHub 部署历史：\(error)。下面是这台电脑上的记录", color: IslandTheme.waiting) }
                if local.isEmpty {
                    Text("这台电脑还没有上线记录").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(visible(local).enumerated()), id: \.offset) { _, run in localRow(run) }
                    moreButton(total: local.count)
                }
            } else if entries.isEmpty {
                Text(loading ? "正在读 GitHub 上的部署历史…" : "GitHub 上还没有部署记录。之后从 Hub 上线会自动记在这里，团队里每个人都看得到。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visible(entries)) { entry in row(entry) }
                moreButton(total: entries.count)
            }
        } header: {
            HStack(spacing: 8) {
                Text("部署历史")
                if loading { ProgressView().controlSize(.mini) }
                Spacer()
                if let repoSlug, let url = URL(string: "https://github.com/\(repoSlug)/deployments") {
                    Link("在 GitHub 上看", destination: url).font(.caption)
                }
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(loading)
                .help("重新读部署历史")
            }
        } footer: {
            if !usesLocal {
                Text("每次上线记一条到 GitHub 的 Deployments，版本内容写在标签的 Release 里。只记服务器名，不记 IP 和路径。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func visible<T>(_ items: [T]) -> ArraySlice<T> {
        expanded ? items[...] : items.prefix(Self.collapsedCount)
    }

    @ViewBuilder
    private func moreButton(total: Int) -> some View {
        if total > Self.collapsedCount {
            Button(expanded ? "收起" : "显示全部 \(total) 条") { expanded.toggle() }
                .buttonStyle(.link)
        }
    }

    private func row(_ entry: GitHubDeployments.Entry) -> some View {
        let (label, color) = Self.state(entry.state)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(entry.ref).font(.body.monospacedDigit().weight(.medium))
                Text(entry.shortCommit).font(.caption.monospaced()).foregroundStyle(.tertiary)
                PublishStyle.status(label, color: color)
                Spacer()
                Text(entry.environment).foregroundStyle(.secondary)
                if !entry.creator.isEmpty { Text("· \(entry.creator)").foregroundStyle(.secondary) }
                if let at = entry.statusAt ?? entry.createdAt {
                    Text(at, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .lineLimit(1)
            let detail = entry.detail
            if !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(detail)
            }
        }
    }

    private func localRow(_ run: PublishRunSummary) -> some View {
        let ok = run.deployed
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(run.tag ?? String(run.commit.prefix(7))).font(.body.monospacedDigit().weight(.medium))
                PublishStyle.status(ok ? "成功" : "没上成", color: ok ? IslandTheme.shell : IslandTheme.waiting)
                Spacer()
                Text(run.deployServer ?? "").foregroundStyle(.secondary)
                if let at = run.deployedAt ?? run.startedAt {
                    Text(at, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .lineLimit(1)
            if let result = run.deployResult {
                Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(result)
            }
        }
    }

    /// GitHub 的状态 → 给人看的字和颜色。
    static func state(_ state: String?) -> (String, Color) {
        switch state {
        case "SUCCESS": return ("线上", IslandTheme.shell)
        case "INACTIVE": return ("成功，已被替换", .secondary)
        case "FAILURE": return ("没上成", IslandTheme.waiting)
        case "ERROR": return ("出错，要人看", .red)
        case "IN_PROGRESS", "PENDING", "QUEUED": return ("进行中", .blue)
        default: return ("没有结果", .secondary)
        }
    }
}
