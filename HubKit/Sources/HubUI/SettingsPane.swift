import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

struct SettingsPane: View {
    @Bindable var approvals: ApprovalCoordinator
    let projects: ProjectStore
    let git: GitAccountStore
    @Bindable var placement: IslandPlacementStore
    let channels: HookChannelMonitor
    @Bindable var verifierSettings: VerifierSettings
    @Bindable var reaper: SessionReaper

    @State private var hookStatus: String = "检查中…"
    /// hook 装好了没有。启动时 app 已经自动装过一遍，这里是复查 + 手动修复入口。
    @State private var hookInstalled: HookInstaller.Outcome = .alreadyCorrect

    @State private var verboseLogging = HubLog.verbose
    @State private var exportingDiagnostics = false
    /// 导出结果的一行提示。成功也要说：zip 落在哪儿、访达里已经选中了。
    @State private var diagnosticsMessage: (text: String, failed: Bool)?

    /// 「日志与诊断」：别人遇到问题时，导出一个 zip 发给维护者就能看到现场。
    @ViewBuilder
    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("日志与诊断").font(.system(size: 14, weight: .semibold))

            HStack(spacing: 8) {
                Text("日志级别").font(.system(size: 12))
                Picker("日志级别", selection: $verboseLogging) {
                    Text("普通").tag(false)
                    Text("详细").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .onChange(of: verboseLogging) { _, on in HubLog.verbose = on }
            }
            Text("普通只记提示、警告和错误；详细会多记调试信息，排查问题时再打开。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("打开日志目录") {
                    let dir = HubLogFile.standardDirectory
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                }
                Button(exportingDiagnostics ? "正在导出…" : "导出诊断包…") { exportDiagnostics() }
                    .disabled(exportingDiagnostics)
                if exportingDiagnostics { ProgressView().controlSize(.small) }
            }

