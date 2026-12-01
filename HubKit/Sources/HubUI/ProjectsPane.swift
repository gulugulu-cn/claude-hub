import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

struct ProjectsPane: View {
    let projects: ProjectStore
    let store: SessionStore
    let git: GitAccountStore
    let closedSessions: ClosedSessionStore
    let secrets: SharedSecretStore
    let onLaunch: (Project, LaunchMode) -> Void

    @State private var search = ""
    @State private var showNewProject = false
    @State private var showClone = false
    /// 「添加目录」没能落盘时的说明。nil = 不弹。
    @State private var addFailureMessage: String?

    private var filtered: [Project] {
        let base: [Project]
        if search.isEmpty {
            base = projects.projects
        } else {
            let needle = search.lowercased()
            base = projects.projects.filter {
                $0.name.lowercased().contains(needle)
                    || $0.path.lowercased().contains(needle)
                    || $0.aliases.contains { $0.lowercased().contains(needle) }
                    || ($0.description?.lowercased().contains(needle) ?? false)
            }
        }
        // 置顶 > 正在开发 > 最近提交 > 名字。38 个项目按 yaml 顺序排的话，
        // 找一个要翻半屏 —— 而人真正会回去的就是在跑的和最近动过的那几个。
        return ProjectOrdering.rank(
            base,
            pinned: projects.pinned,
            runningCount: { runningCount($0) },
            lastCommitAt: { projects.git(for: $0)?.lastCommitAt }
        )
    }

    /// 这个项目下有没有正在跑的会话。
    private func runningCount(_ project: Project) -> Int {
        sessions(of: project).count
    }

    /// 其中有多少是「终端已经关了、进程还在后台跑」的。
    private func detachedCount(_ project: Project) -> Int {
        sessions(of: project).count { store.detachedSessionIds.contains($0.sessionId) }
    }

    private func sessions(of project: Project) -> [AgentSession] {
        let root = project.expandedPath
        return store.sessions.filter { $0.cwd == root || $0.cwd.hasPrefix(root + "/") }
    }

