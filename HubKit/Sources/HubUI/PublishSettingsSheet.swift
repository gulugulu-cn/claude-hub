import AppKit
import HubProjects
import HubPublisher
import SwiftUI

/// 一个项目「怎么发」的设置：配一次，之后发布页上只剩一个按钮。
///
/// 以前这些全摊在发布页上，加上十几个手册和历史，人找不到「发布」在哪。
struct PublishSettingsSheet: View {
    @Bindable var publisher: PublisherStore
    let repoID: String
    let projectName: String
    /// 用来读标签、找 GitHub 仓库。
    let sourcePath: String?

    @Environment(\.dismiss) private var dismiss
    @State private var suggestedTagFormat: String?

    private var config: ProjectPublishConfig { publisher.config(forKey: repoID) }

    private func binding<Value>(_ path: WritableKeyPath<ProjectPublishConfig, Value>) -> Binding<Value> {
        Binding(
            get: { config[keyPath: path] },
            set: { new in
                var updated = config
                updated[keyPath: path] = new
                publisher.setConfig(updated, forKey: repoID)
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                targetSection
                versionSection
                engineSection
                if publisher.maintenance != nil || !publisher.skillCatalog.isEmpty {
                    PublishPlaybookSection(publisher: publisher, repoID: repoID, projectName: projectName)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("改动会自动保存。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        // 不定死高度：主窗口小的时候 sheet 比窗口还高，底部的「完成」会被截掉。表单自己会滚。
        .frame(width: 620)
        .frame(minHeight: 320, idealHeight: 560, maxHeight: 640)
        .task {
            guard let sourcePath else { return }
            suggestedTagFormat = await Task.detached { ReleaseTagger.suggestFormat(repository: sourcePath) }.value
        }
    }

    // MARK: - 发到哪

    private var targetSection: some View {
        Section {
            ServerPicker(title: "部署到", servers: publisher.servers, selection: binding(\.targetServerID))
            CommitField(title: "部署目录", prompt: "服务器上的绝对路径，例如 /srv/app", value: config.remotePath) {
                binding(\.remotePath).wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            CommitField(title: "健康检查", prompt: "可选，例如 https://example.com/health", value: config.healthCheckURL) {
                binding(\.healthCheckURL).wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            CommitField(title: "部署说明", prompt: "容器名、怎么替换、怎么验证、注意事项", value: config.notes, multiline: true) {
                binding(\.notes).wrappedValue = $0
            }
        } header: {
            Text("\(projectName) · 发到哪")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
        } footer: {
            Text("部署说明会交给 AI，写清楚这个项目怎么部署最管用。不要写密码。")
        }
    }

    // MARK: - 版本与合并

    private var versionSection: some View {
        Section {
            CommitField(title: "标签格式", prompt: suggestedTagFormat.map { "例如 \($0)" } ?? "可选，例如 v1.2.{n}", value: config.tagFormat) {
                binding(\.tagFormat).wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if config.tagFormat.isEmpty, let suggestedTagFormat {
                HStack {
                    Text("按现有标签推测是 \(suggestedTagFormat)").foregroundStyle(.secondary)
                    Spacer()
                    Button("用这个") { binding(\.tagFormat).wrappedValue = suggestedTagFormat }
                }
            }
            GitHubAuthRow(sourcePath: sourcePath)
        } header: {
            Text("版本与合并 PR")
        } footer: {
            Text("{n} 是自动递增的数字。填了格式，发布打包成功后会自动打下一个标签并推到远程；不填就按提交号发布、不打标签。合并 PR 用的是本机 gh 登录的 GitHub 账号。")
        }
    }

    // MARK: - AI

    private var engineSection: some View {
        Section("AI 与打包") {
            Picker("AI 引擎", selection: binding(\.engine)) {
                Text("Claude Code").tag(AgentEngine.claude)
                Text("Codex").tag(AgentEngine.codex)
            }
            Picker("打包方式", selection: binding(\.buildMode)) {
                ForEach(BuildMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if config.buildMode == .remote {
                ServerPicker(title: "构建机", servers: publisher.buildServers, selection: binding(\.buildServerID))
            }
        }
    }
}

struct ServerPicker: View {
    let title: String
    let servers: [PublishServer]
    @Binding var selection: UUID?

    var body: some View {
        if servers.isEmpty {
            LabeledContent(title, value: "先到「服务器」页添加")
        } else {
            Picker(title, selection: $selection) {
                Text("未选择").tag(UUID?.none)
                ForEach(servers) { server in
                    Text("\(server.name)（\(server.role.label)）").tag(UUID?.some(server.id))
                }
            }
        }
    }
}

/// GitHub 登录状态：没装 gh、没登录、没有这个仓库的写权限，都在这一行说清楚并给出下一步。
///
/// 登录走 gh 自己的网页授权：App 只把一次性验证码摆出来、打开浏览器，token 由 gh 存进钥匙串，App 不经手。
struct GitHubAuthRow: View {
    let sourcePath: String?

    @State private var auth: GitHubAuth?
    @State private var slug: String?
    @State private var login: GitHubCLI.WebLogin?
    @State private var code: String?
    @State private var checking = false

    var body: some View {
        LabeledContent("GitHub") {
            HStack(spacing: 8) {
                if checking { ProgressView().controlSize(.small) }
                status
            }
        }
        .task { await refresh() }
    }

    @ViewBuilder
    private var status: some View {
        if let code {
            Text("在浏览器里输入 \(code)").font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Button("复制") { Clipboard.copy(code) }
            Button("取消") { cancelLogin() }
        } else {
            switch auth {
            case .none:
                EmptyView()
            case .notInstalled:
                PublishStyle.status("没装 gh", color: IslandTheme.waiting)
                Button("复制安装命令") { Clipboard.copy("brew install gh") }
                    .help("在终端里运行 brew install gh，装好后回来点「重新检查」")
                Button("重新检查") { Task { await refresh() } }
            case .loggedOut:
                PublishStyle.status("没登录", color: IslandTheme.waiting)
                Button("登录 GitHub", action: startLogin)
            case .loggedIn(let login):
                PublishStyle.status(slug.map { "\(login) · 能合并 \($0)" } ?? login, color: IslandTheme.shell)
            case .noPushAccess(let login, let repo):
                PublishStyle.status("\(login) 没有 \(repo) 的写权限，合不了 PR", color: IslandTheme.danger)
                Button("换个账号登录", action: startLogin)
            }
        }
    }

    private func refresh() async {
        checking = true
        let path = sourcePath
        let result = await Task.detached { () -> (String?, GitHubAuth) in
            let slug = path.flatMap { GitHubCLI.repoSlug(repository: $0) }
            return (slug, GitHubCLI.auth(repoSlug: slug))
        }.value
        slug = result.0
        auth = result.1
        checking = false
    }

    private func startLogin() {
        Task {
            checking = true
            guard let started = await Task.detached(operation: { GitHubCLI.startWebLogin() }).value else {
                checking = false
                auth = .loggedOut
                return
            }
            login = started
            code = started.code
            checking = false
            _ = await Task.detached { started.wait() }.value
            login = nil
            code = nil
            await refresh()
        }
    }

    private func cancelLogin() {
        login?.cancel()
        login = nil
        code = nil
    }
}

/// 「改完才提交」的表单输入框：回车或失焦才保存，值没变不保存。
/// 每敲一个字就写一次加密库没有必要。
struct CommitField: View {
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
                .lineLimit(multiline ? 3...12 : 1...1)
                .frame(maxWidth: 340)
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