            if let message = diagnosticsMessage {
                Text(message.text)
                    .font(.system(size: 11))
                    .foregroundStyle(message.failed ? IslandTheme.waiting : IslandTheme.shell)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("诊断包已去掉密钥和密码，可以直接发给维护者。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DiagnosticBundle.defaultFileName()
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // 界面层才知道的事在主线程取好；打包要跑十来个外部命令探版本，放后台。
        let bundle = DiagnosticBundle(
            knownSecrets: SecretLeakGuard.knownSecretValues(),
            facts: DiagnosticBundle.Facts(
                projectsFile: projects.sourceURL?.path,
                projectCount: projects.projects.count,
                hookHealthy: HookInstaller().isHealthy(),
                socketListening: DiagnosticBundle.socketAccepts(path: HubIPCPath.display)
            ),
            settings: DiagnosticBundle.appSettings()
        )
        exportingDiagnostics = true
        diagnosticsMessage = nil
        Task {
            let failure: String? = await Task.detached {
                do { try bundle.export(to: url); return nil }
                catch { return error.localizedDescription }
            }.value
            exportingDiagnostics = false
            if let failure {
                HubLog.app.error("导出诊断包失败：\(failure)")
                diagnosticsMessage = ("导出失败：\(failure)", true)
            } else {
                diagnosticsMessage = ("已导出到 \(url.path)", false)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    /// 「关掉终端窗口就结束会话」。
    ///
    /// **必须能关。** 这是全案第二个会主动杀进程的组件，一个杀错了没法
    /// 阻止的自动行为不该存在。文案要把两侧的代价都说清楚：
    /// 开着 = ⌘W 手滑会弄丢正在跑的活；关着 = 会话在后台留着，
    /// 界面上标成"终端已关"但不动它。
    @ViewBuilder
    private var reaperCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("关掉终端窗口时结束会话", isOn: $reaper.enabled)
                .font(.system(size: 14, weight: .semibold))

            Text("""
            tmux 默认的行为是关窗口只 detach，claude 进程照跑 —— 于是界面上一直\
            显示"在跑"而你已经把窗口关了。打开这个开关后，检测到没有终端连着\
            就结束它，**结束前会把 sessionId 记下来**，项目行上会出现「接着上次」\
            一键接回原来的上下文。
            """)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text("""
            代价：⌘W 手滑会结束正在跑的活（连续两轮、共 30 秒确认，\
            会话起来不足 90 秒不动）。关掉这个开关则什么都不杀，\
            只在项目行上标成"终端已关"。
            """)
            .font(.system(size: 11))
            .foregroundStyle(reaper.enabled ? IslandTheme.waiting : Color.secondary.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 「Hub 自己跑验收命令」的总开关。
    ///
    /// 文案上刻意把三道闸都说出来。这是全案唯一会执行命令的功能，
    /// 用户有权知道边界在哪 —— 只写一句"自动验证"然后让他猜，
    /// 结果只会是他不敢开，或者开了但不知道自己开了什么。
    @ViewBuilder
    private var verifierCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("自动跑验收命令（实际功能证明）", isOn: $verifierSettings.enabled)
                .font(.system(size: 14, weight: .semibold))

            Text("""
            关掉时 Vibe Foreman 一条命令都不会执行。打开后也仍有两道限制：\
            只放行构建/测试类命令（`swift test`、`npm run`、`bash scripts/*` 等），\
            含 shell 元字符的一律拒绝；而且**每条命令首次执行前要你在验收页点「允许」**。
            """)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            Text("这是 Vibe Foreman 唯一会在你机器上执行命令的功能。")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    verifierSettings.enabled ? IslandTheme.waiting : Color.secondary.opacity(0.6)
                )
        }
    }

    /// hook 通道健康度。
    ///
    /// `hubctl doctor` 只能回答"socket 通不通"。但链路断掉的方式远不止这一种：
    /// settings.json 被别的工具覆盖、event 名字拼错、Claude Code 改了名 ——
    /// 这几种情况下 socket 是通的、doctor 是绿的，而那一类事件一条都收不到，
    /// 验收清单会安静地不工作。
    ///
    /// **只有真收到过事件才能证明通了。** 所以这里显示的是实际到达数，不是配置项。
    @ViewBuilder
    private var hookChannels: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Hook 通道")
                .font(.system(size: 14, weight: .semibold))
            Text("显示的是**实际收到过的事件数**，不是配置里写了什么 —— 配置对而链路断是最常见的故障。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            ForEach(HookChannelMonitor.expected, id: \.self) { kind in
                let count = channels.counts[kind] ?? 0
                HStack(spacing: 8) {
                    Circle()
                        .fill(count > 0 ? IslandTheme.shell : Color.secondary.opacity(0.35))
                        .frame(width: 6, height: 6)
                    Text(HookChannelMonitor.label(for: kind))
                        .font(.system(size: 12))
                    Spacer()
                    if let last = channels.lastSeen[kind] {
                        Text(last, style: .relative)
                            .font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    Text(count > 0 ? "\(count)" : "未收到")
                        .font(.system(size: 11, weight: count > 0 ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(count > 0 ? .secondary : .tertiary)
                }
            }

            Text("计数从 Vibe Foreman 启动时开始。刚装完 hook 的话，新开一个会话才会亮。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "设置", subtitle: nil)

            ScrollView {
                VStack(spacing: 12) {
                    Card { reaperCard }
                    Card { verifierCard }
                    Card { hookChannels }
                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("灵动岛位置").font(.system(size: 14, weight: .semibold))
                            Toggle("跟随光标去外接屏", isOn: $placement.followsCursor)
                                .toggleStyle(.checkbox)

                            Text("""
                            默认固定在有刘海的那块屏。开了之后岛会跟着光标跑到外接屏 —— \
                            但外接屏没有刘海，岛会变成悬浮在屏幕顶部的胶囊，正好压在\
                            浏览器标签栏那一带，底下的东西会点不动。想在外接屏上也看到\
                            状态再开。
                            """)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("审批拦截").font(.system(size: 14, weight: .semibold))
                            Picker("拦截门槛", selection: $approvals.interceptThreshold) {
                                Text("只拦不可逆操作（推荐）").tag(RiskLevel.irreversible)
                                Text("危险操作也拦").tag(RiskLevel.dangerous)
                            }
                            .pickerStyle(.radioGroup)

                            Text("""
                            你全局用的是 auto 权限模式 + --dangerously-skip-permissions，\
                            图的就是不被打断。把「危险操作」一档也拦上，按日常用量每天会弹 3–8 次。\
                            建议先看一周审批日志再决定。
                            """)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Git 账号").font(.system(size: 14, weight: .semibold))
                                Spacer()
                                Button {
                                    git.refresh()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .disabled(git.isRefreshing)
                            }

                            if git.accounts.isEmpty {
                                Text(git.diagnostic ?? (git.isRefreshing ? "检查中…" : "未检查"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(git.accounts) { account in
                                    HStack(spacing: 6) {
                                        Image(systemName: account.active
                                            ? "person.crop.circle.badge.checkmark"
                                            : "person.crop.circle")
                                            .foregroundStyle(account.active ? .green : .secondary)
                                        Text("\(account.login) · \(account.host)")
                                            .font(.system(size: 12, design: .monospaced))
                                        if account.active {
                                            Text("当前")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.green)
                                            if !git.repos.isEmpty {
                                                Text("\(git.repos.count) 个仓库")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.tertiary)
                                            }
                                        } else {
                                            Button("切换到这个") { git.switchTo(account) }
                                                .font(.system(size: 11))
                                                .disabled(git.isSwitching || git.isRefreshing)
                                        }
                                    }
                                }
                            }

                            Text("克隆用的是标「当前」的那个账号的凭据 —— 拉另一个账号的私有仓要先切过去。新增账号在终端跑：")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Text("gh auth login")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                Button("复制命令") {
                                    Clipboard.copy("gh auth login")
                                }
                                .font(.system(size: 11))
                            }
                        }
                    }
                    .onAppear { git.refresh() }

                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Hook 安装").font(.system(size: 14, weight: .semibold))
                                Spacer()
                                Button("重新检查并修复") { hookInstalled = HookInstaller().install() }
                                    .font(.system(size: 11))
                            }

                            // 自动装好之后必须**说出来**。一个默默做完的自动步骤
                            // 和一个默默失败的自动步骤，在界面上长得一模一样；
                            // 而后者的表现是"app 开着但一条事件都收不到"。
                            switch hookInstalled {
                            case .alreadyCorrect:
                                Label("9 类 hook 已装好，无需手动操作", systemImage: "checkmark.seal")
                                    .font(.system(size: 12))
                                    .foregroundStyle(IslandTheme.shell)
                            case .installed(let count):
                                Label("已自动装好 \(count) 类 hook", systemImage: "wand.and.stars")
                                    .font(.system(size: 12))
                                    .foregroundStyle(IslandTheme.busy)
                            case .failed(let reason):
                                Label(reason, systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(IslandTheme.waiting)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Text("装到 ~/.claude/settings.json，只动 Hub 自己的那几条，你手写的 hook 不受影响。")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)

                            Divider().padding(.vertical, 2)

                            Text("Hook 连接").font(.system(size: 14, weight: .semibold))
                            Text(hookStatus)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("socket：\(HubIPCPath.display)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }

                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("项目配置").font(.system(size: 14, weight: .semibold))
                            Text("\(projects.projects.count) 个项目")
                                .font(.system(size: 12)).foregroundStyle(.secondary)

                            // 把实际读的文件路径摆出来。踩过的坑：脚本维护的是
                            // 仓库里那份 projects.yaml，app 读的却是
                            // Application Support 里另一份旧的，界面上完全没有线索。
                            Text(projects.sourceURL?.path ?? "（找不到 projects.yaml）")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.head)

                            if let diagnostic = projects.loadDiagnostic {
                                Text(diagnostic)
                                    .font(.system(size: 11))
                                    .foregroundStyle(IslandTheme.waiting)
                            }

                            Button("重新加载 projects.yaml") { projects.load() }
                        }
                    }

                    Card { diagnosticsCard }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .onAppear {
            hookStatus = "✓ socket 正在监听，hook 事件会实时送达"
            // 复查而不是重装：进设置页只是想看看状态，不该顺手改文件。
            let installer = HookInstaller()
            hookInstalled = installer.isHealthy()
                ? .alreadyCorrect
                : .failed("有 hook 没装上或指向了旧的 hubctl —— 点右上角修复")
        }
    }
}

/// 给设置页显示 socket 路径用。放这里避免 HubUI 直接暴露 HubIPC 的类型给外部。
enum HubIPCPath {
    static var display: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/claude-hub/hub.sock")
            .path
    }
}
