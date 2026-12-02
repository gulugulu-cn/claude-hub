import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

/// 主窗口的分区。
public enum DashboardSection: String, CaseIterable, Identifiable, Sendable {
    case workshop = "车间"
    case sessions = "会话"
    case acceptance = "验收"
    case projects = "项目"
    case guards = "规范检查"
    case publisher = "发布"
    // 两个密钥相关的分区在侧栏合成一个「密钥」入口（侧栏太长），但仍是**两个独立的页签**，内容绝不混排：
    // 一个的值会写成明文文件给 AI 用，一个绝不给任何自动化看到。
    // 页签名直接写出这个区别（「AI 可用」/「仅自己看」），免得把线上库的密码填错地方。
    // 两个 case 都保留：脚本和车间还能直接打开其中一个页签。
    case secrets = "共用密钥"
    case credentials = "账号密码"
    case usage = "用量"
    case cleanup = "清理"
    case approvals = "审批日志"
    case settings = "设置"

    public var id: String { rawValue }

    /// 给脚本用的英文短名 —— rawValue 是中文，写进 shell 脚本会很难看，
    /// 而且 `HUB_ISLAND_STATE` 那批已有的形态名也全是英文。
    static func fromShortName(_ name: String?) -> DashboardSection? {
        switch name {
        case "workshop": return .workshop
        case "sessions": return .sessions
        case "acceptance": return .acceptance
        case "projects": return .projects
        case "guard": return .guards
        case "publisher": return .publisher
        case "secrets": return .secrets
        case "credentials": return .credentials
        case "usage": return .usage
        case "cleanup": return .cleanup
        case "approvals": return .approvals
        case "settings": return .settings
        default: return nil
        }
    }

    /// 侧栏上显示的名字。
    var railTitle: String {
        self == .secrets ? "密钥" : rawValue
    }

    /// 侧栏上点亮哪一格：账号密码页签算在「密钥」里。
    var railItem: DashboardSection {
        self == .credentials ? .secrets : self
    }

    var symbol: String {
        switch self {
        case .workshop: return "rectangle.3.group"
        case .sessions: return "bolt.horizontal.circle"
        case .acceptance: return "checklist"
        case .projects: return "folder"
        case .guards: return "ruler"
        case .publisher: return "paperplane"
        case .secrets: return "key.fill"
        case .credentials: return "lock.fill"
        case .usage: return "chart.bar"
        case .cleanup: return "internaldrive"
        case .approvals: return "checkmark.shield"
        case .settings: return "gearshape"
        }
    }
}

/// 主窗口。
///
/// 分工：**岛 = 一瞥**（零点击获取状态）；**主窗口 = 深挖**（用量趋势、
/// 项目管理、审批日志）。两者共享同一个 `SessionStore` 和同一套原子组件
/// （`PixelSprite` / `StatusDot` / `GitChip`），这是设计一致性的技术保障 ——
/// 维护两套组件的话它们必然会漂移。
///
/// 视觉上和岛刻意相反：岛强制暗色（因为要贴合恒为黑的刘海），
/// 主窗口完全跟随系统。岛是"设备的一部分"，窗口是"一个 app"。
public struct MainWindowView: View {
    @Bindable var store: SessionStore
    @Bindable var projects: ProjectStore
    @Bindable var approvals: ApprovalCoordinator
    @Bindable var placement: IslandPlacementStore
    @Bindable var acceptance: AcceptanceStore
    @Bindable var rounds: RoundStore
    @Bindable var verifierSettings: VerifierSettings
    let verifier: AcceptanceVerifier
    @Bindable var watchdog: SessionWatchdog
    @Bindable var closedSessions: ClosedSessionStore
    @Bindable var reaper: SessionReaper
    @Bindable var secrets: SharedSecretStore
    @Bindable var credentials: CredentialStore
    @Bindable var guards: GuardStore
    @Bindable var publisher: PublisherStore
    let channels: HookChannelMonitor
    let onJump: (String) -> Void
    let onLaunch: (Project, LaunchMode) -> Void

    /// 截图脚本用 `HUB_WINDOW_SECTION` 钉死打开哪一页 ——
    /// 没有它就只能去控制鼠标点侧栏，那在 CI 和别人机器上都不可靠。
    @State private var section: DashboardSection = DashboardSection(
        rawValue: ProcessInfo.processInfo.environment["HUB_WINDOW_SECTION"] ?? ""
    ) ?? DashboardSection.fromShortName(
        ProcessInfo.processInfo.environment["HUB_WINDOW_SECTION"]
    ) ?? .workshop
    /// 「发布」页当前选中的仓库。车间里点打包或上线那一格时写它。
    @State private var publishRepo: String?
    /// 是不是从车间点进来的。是的话页面顶上给一条返回的路 ——
    /// 点一格进去看一眼再回来是最常见的动作，不能让人去侧栏里找「车间」。
    @State private var cameFromWorkshop = false
    @State private var search = ""
    /// 当前在「验收」页看的是哪个项目。会话行的「清单」按钮会写它。
    @State private var ledgerPath: String?
    /// Git 账号/仓库列表。挂在窗口这一层：克隆表单每次打开复用同一份数据
    /// （带磁盘缓存），只做后台静默刷新，不再让用户每次干等加载。
    @State private var git = GitAccountStore()

