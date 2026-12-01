import HubProjects
import HubPublisher
import SwiftUI

/// 发布页。
///
/// 三个页签都用系统的分组表单：标签在左、内容在右，和「系统设置」一个样子。
/// 不再用一张张灰卡片 —— 卡片套卡片再加两层侧栏，一屏里全是框。
struct PublisherPane: View {
    @Bindable var publisher: PublisherStore
    @Bindable var projects: ProjectStore
    /// 「项目」页签里选中的仓库。由主窗口持有：车间里点某个项目要能直接落到它上面。
    @Binding var selection: String?

    @State private var tab: PublisherTab = .publish

    enum PublisherTab: String, CaseIterable {
        case publish = "项目"
        case servers = "服务器"
        case engines = "AI 引擎"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("发布").font(.system(size: 28, weight: .bold, design: .rounded))
                Spacer()
                Picker("", selection: $tab) {
                    ForEach(PublisherTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)
            VaultStateBanner(state: publisher.vaultState)
            // 写加密库失败以前只在「AI 引擎」页显示：在别的页签勾掉一个手册、换一把 Key 没存上，
            // 界面上什么都看不出来，下次打开又是原样。放到所有页签上面。
            if let error = publisher.saveError {
                PublishStyle.problem(error)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            Divider()

            switch tab {
            case .publish:
                PublishProjectsView(publisher: publisher, projects: projects, selection: $selection)
            case .servers:
                PublishServersView(publisher: publisher)
            case .engines:
                PublishEnginesView(publisher: publisher)
            }
        }
        .onAppear {
            publisher.refreshInstallStates()
            publisher.locateMaintenance(projects: projects.projects)
            publisher.refreshLastRuns()
        }
        // 从车间点进来时，不管上次停在哪个页签，都回到「项目」。
        .onChange(of: selection) { _, new in if new != nil { tab = .publish } }
    }
}

/// 发布页里通用的小零件。
enum PublishStyle {
    /// 深色底板。发布页里「会动的东西」（机器、进度）都放在这上面。
    static let panel = IslandTheme.panel

    /// 状态前面的小圆点。颜色只用来表达状态，不做装饰。
    static func status(_ text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
        }
    }

    static func problem(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(IslandTheme.danger)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 表单里的输入框。带边框：分组表单默认的无边框输入框，提示文字和已填的值
    /// 颜色一样，分不清哪些填了、哪些没填。
    static func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: 320)
        }
    }

    /// 主按钮的悬停反馈。macOS 的大按钮悬停时没有任何变化，人会以为点不了。
    struct HoverFeedback: ViewModifier {
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        func body(content: Content) -> some View {
            content
                .brightness(hovering && enabled ? 0.1 : 0)
                .scaleEffect(hovering && enabled ? 1.02 : 1)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .pointerStyle(enabled ? .link : nil)
                .onHover { hovering = $0 }
        }
    }

    /// 没选东西时右边的占位。
    static func placeholder(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 30, weight: .light)).foregroundStyle(.tertiary)
            Text(text).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// API Key、CLI 和隔离测试。
///
/// 界面要说清一件事：**这里的 Key 和本机的 Claude / Codex 登录无关。**
/// 否则用户会以为填了这里，终端里的会话也改走 API 计费了。
struct PublishEnginesView: View {
    @Bindable var publisher: PublisherStore