    /// 选一个已有目录登记成项目。
    ///
    /// **只登记，不创建、不改动目录本身。**「新建」是另一个按钮。
    private func addExistingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        panel.message = "选择要加入清单的项目目录（不限于 git 仓库）"
        panel.directoryURL = URL(
            fileURLWithPath: NSString(string: "~/Documents/code").expandingTildeInPath
        )
        guard panel.runModal() == .OK else { return }
        // **失败必须说出来。** 这里曾经把返回值整个丢掉：全新安装时
        // projects.yaml 还不存在，写入静默落空，用户看到的是
        // "点了确认、列表毫无变化、没有任何提示"（issue #1）。
        let failed = panel.urls.filter { !projects.addExisting(path: $0.path) }
        guard !failed.isEmpty else { return }
        let target = (projects.sourceURL ?? projects.writeTargetURL)?.path
            ?? "（找不到 projects.yaml）"
        addFailureMessage = "这些目录没能加进清单："
            + failed.map(\.lastPathComponent).joined(separator: "、")
            + "。\n\n可能已经在清单里，或者数据文件写入失败。\n当前数据文件：\(target)"
    }

    /// 这一行的菜单内容。▶ 按钮和右键共用。
    private func menuItems(for project: Project) -> [RowMenu.Item?] {
        ProjectMenu.items(
            isPinned: projects.isPinned(project),
            resumable: runningCount(project) == 0
                ? closedSessions.latest(forProject: project.expandedPath)
                : nil,
            isMissing: projects.isMissing(project),
            onLaunch: { onLaunch(project, $0) },
            onTogglePin: { projects.togglePin(project) },
            onRemove: { projects.remove([project]) },
            onCopySecretPath: secrets.groups(for: project).isEmpty ? nil : {
                Clipboard.copy(secrets.envFilePath(for: project))
            }
        )
    }

    /// 一行的会话说明。
    ///
    /// **全部会话都断开时不能只写「N 个会话」** —— 用户已经把窗口关了，
    /// 看到一个亮着的蓝点只会认为界面在撒谎（实机上就是这么被指出来的）。
    /// 真相是进程还在跑，得原样说出来。
    static func sessionSummary(running: Int, detached: Int) -> String? {
        guard running > 0 else { return nil }
        if detached == 0 { return "\(running) 个会话" }
        if detached == running {
            return running == 1 ? "1 个会话 · 终端已关" : "\(running) 个会话 · 终端都已关"
        }
        return "\(running) 个会话 · \(detached) 个终端已关"
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "项目", subtitle: "\(projects.projects.count) 个项目")

            HStack(spacing: 10) {
                TextField("搜索项目…", text: $search)
                    .textFieldStyle(.roundedBorder)
                Button {
                    showNewProject = true
                } label: {
                    Label("新建", systemImage: "plus")
                }
                Button {
                    showClone = true
                } label: {
                    Label("克隆", systemImage: "arrow.down.circle")
                }
                Button {
                    projects.scan()
                } label: {
                    Label("扫描", systemImage: "arrow.clockwise")
                }
                .disabled(projects.isScanning)
                // 扫描只认有 .git 的目录 —— monorepo 里的子目录、还没 git init
                // 的目录永远扫不进来（实机 40 条里有 7 条是这种）。
                // 这是"能加载进去"真正缺的那个入口。
                Button {
                    addExistingDirectory()
                } label: {
                    Label("添加目录", systemImage: "folder.badge.plus")
                }
                if !projects.missingProjects.isEmpty {
                    Button(role: .destructive) {
                        projects.remove(projects.missingProjects)
                    } label: {
                        Label(
                            "清理失效 \(projects.missingProjects.count)",
                            systemImage: "trash"
                        )
                    }
                    .help("这些项目的目录已经不在了。只从清单里移除，不动磁盘上的任何文件。")
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .sheet(isPresented: $showNewProject) {
                NewProjectSheet(projects: projects)
            }
            .sheet(isPresented: $showClone) {
                CloneProjectSheet(projects: projects, git: git)
            }

            if projects.projects.isEmpty {
                emptyState
                Spacer()
            }

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(filtered) { project in
                        Card {
                            HStack(spacing: 12) {
                                // 全断开时用空心点：一眼能和「真的在跑」区分开，
                                // 又不至于和「没有会话」混成一样。
                                SessionDot(
                                    running: runningCount(project),
                                    detached: detachedCount(project)
                                )

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(project.name)
                                            .font(.system(size: 14, weight: .semibold,
                                                          design: .rounded))
                                        if projects.isPinned(project) {
                                            Image(systemName: "pin.fill")
                                                .font(.system(size: 9))
                                                .foregroundStyle(.secondary)
                                                .rotationEffect(.degrees(45))
                                        }
                                        if projects.isMissing(project) {
                                            Label("目录已不存在", systemImage:
                                                    "exclamationmark.triangle.fill")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(IslandTheme.waiting)
                                        }
                                        if let summary = Self.sessionSummary(
                                            running: runningCount(project),
                                            detached: detachedCount(project)
                                        ) {
                                            Text(summary)
                                                .font(.system(size: 10))
                                                .foregroundStyle(
                                                    detachedCount(project) == runningCount(project)
                                                        ? Color.secondary : IslandTheme.busy
                                                )
                                        }
                                    }
                                    if let description = project.description {
                                        Text(description)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                    }
                                    // 「关窗即结束」只有在还能接回来时才成立。
                                    // 藏在 ▶ 菜单第三层的入口等于没有 ——
                                    // 用户关掉窗口后第一眼看的就是这一行。
                                    if runningCount(project) == 0,
                                       let last = closedSessions.latest(forProject:
                                            project.expandedPath) {
                                        Button {
                                            onLaunch(project, .resumeSession)
                                        } label: {
                                            Label(
                                                "接着上次（\(RelativeTime.short(from: last.endedAt))前结束）",
                                                systemImage: "arrow.uturn.backward.circle"
                                            )
                                            .font(.system(size: 11))
                                        }
                                        .buttonStyle(.link)
                                        .help("恢复 \(last.name)，接着上次的上下文往下走")
                                    }
                                    Text(project.path)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .strikethrough(projects.isMissing(project))
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }

                                Spacer(minLength: 8)
                                GitChip(info: projects.git(for: project))

                                Menu {
                                    // 和右键、和岛上那份是同一批菜单项。
                                    // 各写一遍必然漂移，见 ProjectMenu 的说明。
                                    let items = menuItems(for: project)
                                    ForEach(items.indices, id: \.self) { index in
                                        if let item = items[index] {
                                            Button(item.title, action: item.action)
                                        } else {
                                            Divider()
                                        }
                                    }
                                } label: {
                                    Image(systemName: "play.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                            }
                            // 右键整行 = 同一个菜单。每次都得瞄准行尾那个小按钮
                            // 才能选开法，是这一版之前最鸡肋的地方。
                            .overlay(RightClickCatcher {
                                RowMenu.present(menuItems(for: project))
                            })
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .alert(
            "没能添加目录",
            isPresented: Binding(
                get: { addFailureMessage != nil },
                set: { if !$0 { addFailureMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(addFailureMessage ?? "")
        }
    }

    /// 一个项目都没有时的空状态。
    ///
    /// **必须说清楚在读哪个文件。** 这次的事故是 app 读的 projects.yaml 和
    /// 脚本维护的那份不是同一个，而界面上只有一个孤零零的"0 个项目"，
    /// 完全没有线索。空状态要给出路径、原因和下一步动作。
    private var emptyState: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label("没有读到项目", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(IslandTheme.waiting)

                if let diagnostic = projects.loadDiagnostic {
                    Text(diagnostic)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("数据文件")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text(projects.sourceURL?.path ?? "（找不到 projects.yaml）")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    if let url = projects.sourceURL {
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    Button("重新加载") { projects.load() }
                    Button("扫描 ~/Documents/code") { projects.scan() }
                        .disabled(projects.isScanning)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
    }
}
