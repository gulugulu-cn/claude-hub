import AppKit
import HubProjects
import HubPublisher
import SwiftUI

/// 一次发布的进度、计划、产物和日志。
struct PublishRunSections: View {
    let session: PublishSession
    let approveProblem: String?
    let deployProblem: String?
    let targetName: String?
    let approve: () -> Void
    let deploy: () -> Void

    /// 一键发布时计划默认收起：人不用逐条审。停下来要人看的时候自动展开。
    @State private var planExpanded = false

    var body: some View {
        progressSection
        if let plan = session.plan { planSection(plan) }
        if !session.artifacts.isEmpty { artifactsSection }
    }

    // MARK: - 进度

    private var progressSection: some View {
        Section {
            if let current = trackIndex {
                StageTrack(steps: trackSteps, current: current, running: session.stage.isRunning, failed: trackFailed)
            }
            if !session.mergedPullRequests.isEmpty {
                LabeledContent("已合并", value: session.mergedPullRequests.map { "#\($0)" }.joined(separator: "、"))
            }
            if session.stage == .merging {
                // 合并前的快照说的是旧提交，这时候摆出来像是要发旧版本。
                LabeledContent("发布内容", value: "合并完取目标分支的最新提交")
            } else if let snapshot = session.snapshot {
                LabeledContent("发布内容", value: "\(snapshot.branch ?? "游离 HEAD") · \(versionLabel)")
            }
            if let tag = session.releaseTag {
                LabeledContent("版本标签", value: "已打 \(tag) 并推到远程")
            } else if let tag = session.plannedTag {
                LabeledContent("版本标签", value: "\(tag)（打包成功后打）")
            }
            if !session.toolchains.isEmpty {
                LabeledContent("沙盒里的工具", value: session.toolchains.map(\.name).joined(separator: "、"))
            }
            if session.costUSD > 0 {
                LabeledContent("模型费用", value: String(format: "约 $%.2f", session.costUSD))
            }
            if !session.skillsUsed.isEmpty {
                LabeledContent("部署手册", value: session.skillsUsed.map { "\($0.name)（\($0.sha)）" }.joined(separator: "、"))
            }
            if case .failed(let reason) = session.stage {
                PublishStyle.problem(reason)
            }
            if case .deployFailed(let failure) = session.stage {
                failureCard(failure)
            }
            if session.stage == .deployed {
                deployedCard
            }
            // 确认按钮是灰的时候，原因必须就在按钮旁边，不能让人滚到下面的计划里去找。
            if session.stage == .awaitingApproval, !session.holds.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("AI 的计划需要你看一眼，确认没问题再继续", systemImage: "hand.raised.fill")
                        .foregroundStyle(IslandTheme.waiting)
                    ForEach(session.holds, id: \.self) { hold in
                        Text("· \(hold)").font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if session.stage == .awaitingApproval, let plan = session.plan {
                if !plan.canBuild {
                    PublishStyle.problem(
                        plan.blockers.isEmpty
                            ? "计划里没有打包步骤，没法执行。"
                            : "AI 认为现在发不了：" + plan.blockers.joined(separator: "；")
                    )
                } else if let approveProblem {
                    PublishStyle.problem("确认前还要：\(approveProblem)")
                }
            }
            if session.stage == .succeeded, !session.buildNotes.isEmpty {
                Text(session.buildNotes).foregroundStyle(.secondary)
            }
            actions
        } header: {
            Text(title)
        }
    }

    /// 打的是标签就写标签：人记得的是 hj_v2.162.0，不是 ef510a4。
    private var versionLabel: String {
        guard let snapshot = session.snapshot else { return "" }
        if let tag = snapshot.tag, snapshot.commitsSinceTag == 0 { return "\(tag)（\(snapshot.shortCommit)）" }
        return snapshot.shortCommit
    }

    private var title: String {
        switch session.stage {
        case .idle: return ""
        case .merging: return "正在合并 PR"
        case .exporting: return "正在导出源码"
        case .planning: return "AI 正在看改动、写计划"
        case .awaitingApproval: return session.holds.isEmpty ? "等你确认计划" : "停下来了：计划需要你看一眼"
        case .tagging: return "正在打标签"
        case .building: return "正在打包"
        case .succeeded: return "打包完成"
        case .failed: return "没有完成"
        case .cancelled: return "已取消"
        case .deploying(let index):
            let total = session.plan?.deploy.count ?? 0
            if index < 0 { return "正在检查磁盘、上传产物到 \(session.deployServerName ?? "服务器")" }
            if index >= total { return "健康检查" }
            return "正在部署：第 \(index + 1)/\(total) 步"
        case .rollingBack(let index): return "出错了，正在自动回滚：第 \(index + 1) 步"
        case .deployed: return "已上线"
        case .deployFailed(let failure):
            switch failure.live {
            case .untouched: return "没有上线"
            case .rolledBack: return "上线失败，已自动回滚"
            case .rollbackFailed: return "线上可能处在中间状态"
            case .touchedNoRollback: return "上线失败，线上已被改动"
            }
        }
    }

    /// 结论先说线上怎么样，再说哪一步出的错。上次第 3 步备份就失败了、线上根本没动，
    /// 界面却摆出红色的「执行回滚」，人第一反应是线上坏了。
    private func failureCard(_ failure: PublishSession.DeployFailure) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch failure.live {
            case .untouched:
                Label("线上没动，还是原来的版本", systemImage: "checkmark.shield")
                    .foregroundStyle(IslandTheme.shell)
            case .rolledBack:
                Label(failure.rollbackDetail ?? "已自动回滚，线上是原来的版本", systemImage: "arrow.uturn.backward.circle")
                    .foregroundStyle(IslandTheme.shell)
            case .rollbackFailed:
                Label("\(failure.rollbackDetail ?? "回滚失败")。线上可能处在中间状态，需要人上去看。",
                      systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(IslandTheme.danger).bold()
            case .touchedNoRollback:
                Label("线上已经被改动，计划里没有回滚步骤，需要人上去看。", systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(IslandTheme.danger).bold()
            }
            Text(failure.reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deployedCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("已上线 \(versionLabel) 到 \(session.deployServerName ?? "服务器")", systemImage: "checkmark.seal.fill")
                .foregroundStyle(IslandTheme.shell)
            ForEach(session.deployWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(IslandTheme.waiting)
            }
        }
    }

    /// 合不合 PR、打不打标签，进度条的段数不一样。
    private var trackSteps: [String] {
        var steps: [String] = []
        if session.mergesPullRequests { steps.append("合并") }
        steps += ["计划", "打包"]
        if session.tagsRelease { steps.append("打标签") }
        steps += ["传输", "部署", "检查"]
        return steps
    }

    private var trackIndex: Int? {
        let steps = trackSteps
        func at(_ name: String) -> Int { steps.firstIndex(of: name) ?? 0 }
        switch session.stage {
        case .merging: return at("合并")
        case .exporting, .planning, .awaitingApproval: return at("计划")
        case .building: return at("打包")
        case .tagging: return at("打标签")
        case .succeeded: return at("传输")
        case .deploying(let index):
            let total = session.plan?.deploy.count ?? 0
            return index < 0 ? at("传输") : (index >= total ? at("检查") : at("部署"))
        case .rollingBack: return at("部署")
        case .deployed: return steps.count
        case .deployFailed: return session.deploySteps.isEmpty ? at("传输") : at("部署")
        case .idle, .failed, .cancelled: return nil
        }
    }

    private var trackFailed: Bool {
        if case .deployFailed = session.stage { return true }
        return false
    }

    private var actions: some View {
        HStack {
            Spacer()
            switch session.stage {
            case .exporting, .planning, .building:
                Button("取消") { session.cancel() }
            case .merging, .tagging:
                // 合到一半、标签推到一半掐掉，远程留下什么说不清。让它做完。
                ProgressView().controlSize(.small)
            case .awaitingApproval:
                Button("放弃") { session.discard() }
                Button(session.holds.isEmpty
                       ? (session.plan?.deploy.isEmpty == false ? "确认发布到 \(targetName ?? "服务器")" : "确认，开始打包")
                       : "看过了，继续发布",
                       action: approve)
                    .buttonStyle(.borderedProminent)
                    .disabled(approveProblem != nil)
                    .help("之后自动打包、上传、部署、检查")
            case .succeeded:
                if let deployProblem, session.canDeploy {
                    Text(deployProblem).font(.caption).foregroundStyle(.secondary)
                }
                Button("清理并重来") { session.discard() }
                Button("在 Finder 中显示产物", action: showArtifacts)
                if session.canDeploy {
                    Button("上线到 \(targetName ?? "服务器")", action: deploy)
                        .buttonStyle(.borderedProminent)
                        .disabled(deployProblem != nil)
                }
            case .deploying:
                ProgressView().controlSize(.small)
                Button("取消") { session.cancel() }
                    .help("当前这一步跑完就停；已经改过线上的话会自动回滚")
            case .rollingBack:
                ProgressView().controlSize(.small)
            case .deployed:
                Button("在 Finder 中显示产物", action: showArtifacts)
                Button("清理") { session.discard() }
            case .deployFailed:
                Button("清理") { session.discard() }
                if session.canRedeploy {
                    Button("重新上线", action: deploy)
                        .buttonStyle(.borderedProminent)
                        .disabled(deployProblem != nil)
                        .help("用同一份产物再上一次，不重新写计划、不重新打包")
                }
            case .failed, .cancelled:
                Button("清理并重来") { session.discard() }
            case .idle:
                EmptyView()
            }
        }
    }

    private func showArtifacts() {
        if let directory = session.outputDirectory {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
        }
    }

    // MARK: - 计划

    private func planSection(_ plan: PublishPlan) -> some View {
        Section {
            DisclosureGroup(isExpanded: Binding(
                get: { planExpanded || session.stage == .awaitingApproval },
                set: { planExpanded = $0 }
            )) {
                planBody(plan)
            } label: {
                Text(plan.summary.isEmpty ? "AI 的计划" : plan.summary)
                    .lineLimit(planExpanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("AI 的计划")
        }
    }

    @ViewBuilder
    private func planBody(_ plan: PublishPlan) -> some View {
        Group {
            ForEach(plan.blockers, id: \.self) { blocker in
                Label(blocker, systemImage: "xmark.octagon").foregroundStyle(IslandTheme.danger)
            }
            steps(plan.build, title: "打包步骤（本机沙盒里）", dimmed: false)
            if !plan.artifacts.isEmpty {
                LabeledContent("产物", value: plan.artifacts.joined(separator: "、"))
            }
            steps(plan.deploy, title: "部署步骤（在目标服务器上依次执行）", dimmed: false, showPhase: true,
                  records: session.deploySteps.filter { !$0.rollback })
            steps(plan.rollback, title: "回滚步骤（线上改动之后出错时自动执行）", dimmed: true,
                  records: session.deploySteps.filter(\.rollback))
            ForEach(plan.risks, id: \.self) { risk in
                Label(risk, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func steps(_ steps: [PublishPlan.Step], title: String, dimmed: Bool, showPhase: Bool = false,
                       records: [PublishSession.DeployStepRecord] = []) -> some View {
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if showPhase { PhaseTag(phase: step.phase) }
                            Text("\(index + 1). \(step.title)")
                            if let done = records[safe: index] {
                                Image(systemName: done.status == 0 ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(done.status == 0 ? IslandTheme.shell : IslandTheme.danger)
                                    .help(done.status == 0 ? String(format: "用时 %.1f 秒", done.seconds) : "退出码 \(done.status)")
                            }
                        }
                        if !step.command.isEmpty {
                            Text(step.command)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // 运行时不再逐条停下，危险命令只能在确认计划时看清楚。
                        if showPhase, DeployRules.isDangerous(step.command, uploadDirectory: session.uploadDirectory) {
                            Label("这条命令会删东西或停服务，确认前看一眼", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(IslandTheme.waiting)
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
}

/// 发布进度的抽屉：从发布页左边滑出来，盖住项目列表。
///
/// 以前进度、计划、日志都排在「来源」下面的同一个表单里，窗口一小就得滚好几屏，
/// 日志只有 220 点高，看不全。抽屉里上半是进度和计划（自己滚），下半整块给日志。
struct PublishRunDrawer: View {
    let session: PublishSession
    let projectName: String
    let approveProblem: String?
    let deployProblem: String?
    let targetName: String?
    let approve: () -> Void
    let deploy: () -> Void
    let close: () -> Void

    /// 日志面板开着没有。记住人的选择：收起来之后下次发布也别再弹出来。
    @AppStorage("publisher.runLogOpen") private var logOpen = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("发布 · \(projectName)").font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { logOpen.toggle() }
                } label: {
                    Label(logOpen ? "收起日志" : "日志", systemImage: "sidebar.right")
                }
                .help(logOpen ? "收起右边的日志，进度占满整页" : "在右边打开日志")
                Button(action: close) {
                    Label("收起", systemImage: "sidebar.left")
                }
                .help("收起进度，回到项目列表；发布在后台接着跑")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            // 日志放右边、和进度并排：以前压在底部，盖住步骤下面的按钮（取消、确认上线）。
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    Form {
                        PublishRunSections(
                            session: session, approveProblem: approveProblem, deployProblem: deployProblem,
                            targetName: targetName, approve: approve, deploy: deploy
                        )
                    }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    .frame(maxWidth: .infinity)
                    if logOpen {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("日志").font(.caption).foregroundStyle(.secondary)
                            PublishLogView(session: session)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(width: max(240, min(max(320, geometry.size.width * 0.42), geometry.size.width - 420)))
                        .background(.black.opacity(0.15))
                        .transition(.move(edge: .trailing))
                    }
                }
            }
        }
        .background(IslandTheme.panel)
    }
}

/// 发布日志，自动滚到最新一行。
struct PublishLogView: View {
    let session: PublishSession

    var body: some View {
        if session.log.isEmpty {
            Text("还没有日志").font(.caption).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            lines
        }
    }

    private var lines: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(session.log) { line in
                        logText(line).id(line.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { if let last = session.log.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
            .onChange(of: session.log.last?.id) { _, last in
                if let last { proxy.scrollTo(last, anchor: .bottom) }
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

/// 计划 → 确认 → 打包 → 传输 → 部署 → 检查。一眼看出走到哪了、后面还有什么、断在哪。
private struct StageTrack: View {
    let steps: [String]
    let current: Int
    let running: Bool
    var failed = false

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                HStack(spacing: 5) {
                    marker(index)
                    Text(title).foregroundStyle(index <= current ? .primary : .tertiary)
                }
                // 窄窗口下连线该先缩，两个字的步骤名不能被挤成竖排。
                .fixedSize()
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
        } else if index == current, failed {
            Image(systemName: "xmark.circle.fill").foregroundStyle(IslandTheme.danger)
        } else if index == current, running {
            ProgressView().controlSize(.small)
        } else if index == current {
            Image(systemName: "circle.inset.filled").foregroundStyle(IslandTheme.busy)
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}

/// 部署步骤属于哪一段。替换之前的出错不回滚，之后的才回滚，所以要让人看得到分界线在哪。
private struct PhaseTag: View {
    let phase: PublishPlan.Step.Phase?

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.15), in: .capsule)
            .help(phase == nil ? "AI 没标这一步属于哪一段，按「切换」对待：出错会回滚" : "")
    }

    private var label: String {
        switch phase {
        case .prepare: return "准备"
        case .switch: return "切换"
        case .verify: return "检查"
        case .cleanup: return "清理"
        case nil: return "切换?"
        }
    }

    private var color: Color {
        switch phase {
        case .prepare, .cleanup: return .secondary
        case .switch, nil: return IslandTheme.waiting
        case .verify: return IslandTheme.busy
        }
    }
}
