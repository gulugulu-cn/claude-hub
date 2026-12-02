import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import HubUI
import SwiftUI

// Vibe Foreman —— 本地 AI 编程 agent 的调度中心。
//
// 这个 target 刻意做得很薄：只负责启动 NSApplication、装配灵动岛和主窗口、
// 挂托盘图标。所有逻辑都在 HubKit 的各个库里，那些库可以 `swift test`，这里不行。

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // 演示模式用合成数据跑，专门给截图用 —— 真实数据里全是内部项目名和分支名。
    // 见 DemoFixtures。
    private let store = DemoFixtures.isEnabled
        ? SessionStore(reader: DemoFixtures.makeReader())
        : SessionStore()
    private let projects = DemoFixtures.isEnabled
        ? ProjectStore(yamlURL: DemoFixtures.projectsYAML)
        : ProjectStore()
    private let approvals = ApprovalCoordinator()
    private let prompts = AgentPromptCoordinator()
    private let notifications = HubNotificationCenter()
    private let placement = IslandPlacementStore()
    /// 演示模式不落盘：否则截图时显示的是真实清单，演示数据也会写进真实清单。
    private let acceptance = DemoFixtures.isEnabled ? AcceptanceStore(directory: nil) : AcceptanceStore()
    /// 轮次时间轴：一轮 = 用户敲回车到 Claude 收工，观察者视角落盘。
    private let rounds = RoundStore()
    private let verifierSettings = VerifierSettings()
    /// 唯一会执行命令的组件。默认关着，由 `verifierSettings` 驱动。
    private let verifier = AcceptanceVerifier()
    /// 会话观察者：盯着开着的项目，会话停下来就按清单追问。
    private lazy var watchdog = SessionWatchdog(
        store: store, projects: projects, acceptance: acceptance
    )

    private lazy var island = IslandController(
        store: store, approvals: approvals, prompts: prompts, projects: projects,
        closedSessions: closedSessions, placement: placement
    )
    private lazy var hooks = HookCoordinator(
        store: store, approvals: approvals, prompts: prompts,
        notifications: notifications, projects: projects, acceptance: acceptance,
        rounds: rounds
    )
    private lazy var dispatch = TerminalDispatch()
    private lazy var stalls = StallWatcher(store: store)
    /// 被结束掉的会话名册。回收器往里记，「接着上次」从里面读。
    private let closedSessions = ClosedSessionStore()
    /// 关掉终端窗口就结束会话。
    private lazy var reaper = SessionReaper(store: store, closed: closedSessions)

    /// 共用密钥：一处配好，勾给项目，物化成 `~/.vibe-foreman/env/by-project/*.env`。
    ///
    /// 演示模式（截图用）下走临时目录：截图脚本会反复起停 app，
    /// 让它去动真的密钥库和真的物化目录是不可接受的。
    private let secrets = DemoFixtures.isEnabled
        ? SharedSecretStore(url: nil, root: DemoFixtures.scratchRoot)
        : SharedSecretStore(loadInBackground: true)
    /// 账号密码：只给人看的那一份。和上面那个**没有任何共用的存储或目录**。
    private let credentials = DemoFixtures.isEnabled
        ? CredentialStore(url: nil)
        : CredentialStore(loadInBackground: true)
    /// 规范检查：跑各项目自己的 guard report，展示、报警。规则不在 Hub 里。
    private lazy var guards = GuardStore(projects: projects, notifications: notifications, trust: GuardTrustStore())
    /// 发布器的 API Key。和上面两个也不共用存储：只进沙盒里 CLI 的环境。
    private let publisher = DemoFixtures.isEnabled
        ? PublisherStore(url: nil)
        : PublisherStore(loadInBackground: true)

    /// hook 自动安装的结果。设置页要显示 —— 一个默默失败的自动步骤
    /// 比要求用户手动跑一遍更糟。
    private var hookInstall: HookInstaller.Outcome = .alreadyCorrect

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var mainWindow: NSWindow?
    private var approvalObserver: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // .accessory：不在 Dock 显示图标，也不占应用切换器的位置。
        // 岛和托盘就是这个 app 的全部门面。
        //
        // 唯一的例外是截图模式：`.accessory` 的进程从后台 shell 起来时
        // **抢不到焦点**，而 macOS 会把非活跃窗口里的系统控件去饱和 ——
        // 截出来的图上开关全是灰的，看起来像是全都关着，正好把要展示的东西说反了。
        // `.regular` 能自己 activate，代价只是截图那几秒 Dock 里多个图标。
        let screenshotWindow = ProcessInfo.processInfo.environment["HUB_OPEN_WINDOW"] == "1"
        NSApp.setActivationPolicy(screenshotWindow ? .regular : .accessory)
        EditMenu.install()

        // 必须在任何一次读取之前把合成数据写到盘上。
        if DemoFixtures.isEnabled {
            DemoFixtures.materialize()
            DemoFixtures.seed(secrets: secrets, credentials: credentials)
            projects.load()
            DemoFixtures.seedWorkshop(acceptance: acceptance, publisher: publisher, projects: projects)
        }

        // 总开关 → verifier actor。
        // 不接的话用户在设置里打开了开关，verifier 那边还是关的 —— 一个默默
        // 不生效的开关比没有开关更糟。启动时也要同步一次，不能只等变化。
        verifierSettings.onChange = { [weak self] enabled in
            guard let self else { return }
            Task { await self.verifier.update(configuration: .init(enabled: enabled)) }
        }
        let verificationEnabled = verifierSettings.enabled
        Task { await verifier.update(configuration: .init(enabled: verificationEnabled)) }

        // 零配置：自己把 hook 装好，不再要求用户去双击「安装 hook.command」。
        //
        // 那一步没有任何用户能做的决定，而漏了它的后果是**静默的** ——
        // app 打开了、界面正常、一条事件都收不到，用户看到的是"装了但没用"。
        //
        // 幂等，内容没变一个字节都不写；失败也只是记下来，绝不阻断启动 ——
        // hook 没装好的 app 仍然能显示会话，而起不来的 app 什么都不是。
        if !DemoFixtures.isEnabled {
            hookInstall = HookInstaller().install()
            switch hookInstall {
            case .installed(let count):
                HubLog.app.info("已自动装好 \(count) 类 hook")
            case .failed(let reason):
                HubLog.app.error("hook 自动安装失败：\(reason)")
            case .alreadyCorrect:
                break
            }
        }

        projects.load()
        projects.startGitPolling()
        // 必须在 start() 之前接上：第一轮刷新就要套别名，
        // 晚接一步，岛一出来会先闪一下 Claude 起的原名。
        // 演示模式不落盘，理由同 acceptance。
        store.prefs = SessionPrefsStore(url: DemoFixtures.isEnabled ? nil : SessionPrefsStore.defaultURL)
        store.start()

        // 启动时对一次账：补上上次崩溃/强退时漏掉的删除。
        //
        // 不能只在密钥页 onAppear 时对账 —— 用户解绑了一个项目、还没等写盘就
        // 强退了 app，那份密钥会一直留在磁盘上，而他以为已经收回了。
        // 幂等，磁盘上已经对的一个字节都不写。
        secrets.refresh(projects: projects.projects)

        // 通知点击 → 精准跳回对应会话的终端 tab。
        // 这是本次重写要修的核心 bug：旧实现的 terminal-notifier 拿不到点击回调。
        notifications.onActivate = { [weak self] sessionId in
            guard let self else { return }
            // 规范检查的通知没有会话可跳 —— 打开主窗口的规范检查页看原因。
            if sessionId.hasPrefix(GuardStore.notificationPrefix) {
                self.guards.focusRequest = String(sessionId.dropFirst(GuardStore.notificationPrefix.count))
                self.openMainWindow()
                return
            }
            self.island.jumpAndCollapse(sessionId: sessionId)
        }
        notifications.requestAuthorization()

        hooks.onIntrusion = { [weak self] event in
            self?.island.presentIntrusion(event)
        }
        hooks.onApprovalNeeded = { [weak self] in
            self?.island.presentApproval()
        }
        hooks.onPromptNeeded = { [weak self] in
            self?.island.presentPrompt()
        }
        // 会话一收工，盯梢立刻判断要不要追问 —— 不等 45 秒的轮询。
        hooks.onSessionStopped = { [weak self] sessionId, projectPath, reply in
            self?.watchdog.sessionDidStop(
                sessionId: sessionId, projectPath: projectPath, reply: reply
            )
            self?.guards.sessionDidStop(projectPath: projectPath)
        }
        // 「验收守望」注入同样归盯梢开关管 —— 一个开关管住所有对会话的干预。
        // 不接这一句的话注入就是无开关的（那正是这次要修的实机事故）。
        hooks.isInterventionEnabled = { [weak self] projectPath in
            self?.watchdog.isWatching(projectPath) ?? false
        }
        hooks.start()
        // 14 天没动静的验收条目自动归档 —— 条目只进不出，清单就会从仪表
        // 变成几百条的债务（实机 496 条就是这么攒出来的）。归档可恢复。
        acceptance.archiveStale()
        // 清掉发起方已经死了的审批卡，见 ApprovalCoordinator.startOrphanSweep()。
        approvals.startOrphanSweep()
        prompts.startOrphanSweep()

        // 岛上的「项目」栏可以直接启动 —— 「开发 xxx」是这个工具最高频的动作，
        // 不该要求先从菜单栏打开主窗口。
        island.onLaunch = { [weak self] project, mode in
            self?.launch(project, mode)
        }

        // 岛上的项目行右键也能拿到密钥路径。和主窗口是同一份菜单内容
        // （`ProjectMenu`），两边不能只有一边有 —— 那正是 ProjectMenu 注释里
        // 记着的那次漂移。
        island.secretPath = { [weak self] project in
            guard let self, !self.secrets.groups(for: project).isEmpty else { return nil }
            return self.secrets.envFilePath(for: project)
        }

        // 滞留守望：岛原来只在事件发生那一瞬间提醒，之后再也不喊。
        // 用户错过那一下（在看另一块屏、或者干脆没在看）就永远错过了。
        stalls.onStalledChanged = { [weak self] findings in
            self?.island.updateStalled(findings)
        }
        stalls.onNudge = { [weak self] nudge in
            self?.present(nudge)
        }
        stalls.onOptions = { [weak self] sessionId, options in
            self?.island.stallOptions[sessionId] = options
        }
        island.onAcknowledgeStall = { [weak self] sessionId in
            self?.stalls.acknowledge(sessionId)
        }
        // 截图模式（演示数据 + 钉住形态）下不要启动守望：它 30 秒后会用
        // 自己对演示会话的判定覆盖掉预置的那一组，而演示会话没有真实的
        // transcript 和任务清单，判出来清一色是"待验收"——
        // 五类原因的区分恰恰是要展示的东西。
        let screenshotMode = DemoFixtures.isEnabled
            && ProcessInfo.processInfo.environment["HUB_ISLAND_STATE"] != nil
        raiseFileDescriptorLimit()

        if !screenshotMode { stalls.start() }

        // 盯梢本身没开销（没开着的项目直接跳过），但它会往终端注入文字 ——
        // 截图模式下绝不能起，那会往演示会话里敲字。
        if !screenshotMode { watchdog.start() }

        // 回收器会杀进程，截图模式下绝不能起 —— 演示会话绑不到 pane 所以
        // 实际上也杀不到，但这种"靠另一处的实现细节才安全"的依赖不该留着。
        if !screenshotMode { reaper.start() }

        // 规范检查的拦截事件流。演示模式下没有真项目，不起。
        if !DemoFixtures.isEnabled { guards.start() }

        island.show()
        installStatusItem()
        observeApprovalQueue()

        // 截图用：主窗口平时只能从托盘菜单打开，而截图脚本没法可靠地驱动菜单。
        if screenshotWindow {
            openMainWindow()
            // 再抢一次。启动那一刻发起方（终端）还是前台，第一次 activate 常常不生效。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                NSApp.activate(ignoringOtherApps: true)
                self?.mainWindow?.makeKeyAndOrderFront(nil)
            }
        }

        // 用 Logger 而不是 NSLog，且显式 `privacy: .public` —— 否则统一日志
        // 会把插值全部隐成 <private>，排障时等于没打。见 HubLog 的说明。
        let sessionCount = store.sessions.count
        let projectCount = projects.projects.count
        let source = projects.sourceURL?.path ?? "找不到 projects.yaml"
        HubLog.app.info("""
        已就绪 —— \(sessionCount) 个会话，\
        \(projectCount) 个项目（\(source)）
        """)
    }

    /// 把一次滞留提醒同时送到岛和通知中心。
    ///
    /// 两条路都要走：岛负责"你正看着这块屏时的余光"，
    /// 系统通知负责"你在全屏应用里、或者干脆在看别的屏"。
    private func present(_ nudge: Nudge) {
        island.presentNudge(nudge.findings)

        // 提醒是时间驱动的，没有日志就没法验证"它到底喊没喊、第几轮、为什么"——
        // 而这恰恰是最需要事后追查的一类行为。
        let summary = nudge.findings
            .map { "\($0.reason.symbol)\($0.reason.shortLabel):\($0.sessionId.prefix(8))" }
            .joined(separator: " ")
        HubLog.island.info("""
        滞留提醒 第 \(nudge.round) 轮\
        \(nudge.sound ? " 有声" : "")\
        \(nudge.renotify ? " 重发通知" : "") —— \
        \(summary)
        """)

        guard let top = nudge.findings.first else { return }
        let session = store.sessions.first { $0.sessionId == top.sessionId }
        let name = session?.name
            ?? projects.projectName(forPath: session?.cwd ?? "")
            ?? top.sessionId

        let body: String
        switch top.reason {
        case .interrupted:
            body = "连接断了，这一轮没跑完"
        case .askedQuestion(let question):
            body = question
        case .awaitingDecision(let why):
            body = why ?? "在等你授权"
        case .unfinishedTasks(let pending, let running, let next):
            body = next.map { "还差：\($0)" } ?? "还有 \(pending + running) 项没做完"
        case .finishedAwaitingReview(let summary, _):
            body = summary ?? "完成了一轮，等你验收"
        }

        let more = nudge.findings.count > 1 ? "（另有 \(nudge.findings.count - 1) 个）" : ""
        notifications.post(
            title: "\(top.reason.symbol) \(name)\(more)",
            body: body,
            sessionId: top.sessionId,
            sound: nudge.sound,
            // 升级到这一档时必须换 identifier，否则新通知只是静默替换旧的，
            // 不会重新弹横幅 —— 用户根本看不到"又催了一次"。
            distinctBy: nudge.renotify ? "r\(nudge.round)" : nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        stalls.stop()
        watchdog.stop()
        guards.stop()
        approvalObserver?.cancel()
        approvals.stopOrphanSweep()
        prompts.stopOrphanSweep()
        hooks.stop()
        store.stop()
        projects.stopGitPolling()
        island.hide()
    }

    /// 审批队列空了就把岛收回去。
    ///
    /// 用轮询而不是回调：`ApprovalCoordinator` 的 resume 发生在 continuation 里，
    /// 让它反过来通知 UI 会把两者耦合起来。250ms 的轮询在这里完全够用，
    /// 而且只在有审批时才有意义。
    private func observeApprovalQueue() {
        approvalObserver = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.island.dismissApprovalIfDone()
                self?.island.dismissPromptIfDone()
            }
        }
    }

    // MARK: - 托盘

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "circle.hexagongrid.fill",
            accessibilityDescription: "Vibe Foreman"
        )

        let menu = NSMenu()
        menu.addItem(
            withTitle: "打开主窗口", action: #selector(openMainWindow), keyEquivalent: "o"
        ).target = self
        menu.addItem(
            withTitle: "展开灵动岛", action: #selector(expandIsland), keyEquivalent: "e"
        ).target = self
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "刷新", action: #selector(refresh), keyEquivalent: "r"
        ).target = self
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "退出 Vibe Foreman", action: #selector(quit), keyEquivalent: "q"
        ).target = self
        // 不把菜单挂在 item 上：挂了之后左键也只会弹菜单。
        statusMenu = menu
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let click = StatusItemClick.action(
            for: event?.type ?? .leftMouseUp, modifiers: event?.modifierFlags ?? []
        )
        switch click {
        case .openWindow:
            openMainWindow()
        case .showMenu:
            // 临时挂上再点一下，系统会把菜单摆在图标正下方；用完摘掉，左键才不会又变成菜单。
            statusItem?.menu = statusMenu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        }
    }

    @objc private func refresh() {
        store.refresh()
        projects.refreshGit()
    }

    @objc private func expandIsland() {
        island.expand()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - 主窗口

    @objc private func openMainWindow() {
        if let mainWindow {
            // 主窗口要抢焦点，所以这里才 activate；岛是 nonactivating 的，不受影响。
            NSApp.activate(ignoringOtherApps: true)
            mainWindow.makeKeyAndOrderFront(nil)
            return
        }

        let root = MainWindowView(
            store: store,
            projects: projects,
            approvals: approvals,
            placement: placement,
            acceptance: acceptance,
            rounds: rounds,
            verifierSettings: verifierSettings,
            verifier: verifier,
            watchdog: watchdog,
            closedSessions: closedSessions,
            reaper: reaper,
            secrets: secrets,
            credentials: credentials,
            guards: guards,
            publisher: publisher,
            channels: hooks.channels,
            onJump: { [weak self] sessionId in
                self?.store.jump(to: sessionId)
            },
            onLaunch: { [weak self] project, mode in
                self?.launch(project, mode)
            }
        )

        // 截图用：排版要在最小、默认、很大三种尺寸下都检查，不能只看默认那一种。
        let requested = (ProcessInfo.processInfo.environment["HUB_WINDOW_SIZE"] ?? "")
            .split(separator: "x").compactMap { Double($0) }
        let size = requested.count == 2
            ? CGSize(width: requested[0], height: requested[1]) : CGSize(width: 940, height: 640)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Vibe Foreman"
        window.titlebarAppearsTransparent = true
        IslandTheme.applyChrome(to: window)
        window.contentView = NSHostingView(rootView: root)
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = CGSize(width: 860, height: 560)

        mainWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func launch(_ project: Project, _ mode: LaunchMode) {
        let dispatch = self.dispatch
        let name = project.name
        let path = project.expandedPath

        // 「接着上次」要的那个 id 只有这里知道 —— 回收器杀会话前记在名册里了。
        //
        // 不查名册的话 `.resumeSession` 会退化成 `claude --resume` 的交互列表，
        // 而那个列表里全是一模一样的项目名和时间戳，用户得人肉认自己刚关掉的
        // 是哪一个。能精确接回来才叫"打得开"。
        let resumeId = mode == .resumeSession
            ? closedSessions.latest(forProject: path)?.sessionId
            : nil
        // 接回来了就从"已结束"里划掉，否则界面会同时显示"在跑"和"上次结束于…"。
        if let resumeId { closedSessions.forget(sessionId: resumeId) }

        // AppleScript + tmux 有跨进程成本，别卡住 UI。
        let notifications = self.notifications
        Task.detached(priority: .userInitiated) {
            let ok = dispatch.open(project: name, path: path, mode: mode, sessionId: resumeId)
            guard !ok else { return }
            // **失败必须说出来。**
            //
            // 这个返回值原先是丢掉的（`open` 标了 @discardableResult），
            // 于是"启动失败"在界面上和"启动成功"长得一模一样 ——
            // 用户只看到点了没反应，而磁盘上也查不到原因。
            // 一个静默失败的按钮和一个坏掉的按钮无法区分，
            // 这正是 MainWindow 里那条注释已经写过的教训。
            await MainActor.run {
                notifications.post(
                    title: "打不开 \(name)",
                    body: "详情见 launch.log（~/Library/Application Support/claude-hub/）",
                    sessionId: "launch.\(name)",
                    distinctBy: "\(Date().timeIntervalSince1970)"
                )
            }
        }
    }

    /// 把 fd 软上限抬到硬上限。
    ///
    /// GUI app 从 launchd 继承的 `RLIMIT_NOFILE` 软上限是 **256** —— 低到
    /// 这个 app 平时就在贴着跑（实测占用冲到过 251）。撞顶之后
    /// `Process.run()` 抛 EMFILE，所有 tmux 探测同时开始返回"没有答案"，
    /// 而下游把"没有答案"读成了确定的结论：session 不存在、终端已关。
    ///
    /// 终端里永远复现不出来 —— shell 的 rc 早把软上限抬上去了，
    /// `swift test` 跑在那个环境里，一切正常。
    private func raiseFileDescriptorLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        // rlim_max 常常是 RLIM_INFINITY（0x7fffffffffffffff），直接用会溢出，
        // 而且也没必要 —— 8192 对这个 app 绰绰有余。
        let target = min(limit.rlim_max, rlim_t(8192))
        guard target > limit.rlim_cur else { return }
        let before = limit.rlim_cur
        limit.rlim_cur = target
        guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        TerminalDispatch.traceLine("fd 上限 \(before) → \(target)")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