    var body: some View {
        Form {
            ForEach(AgentEngine.allCases, id: \.self) { engine in
                EngineSection(publisher: publisher, engine: engine)
            }
            Section {
            } footer: {
                Text("这里的 Key 只给发布用的沙盒，和本机终端里登录的 Claude、Codex 无关。建议用发布专用、设了限额的 Key。")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EngineSection: View {
    @Bindable var publisher: PublisherStore
    let engine: AgentEngine

    @State private var draft = ""
    @State private var replacing = false

    private var name: String { engine == .claude ? "Claude Code" : "Codex" }
    private var vendor: String { engine == .claude ? "Anthropic" : "OpenAI" }

    var body: some View {
        Section(name) {
            LabeledContent("API Key") { keyControls }
            LabeledContent("CLI") { installControls }
            LabeledContent("隔离测试") { testControls }
        }
    }

    // MARK: - Key

    @ViewBuilder
    private var keyControls: some View {
        if publisher.vaultState == .pending {
            // Key 多半已经存着，只是钥匙串还没放行；这时让人重新粘贴只会得到「保存失败」。
            Text("等钥匙串授权…").foregroundStyle(.secondary)
        } else if publisher.hasKey(for: engine), !replacing {
            HStack(spacing: 8) {
                Text("已保存 \(publisher.keyHint(for: engine) ?? "")").foregroundStyle(.secondary)
                Button("更换") { replacing = true }
                Button("删除") { publisher.removeKey(for: engine) }
            }
        } else {
            HStack(spacing: 8) {
                SecureField("", text: $draft, prompt: Text("粘贴 \(vendor) API Key"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 300)
                    .onSubmit(save)
                Button("保存", action: save)
                    .disabled(
                        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !publisher.vaultState.canWrite
                    )
                if replacing {
                    Button("取消") {
                        draft = ""
                        replacing = false
                    }
                }
            }
        }
    }

    private func save() {
        // 回车提交绕得过按钮的 disabled。
        guard publisher.vaultState.canWrite, publisher.setKey(draft, for: engine) else { return }
        draft = ""
        replacing = false
    }

    // MARK: - CLI

    @ViewBuilder
    private var installControls: some View {
        switch publisher.installState(for: engine) {
        case .notInstalled:
            Button("下载（约 120 MB）") { publisher.install(engine) }
        case .downloading(let fraction):
            HStack(spacing: 8) {
                ProgressView(value: fraction).frame(width: 160)
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
                Button("取消") { publisher.cancelInstall(engine) }
            }
        case .installed(let version):
            Text("已安装 \(version)").foregroundStyle(.secondary)
        case .failed(let reason):
            VStack(alignment: .trailing, spacing: 4) {
                PublishStyle.problem(reason)
                Button("重试") { publisher.install(engine) }
            }
        }
    }

    // MARK: - 测试

    private var testControls: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                testStatus
                Button(publisher.isVerified(engine) ? "重新测试" : "测试连接") { publisher.test(engine) }
                    .disabled(!publisher.canTest(engine))
            }
            testDetail
        }
    }

    @ViewBuilder
    private var testStatus: some View {
        if publisher.testState(for: engine) == .running {
            ProgressView().controlSize(.small)
            Text("正在沙盒里调用模型…").foregroundStyle(.secondary)
        } else if publisher.isVerified(engine) {
            PublishStyle.status("已通过", color: IslandTheme.shell)
        }
    }

    @ViewBuilder
    private var testDetail: some View {
        switch publisher.testState(for: engine) {
        case .finished(.keyRejected):
            PublishStyle.problem("\(vendor) 拒绝了这个 Key，请检查后更换。")
        case .finished(.keyExposed):
            PublishStyle.problem("AI 的 shell 能读到 Key，这个引擎暂时不能用于发布。")
        case .finished(.failed(let reason)):
            PublishStyle.problem("测试失败：\(reason)")
        case .finished(.passed), .running:
            EmptyView()
        case .idle:
            if !publisher.isVerified(engine) {
                Text(testHint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var testHint: String {
        if publisher.canTest(engine) { return "确认 Key 可用、AI 的 shell 读不到 Key。通过后才能发布，会产生少量费用。" }
        // 钥匙串没交出主密钥时 Key 其实在，只是还读不到。
        if publisher.vaultState == .pending { return "等钥匙串授权后才能读到已保存的 Key。" }
        var missing: [String] = []
        if !publisher.hasKey(for: engine) { missing.append("填写 API Key") }
        if case .installed = publisher.installState(for: engine) {} else { missing.append("下载 CLI") }
        return missing.joined(separator: "并") + "后可以测试。"
    }
}
