import HubCore
import HubProjects
import HubPublisher
import SwiftUI

/// 车间里的一行：一个项目，和它在四站上各走到了哪。
struct WorkshopLane: Identifiable {
    var repo: PublishRepo
    var sessions: [AgentSession] = []
    var acceptance = AcceptanceSummary()
    /// 验收清单挂在哪个路径下，点「验收」那一格时跳过去。
    var ledgerPath: String?
    var stage: PublishSession.Stage = .idle
    var artifactCount = 0
    var hasPublishConfig = false
    var target: PublishServer?
    /// 磁盘上最近一次发布的结论。App 重启后打包、上线两列靠它，不至于一律「还没打包」。
    var lastRun: PublishRunSummary?

    var isDeploying: Bool {
        switch stage {
        case .deploying, .rollingBack: return true
        default: return false
        }
    }

    var id: String { repo.id }
}

/// 验收清单的摘要：一格一条，颜色就是那一条的结论。
struct AcceptanceSummary: Equatable {
    enum Mark: Equatable { case passed, claimed, disputed, open }

    var marks: [Mark] = []

    var total: Int { marks.count }
    var passed: Int { marks.filter { $0 == .passed }.count }
    var claimed: Int { marks.filter { $0 == .claimed }.count }
    var disputed: Int { marks.filter { $0 == .disputed }.count }
    var allPassed: Bool { total > 0 && passed == total }
}

enum WorkshopModel {

    /// 归档的、放弃的不算：它们已经不在「要验收的东西」里了。
    static func summary(of items: [AcceptanceItem]) -> AcceptanceSummary {
        let marks = items.filter { $0.archivedAt == nil && $0.status != .dropped }.map { item -> AcceptanceSummary.Mark in
            switch item.status {
            case .accepted, .confirmed: return .passed
            case .claimed: return .claimed
            case .disputed: return .disputed
            case .open, .dropped: return .open
            }
        }
        // 需要人看的排前面，一眼先看到红和琥珀。
        let order: [AcceptanceSummary.Mark] = [.disputed, .claimed, .open, .passed]
        return AcceptanceSummary(marks: marks.sorted { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! })
    }

    /// 没有会话、没有清单、没打过包也没配过发布：这一行没什么可看的，收起来。
    static func isQuiet(_ lane: WorkshopLane) -> Bool {
        lane.sessions.isEmpty && lane.acceptance.total == 0 && lane.stage == .idle && !lane.hasPublishConfig
    }

    /// 该你动手的排最前，其次是正在动的。
    static func attention(_ lane: WorkshopLane) -> Int {
        var score = lane.sessions.filter { $0.status == .waiting }.count * 1000
        if lane.stage == .awaitingApproval { score += 800 }
        if case .failed = lane.stage { score += 600 }
        if case .deployFailed(let failure) = lane.stage {
            // 线上处在中间状态的排最前；线上没动的只是没发成，不算急。
            score += failure.live == .rollbackFailed || failure.live == .touchedNoRollback ? 950 : 700
        }
        if lane.stage.isRunning { score += 500 }
        score += lane.acceptance.disputed * 100 + lane.acceptance.claimed * 50
        score += lane.sessions.filter { $0.status == .busy || $0.status == .shell }.count * 10
        return score + lane.sessions.count
    }

    static func sorted(_ lanes: [WorkshopLane]) -> [WorkshopLane] {
        lanes.sorted { first, second in
            let (a, b) = (attention(first), attention(second))
            if a != b { return a > b }
            return first.repo.name.localizedStandardCompare(second.repo.name) == .orderedAscending
        }
    }
}