    public init(
        store: SessionStore,
        projects: ProjectStore,
        approvals: ApprovalCoordinator,
        placement: IslandPlacementStore,
        acceptance: AcceptanceStore,
        rounds: RoundStore,
        verifierSettings: VerifierSettings,
        verifier: AcceptanceVerifier,
        watchdog: SessionWatchdog,
        closedSessions: ClosedSessionStore,
        reaper: SessionReaper,
        secrets: SharedSecretStore,
        credentials: CredentialStore,
        guards: GuardStore,
        publisher: PublisherStore,
        channels: HookChannelMonitor,
        onJump: @escaping (String) -> Void,
        onLaunch: @escaping (Project, LaunchMode) -> Void
    ) {
        self.store = store
        self.projects = projects
        self.approvals = approvals
        self.placement = placement
        self.acceptance = acceptance
        self.rounds = rounds
        self.verifierSettings = verifierSettings
        self.verifier = verifier
        self.watchdog = watchdog
        self.closedSessions = closedSessions
        self.reaper = reaper
        self.secrets = secrets
        self.credentials = credentials
        self.guards = guards
        self.publisher = publisher
        self.channels = channels
        self.onJump = onJump
        self.onLaunch = onLaunch
    }

    public var body: some View {
        HStack(spacing: 0) {
            rail
            VStack(spacing: 0) {
                if cameFromWorkshop, section != .workshop { backBar }
                detail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(IslandTheme.windowBackground)
        }
        // 单一强调色，和岛里 busy 的蓝一致，形成跨形态的一致性。
        .tint(IslandTheme.busy)
        // 点了规范检查的通知：切到那一页，GuardPane 自己去选中项目。
        .onChange(of: guards.focusRequest, initial: true) { _, path in
            if path != nil { section = .guards }
        }
        .preferredColorScheme(.dark)
    }

    private var backBar: some View {
        HStack(spacing: 0) {
            Button {
                section = .workshop
                cameFromWorkshop = false
            } label: {
                Label("车间", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(IslandTheme.surface, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            .help("回到车间（⌘[）")
            Spacer()
        }
        .padding(.leading, 20)
        .padding(.top, 10)
    }

    /// 左边一条图标栏。导航退到边上，把宽度让给内容 ——
    /// 原来 210pt 的文字侧栏占了窗口近四分之一，而它只是九个入口。
    private var rail: some View {
        VStack(spacing: 2) {
            ForEach(DashboardSection.allCases.filter { $0 != .settings && $0.railItem == $0 }) { item in
                railButton(item)
            }
            Spacer(minLength: 0)
            railButton(.settings)
        }
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(width: 76)
        .background(IslandTheme.panel.ignoresSafeArea())
    }

    private func railButton(_ item: DashboardSection) -> some View {
        Button {
            // 已经在「密钥」的某个页签上，再点侧栏不跳回第一个页签。
            if section.railItem != item { section = item }
            // 自己从侧栏切的，就不是「进去看一眼」了，不再显示返回。
            cameFromWorkshop = false
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.symbol).font(.system(size: 16, weight: .medium))
                Text(item.railTitle).font(.system(size: 9, weight: .medium)).lineLimit(1)
            }
            .frame(width: 62, height: 44)
            .overlay(alignment: .topTrailing) { railBadge(item) }
            .foregroundStyle(section.railItem == item ? AnyShapeStyle(IslandTheme.busy) : AnyShapeStyle(.secondary))
            .background(
                section.railItem == item ? IslandTheme.busy.opacity(0.16) : .clear,
                in: .rect(cornerRadius: 10, style: .continuous)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(item == .secrets ? "密钥：共用密钥（AI 可用）、账号密码（仅自己看）" : item.rawValue)
    }

    /// 规范检查有要人看的（违规、错位目录、待确认）时，图标角上一个数。
    @ViewBuilder
    private func railBadge(_ item: DashboardSection) -> some View {
        if item == .guards, guards.attentionCount > 0 {
            Text("\(guards.attentionCount)")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 15, minHeight: 15)
                .background(.red, in: .capsule)
                .offset(x: -6, y: 2)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch section {
        case .workshop:
            WorkshopPane(
                store: store, projects: projects, acceptance: acceptance, publisher: publisher,
                onJump: onJump,
                onOpen: { target, selected in
                    if target == .acceptance, let selected { ledgerPath = selected }
                    if target == .publisher, let selected { publishRepo = selected }
                    cameFromWorkshop = true
                    section = target
                }
            )
        case .sessions:
            SessionsPane(
                store: store, projects: projects, onJump: onJump,
                onOpenLedger: { session in
                    ledgerPath = AcceptanceStore.projectPath(
                        forCWD: session.cwd, projects: projects
                    )
                    section = .acceptance
                }
            )
        case .acceptance:
            AcceptancePane(
                acceptance: acceptance, projects: projects, store: store,
                settings: verifierSettings, verifier: verifier,
                watchdog: watchdog, rounds: rounds, selection: $ledgerPath
            )
        case .projects:
            ProjectsPane(
                projects: projects, store: store, git: git,
                closedSessions: closedSessions, secrets: secrets, onLaunch: onLaunch
            )
        case .guards:
            GuardPane(guards: guards)
        case .publisher:
            PublisherPane(publisher: publisher, projects: projects, selection: $publishRepo)
        case .secrets, .credentials:
            KeysPane(section: $section, secrets: secrets, credentials: credentials, projects: projects)
        case .usage:
            UsagePane()
        case .cleanup:
            CleanupPane()
        case .approvals:
            ApprovalLogPane(approvals: approvals)
        case .settings:
            SettingsPane(
                approvals: approvals, projects: projects, git: git,
                placement: placement, channels: channels, verifierSettings: verifierSettings,
                reaper: reaper
            )
        }
    }
}