/// 首页。一行一个项目，从左到右是它走过的四站：写代码 → 验收 → 打包 → 上线。
///
/// 原来首页是会话列表，验收、发布各在各的页里，「一条龙」只存在于菜单的顺序里。
/// 这里把同一个项目在四站上的状态摆在一行，哪里卡住了、哪里在等人，不用翻页就看得到。
struct WorkshopPane: View {
    let store: SessionStore
    let projects: ProjectStore
    let acceptance: AcceptanceStore
    let publisher: PublisherStore
    let onJump: (String) -> Void
    /// 跳到某一站的详情页。第二个参数是要选中的项目（验收用清单路径，发布用仓库键）。
    let onOpen: (DashboardSection, String?) -> Void

    /// 分组要读每个项目的 `.git`，不能每次重绘都算。
    @State private var repos: [PublishRepo] = []
    @State private var showQuiet = false
    /// 页面宽度。只在窗口改变大小时变，用来算每一格放得下几个小人。
    @State private var paneWidth: CGFloat = 860

    /// 每个小人占 36pt（32 的像素画 + 4 间距），格子里先扣掉传送带和「+N」的位置。
    private var crewLimit: Int {
        let cell = (paneWidth - 40 - Self.nameWidth) / 4
        return max(1, min(6, Int((cell - 30 - 8 - 26) / 36)))
    }

    private static let nameWidth: CGFloat = 190
    private static let stations = [
        ("写代码", "工人在工位上"), ("验收", "逐条过清单"), ("打包", "沙盒里出产物"), ("上线", "传到服务器"),
    ]

    private var lanes: [WorkshopLane] {
        var byRepo: [String: WorkshopLane] = [:]
        var order: [String] = []
        for repo in repos {
            var lane = WorkshopLane(repo: repo)
            var items: [AcceptanceItem] = []
            for checkout in repo.checkouts {
                let path = AcceptanceStore.projectPath(forCWD: checkout.project.expandedPath, projects: projects)
                let found = acceptance.ledgers[path]?.items ?? []
                if !found.isEmpty, lane.ledgerPath == nil { lane.ledgerPath = path }
                items += found
            }
            lane.acceptance = WorkshopModel.summary(of: items)
            lane.stage = publisher.sessions[repo.id]?.stage ?? .idle
            lane.artifactCount = publisher.sessions[repo.id]?.artifacts.count ?? 0
            lane.lastRun = repo.checkouts.compactMap { publisher.lastRuns[$0.project.name] }
                .max { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
            if let config = publisher.projectConfigs[repo.id] {
                lane.hasPublishConfig = true
                lane.target = publisher.servers.first { $0.id == config.targetServerID }
            }
            byRepo[repo.id] = lane
            order.append(repo.id)
        }
        for session in store.sessions {
            let name = projects.projectName(forPath: session.cwd)
            let key = repos.first { repo in repo.checkouts.contains { $0.project.name == name } }?.id
                // 在没登记的目录里起的会话也要有工位，不然它就从车间里消失了。
                ?? "session:" + session.fallbackProjectName
            if byRepo[key] == nil {
                byRepo[key] = WorkshopLane(repo: PublishRepo(id: key, name: session.fallbackProjectName, checkouts: []))
                order.append(key)
            }
            byRepo[key]?.sessions.append(session)
        }
        return WorkshopModel.sorted(order.compactMap { byRepo[$0] })
    }

    var body: some View {
        let all = lanes
        let active = all.filter { !WorkshopModel.isQuiet($0) }
        let quiet = all.filter(WorkshopModel.isQuiet)
        VStack(spacing: 0) {
            header(active: active.count)
            stationRow(active)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(active) { lane in
                        laneRow(lane)
                        Divider().opacity(0.5)
                    }
                    if active.isEmpty {
                        Text("现在没有项目在动。起一个会话，或者到「发布」里打一次包，这里就会有东西。")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 40)
                    }
                    if !quiet.isEmpty { quietSection(quiet) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .onAppear {
            repos = RepoGrouping.group(projects.projects)
            publisher.refreshLastRuns()
        }
        .onChange(of: projects.projects) { _, new in repos = RepoGrouping.group(new) }
    }

    // MARK: - 头部

    private func header(active: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("车间").font(.system(size: 28, weight: .bold, design: .rounded)).fixedSize()
            ViewThatFits(in: .horizontal) {
                Text("\(active) 个项目有动静 · \(store.waitingCount) 个在等你").lineLimit(1).fixedSize()
                Text("\(store.waitingCount) 个在等你").lineLimit(1).fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            SidebarStatus(store: store)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    /// 四站的表头。数字是此刻这一站上有多少东西；有东西在动的站底下那条线是亮的。
    private func stationRow(_ lanes: [WorkshopLane]) -> some View {
        let counts = [
            lanes.reduce(0) { $0 + $1.sessions.count },
            lanes.filter { $0.acceptance.total > 0 && !$0.acceptance.allPassed }.count,
            lanes.filter { $0.stage != .idle && !$0.isDeploying && $0.stage != .deployed }.count,
            lanes.filter { $0.isDeploying || $0.stage == .deployed }.count,
        ]
        let hot = [
            lanes.contains { $0.sessions.contains { $0.status == .busy || $0.status == .shell } },
            lanes.contains { $0.acceptance.claimed > 0 || $0.acceptance.disputed > 0 },
            lanes.contains { ($0.stage.isRunning && !$0.isDeploying) || $0.stage == .awaitingApproval },
            lanes.contains { $0.isDeploying },
        ]
        return HStack(spacing: 0) {
            Color.clear.frame(width: Self.nameWidth, height: 1)
            ForEach(Array(Self.stations.enumerated()), id: \.offset) { index, station in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(index + 1)  \(station.0)")
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize()
                            // 副标题只是解释，窄的时候让给标题和数字。高度保留，四列才齐。
                            ViewThatFits(in: .horizontal) {
                                Text(station.1).lineLimit(1).fixedSize()
                                Text(" ")
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(counts[index])")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                            .foregroundStyle(hot[index] ? AnyShapeStyle(IslandTheme.busy) : AnyShapeStyle(.tertiary))
                            .fixedSize()
                    }
                    Rectangle()
                        .fill(hot[index] ? IslandTheme.busy : IslandTheme.hairline)
                        .frame(height: 2)
                }
                // 左边让出传送带的宽度，表头才和下面那一格的内容对齐。
                .padding(.leading, 30)
                .padding(.trailing, 12)
                .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - 一行

    private func laneRow(_ lane: WorkshopLane) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(lane.repo.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(branchLabel(lane))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(width: Self.nameWidth, alignment: .leading)

            cell(flow: nil) { crew(lane) } action: { onOpen(.sessions, nil) }
            cell(flow: lane.sessions.contains { $0.status == .busy || $0.status == .shell } ? IslandTheme.busy : nil) {
                acceptanceCell(lane.acceptance)
            } action: { onOpen(.acceptance, lane.ledgerPath) }
            cell(flow: buildFlow(lane)) { buildCell(lane) } action: { onOpen(.publisher, lane.repo.id) }
            cell(flow: lane.stage == .succeeded ? IslandTheme.shell : nil) { shipCell(lane) } action: {
                onOpen(.publisher, lane.repo.id)
            }
        }
        .frame(height: 84)
    }

    private func branchLabel(_ lane: WorkshopLane) -> String {
        if lane.repo.checkouts.count > 1 { return "\(lane.repo.checkouts.count) 个工作区" }
        guard let project = lane.repo.checkouts.first?.project else { return "没登记的目录" }
        if projects.isMissing(project) { return "目录不存在" }
        return projects.git(for: project)?.branch ?? "不是 git 仓库"
    }

    /// 一站。左边那一小段是传送带：`flow` 有颜色时在流动，表示上一站正有东西往这送。
    private func cell<Content: View>(
        flow: Color?,
        @ViewBuilder content: () -> Content,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Conveyor(color: flow)
                content()
                Spacer(minLength: 0)
            }
            .padding(.trailing, 8)
            // minWidth 0：不然每格按自己内容的宽度去抢，四列就不等宽了，和表头对不上。
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .clipped()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func buildFlow(_ lane: WorkshopLane) -> Color? {
        if lane.stage.isRunning { return IslandTheme.busy }
        return lane.acceptance.allPassed ? IslandTheme.shell : nil
    }

    // MARK: - 四站
    //
    // 每一格的规矩：**文字只占一行，不折行。** 窗口窄的时候不是把字挤成竖排，
    // 而是按优先级丢：先丢说明文字，再丢标题，最后只剩图形。`ViewThatFits` 从全到简依次试。

    /// 工位。每个小人就是一个会话，点它直接跳到那个终端。
    @ViewBuilder
    private func crew(_ lane: WorkshopLane) -> some View {
        if lane.sessions.isEmpty {
            dim("没有会话")
        } else {
            // 放几个小人直接按格子宽度算，不用 `ViewThatFits`：它每次都把所有候选排法量一遍，
            // 而小人每秒刷新 12 次，实测这一格让整页 CPU 多出两倍。
            crewRow(lane.sessions, limit: crewLimit)
        }
    }

    private func crewRow(_ sessions: [AgentSession], limit: Int) -> some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(sessions.prefix(limit)) { session in
                Button { onJump(session.sessionId) } label: {
                    VStack(spacing: 3) {
                        PixelSprite(session: session, pixelSize: 2, gridSize: 16)
                        Capsule().fill(IslandTheme.color(for: session.status)).frame(width: 22, height: 3)
                    }
                }
                .buttonStyle(.plain)
                .help(session.name ?? session.sessionId)
            }
            if sessions.count > limit {
                Text("+\(sessions.count - limit)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func acceptanceCell(_ summary: AcceptanceSummary) -> some View {
        if summary.total == 0 {
            dim("没有清单")
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    line(summary.allPassed ? "全部通过" : "\(summary.passed) / \(summary.total) 通过", weight: .medium)
                    line(summary.allPassed ? "通过" : "\(summary.passed)/\(summary.total)", weight: .medium)
                }
                AcceptanceBar(summary: summary)
                if summary.disputed > 0 {
                    ViewThatFits(in: .horizontal) {
                        line("\(summary.disputed) 条不通过", size: 11, color: IslandTheme.danger)
                        line("\(summary.disputed) 不过", size: 11, color: IslandTheme.danger)
                    }
                } else if summary.claimed > 0 {
                    ViewThatFits(in: .horizontal) {
                        line("\(summary.claimed) 条等你判定", size: 11, color: IslandTheme.waiting)
                        line("\(summary.claimed) 待判", size: 11, color: IslandTheme.waiting)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func buildCell(_ lane: WorkshopLane) -> some View {
        switch lane.stage {
        case .idle:
            if let last = lane.lastRun, last.built {
                figure(PixelBox(color: IslandTheme.shell.opacity(0.6)), "上次打包 \(Self.day(last.startedAt))", String(last.commit.prefix(7)))
            } else if lane.acceptance.allPassed {
                line("可以打包了", color: IslandTheme.busy)
            } else {
                dim("还没打包")
            }
        case .merging:
            figure(PixelBox(color: IslandTheme.busy), "合并 PR", nil)
        case .exporting, .planning:
            figure(PixelBox(color: IslandTheme.busy), "AI 在写计划", "只读，不执行命令")
        case .awaitingApproval:
            figure(PixelBox(color: IslandTheme.waiting), "等你看一眼", "计划停下来了")
        case .building:
            figure(PixelBox(color: IslandTheme.busy), "打包中", "沙盒里在构建")
        case .succeeded, .tagging, .deploying, .rollingBack, .deployed, .deployFailed:
            figure(PixelBox(color: IslandTheme.shell), "产物 \(lane.artifactCount) 个", "校验值已算好")
        case .failed:
            figure(PixelBox(color: IslandTheme.danger), "没有成功", "点开看原因")
        case .cancelled:
            figure(PixelBox(color: IslandTheme.idle.opacity(0.5)), "已取消", nil)
        }
    }

    @ViewBuilder
    private func shipCell(_ lane: WorkshopLane) -> some View {
        switch lane.stage {
        case .deploying(let index):
            figure(PixelServer(light: IslandTheme.busy, blinking: true, pixel: 2), "上线中",
                   index < 0 ? "传产物" : "第 \(index + 1) 步")
        case .rollingBack:
            figure(PixelServer(light: IslandTheme.danger, blinking: true, pixel: 2), "回滚中", nil)
        case .deployed:
            figure(PixelServer(light: IslandTheme.shell, blinking: false, pixel: 2), "已上线", lane.target?.name)
        case .deployFailed(let failure):
            switch failure.live {
            case .untouched:
                figure(PixelServer(light: IslandTheme.waiting, blinking: false, pixel: 2), "没有上线", "线上没动",
                       detailColor: IslandTheme.waiting)
            case .rolledBack:
                figure(PixelServer(light: IslandTheme.waiting, blinking: false, pixel: 2), "已自动回滚", "线上是原版本",
                       detailColor: IslandTheme.waiting)
            case .rollbackFailed, .touchedNoRollback:
                figure(PixelServer(light: IslandTheme.danger, blinking: true, pixel: 2), "线上需要人看", "点开看原因",
                       detailColor: IslandTheme.danger)
            }
        default:
            restingShipCell(lane)
        }
    }

    static func day(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter.string(from: date)
    }

    @ViewBuilder
    private func restingShipCell(_ lane: WorkshopLane) -> some View {
        if lane.stage == .idle, let last = lane.lastRun, let result = last.deployResult {
            figure(
                PixelServer(light: last.deployed ? IslandTheme.shell : IslandTheme.danger, blinking: false, pixel: 2),
                "上次上线 \(Self.day(last.deployedAt)) \(last.deployed ? "成功" : "失败")",
                last.deployServer,
                detailColor: last.deployed ? nil : IslandTheme.danger
            )
            .help(result)
        } else if let server = lane.target {
            let light = ServerLight(publisher: publisher, server: server)
            figure(
                PixelServer(light: light.color, blinking: light.blinking, pixel: 2),
                server.name,
                "\(server.role.label) · \(light.label)",
                // 生产机用琥珀提醒：对它做的事都要多确认一次。
                detailColor: server.role == .production ? IslandTheme.waiting : nil
            )
        } else if lane.stage == .succeeded {
            dim("选一台服务器")
        } else {
            dim("—")
        }
    }

    /// 图形 + 标题 + 说明。放不下时依次丢掉说明、标题。
    private func figure<Icon: View>(
        _ icon: Icon,
        _ title: String,
        _ detail: String?,
        detailColor: Color? = nil
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    line(title, weight: .medium)
                    if let detail {
                        if let detailColor {
                            line(detail, size: 11, color: detailColor)
                        } else {
                            line(detail, size: 11).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                icon
                line(title, weight: .medium)
            }
            icon.help(title)
        }
    }

    /// 单行、不折行、按自身宽度量的文字。`ViewThatFits` 靠这个宽度判断放不放得下。
    private func line(_ text: String, size: CGFloat = 12, weight: Font.Weight = .regular, color: Color? = nil) -> some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
            .lineLimit(1)
            .fixedSize()
    }

    private func dim(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1)
    }

    // MARK: - 没动静的项目

    private func quietSection(_ lanes: [WorkshopLane]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showQuiet.toggle()
            } label: {
                Label("没有动静的项目 \(lanes.count) 个", systemImage: showQuiet ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if showQuiet {
                FlowLayout(spacing: 6) {
                    ForEach(lanes) { lane in
                        Button { onOpen(.publisher, lane.repo.id) } label: {
                            Text(lane.repo.name)
                                .font(.system(size: 11))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(IslandTheme.surface, in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 16)
    }
}

/// 验收进度条：按比例分成红、琥珀、绿、灰四段。
///
/// 清单有上千条的项目很常见，一条一格画不下；按比例画，
/// 再保证红和琥珀至少有一点宽度 —— 1600 条里有 2 条不通过，那 2 条才是要看的。
struct AcceptanceBar: View {
    let summary: AcceptanceSummary

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            HStack(spacing: 1) {
                segment(summary.disputed, IslandTheme.danger, minimum: 4, width: width)
                segment(summary.claimed, IslandTheme.waiting, minimum: 4, width: width)
                segment(summary.passed, IslandTheme.shell, minimum: 2, width: width)
                Rectangle().fill(IslandTheme.idle.opacity(0.2))
            }
        }
        .frame(maxWidth: 110)
        .frame(height: 5)
        .clipShape(.rect(cornerRadius: 2))
    }

    @ViewBuilder
    private func segment(_ count: Int, _ color: Color, minimum: CGFloat, width: CGFloat) -> some View {
        if count > 0, summary.total > 0 {
            Rectangle().fill(color)
                .frame(width: max(minimum, width * CGFloat(count) / CGFloat(summary.total)))
        }
    }
}

/// 站与站之间的一小段传送带。有东西在送时虚线会流动。
///
/// **不用 `withAnimation(.repeatForever)`。** 那是跟着屏幕刷新率每帧重排的连续动画，
/// 七八条同时跑，实测主线程一直在布局、CPU 100%。这里和岛上的小人一样用低帧率时钟：
/// 每秒走 4 步就看得出在流动，而且静止的传送带完全不占时钟。
private struct Conveyor: View {
    let color: Color?

    var body: some View {
        if let color {
            // 画在固定大小的画布里：画布重绘不会让所在的行重新布局。
            // 用 `TimelineView` 直接驱动 `Path` 时，每次更新都会让整行重排，
            // 旁边那些按宽度试排的文字跟着全部重量一遍，六条传送带就吃掉四分之一个核。
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                belt(color, phase: Int(context.date.timeIntervalSinceReferenceDate * 4) % 7)
            }
        } else {
            belt(IslandTheme.hairline, phase: 0)
        }
    }

    private func belt(_ color: Color, phase: Int) -> some View {
        Canvas { graphics, size in
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height / 2))
            path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            graphics.stroke(
                path, with: .color(color),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 6], dashPhase: -CGFloat(phase))
            )
        }
        .frame(width: 22, height: 4)
    }
}

/// 像素画的包裹：打包那一站的东西。
struct PixelBox: View {
    let color: Color
    var pixel: CGFloat = 2

    private static let rows = [
        "..kkkkkkkk..",
        ".kbbbbbbbbk.",
        "kbbbkkkkbbbk",
        "kbbbbbbbbbbk",
        "kbbbbbbbbbbk",
        "kbbbbbbbbbbk",
        "kbbbbbbbbbbk",
        ".kkkkkkkkkk.",
    ]

    var body: some View {
        Canvas { graphics, _ in
            for (y, row) in Self.rows.enumerated() {
                for (x, character) in row.enumerated() where character != "." {
                    graphics.fill(
                        Path(CGRect(x: CGFloat(x) * pixel, y: CGFloat(y) * pixel, width: pixel, height: pixel)),
                        with: .color(character == "k" ? Color(red: 0.04, green: 0.05, blue: 0.07) : color)
                    )
                }
            }
        }
        .frame(width: 12 * pixel, height: CGFloat(Self.rows.count) * pixel)
    }
}

/// 自动换行的一排小标签。
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, width: width)
        return CGSize(width: proposal.width ?? rows.width, height: rows.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arranged = arrange(subviews, width: bounds.width)
        for (subview, origin) in zip(subviews, arranged.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], width: CGFloat, height: CGFloat) {
        var origins: [CGPoint] = []
        var (x, y, rowHeight, maxWidth): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxWidth = max(maxWidth, x - spacing)
        }
        return (origins, maxWidth, y + rowHeight)
    }
}
