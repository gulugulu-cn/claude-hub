import HubPublisher
import SwiftUI

/// 服务器管理：左边列表，右边选中那台的详情。和「项目」页签同一个布局。
///
/// 以前上面是一排像素机器磁贴、下面一长串表单（连接信息 + 三行指纹 + 体检 + 保存按钮），
/// SSH Key 还在另一个页签。东西太多，人找不到「这台机器能不能连」这一句话。
/// 现在详情只剩两块：连接（地址、Key、角色）和状态（指纹、体检），细节默认折叠。
struct PublishServersView: View {
    @Bindable var publisher: PublisherStore

    @State private var selection: UUID?
    /// 正在新建的服务器，保存前不在列表里。
    @State private var creating: PublishServer?
    @State private var importing = false

    private var selected: PublishServer? {
        publisher.servers.first { $0.id == selection }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .onAppear {
            if selection == nil { selection = publisher.servers.first?.id }
        }
    }

    // MARK: - 列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { creating == nil && !importing ? selection : nil },
                set: { new in
                    creating = nil
                    importing = false
                    selection = new
                }
            )) {
                ForEach(publisher.servers) { server in
                    let light = ServerLight(publisher: publisher, server: server)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.name).lineLimit(1)
                        HStack(spacing: 5) {
                            Circle().fill(light.color).frame(width: 6, height: 6)
                            Text("\(server.role.label) · \(light.label)")
                                .font(.caption)
                                // 生产机用琥珀提醒：对它做的事都要多看一眼。
                                .foregroundStyle(server.role == .production ? IslandTheme.waiting : .secondary)
                        }
                    }
                    .tag(server.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            Divider()
            HStack(spacing: 6) {
                Button {
                    selection = nil
                    importing = false
                    creating = PublishServer()
                } label: {
                    Label("添加", systemImage: "plus")
                }
                if publisher.maintenance != nil {
                    Button {
                        selection = nil
                        creating = nil
                        importing = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                    .help("从 server-maintenance 的 servers.yaml 和 ~/.ssh/config 导入")
                }
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(10)
        }
        .frame(width: 230)
    }

    @ViewBuilder
    private var detail: some View {
        if importing, let maintenance = publisher.maintenance {
            MaintenanceImportView(publisher: publisher, maintenance: maintenance) {
                importing = false
                selection = publisher.servers.first?.id
            }
        } else if let creating {
            ServerDetail(publisher: publisher, server: creating, isNew: true) { saved in
                self.creating = nil
                selection = saved?.id
            }
            .id(creating.id)
        } else if let selected {
            ServerDetail(publisher: publisher, server: selected, isNew: false) { saved in
                if saved == nil { selection = publisher.servers.first?.id }
            }
            .id(selected.id)
        } else {
            PublishStyle.placeholder("server.rack", "点左下角「添加」加第一台服务器")
        }
    }
}

/// 一台服务器此刻该亮什么灯。
struct ServerLight {
    var color: Color
    var label: String
    var blinking = false

    @MainActor
    init(publisher: PublisherStore, server: PublishServer) {
        switch publisher.connectionStates[server.id] {
        case .running:
            self.init(color: IslandTheme.busy, label: "体检中", blinking: true)
        case .finished(.connected):
            if publisher.health(serverID: server.id)?.needsAttention == true {
                self.init(color: IslandTheme.waiting, label: "需要留意")
            } else {
                self.init(color: IslandTheme.shell, label: "正常")
            }
        case .finished:
            self.init(color: IslandTheme.danger, label: "连不上")
        case nil:
            let ready = publisher.canTestConnection(serverID: server.id)
            self.init(color: IslandTheme.idle.opacity(ready ? 0.55 : 0.25), label: ready ? "未体检" : "未配好")
        }
    }

    init(color: Color, label: String, blinking: Bool = false) {
        self.color = color
        self.label = label
        self.blinking = blinking
    }
}

/// 像素画的机架服务器：三层，每层一颗指示灯。
///
/// 每个像素占整数个 pt，理由同岛上的小人：半像素边缘会发灰。
/// 只有体检中才闪，平时不起时钟 —— 常驻 App 的耗电来自唤醒频率。
struct PixelServer: View {
    let light: Color
    let blinking: Bool
    var pixel: CGFloat = 3

    private static let rows = [
        ".kkkkkkkkkkkkkk.",
        "kcccccccccccccck",
        "kchhhhhhhhhhhhck",
        "kc0cdcvvvvvvvvck",
        "kcccccccccccccck",
        "kc1cdcvvvvvvvvck",
        "kcccccccccccccck",
        "kc2cdcvvvvvvvvck",
        "kcccccccccccccck",
        ".kkkkkkkkkkkkkk.",
        "..kk........kk..",
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.3, paused: !blinking)) { context in
            let tick = blinking ? Int(context.date.timeIntervalSinceReferenceDate / 0.3) : 0
            Canvas { graphics, _ in
                for (y, row) in Self.rows.enumerated() {
                    for (x, character) in row.enumerated() {
                        guard let color = color(for: character, tick: tick) else { continue }
                        graphics.fill(
                            Path(CGRect(x: CGFloat(x) * pixel, y: CGFloat(y) * pixel, width: pixel, height: pixel)),
                            with: .color(color)
                        )
                    }
                }
            }
            .frame(width: 16 * pixel, height: CGFloat(Self.rows.count) * pixel)
        }
    }

    private func color(for character: Character, tick: Int) -> Color? {
        switch character {
        case "k": return Color(red: 0.04, green: 0.05, blue: 0.07)
        case "c": return Color(red: 0.24, green: 0.27, blue: 0.34)
        case "h": return Color(red: 0.36, green: 0.40, blue: 0.50)
        case "v": return Color(red: 0.15, green: 0.17, blue: 0.22)
        case "d": return Color(red: 0.12, green: 0.13, blue: 0.17)
        case "0", "1", "2":
            // 体检中三颗灯轮流亮，像硬盘在读。
            let unit = Int(String(character)) ?? 0
            return !blinking || (tick + unit) % 3 != 0 ? light : Color(red: 0.12, green: 0.13, blue: 0.17)
        default: return nil
        }
    }
}

/// 用量条：绿、琥珀、红三档，和状态灯同一套颜色。
private struct HealthGauge: View {
    let title: String
    let fraction: Double?
    let value: String

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                if let fraction {
                    Capsule()
                        .fill(.quaternary)
                        .frame(width: 140, height: 6)
                        .overlay(alignment: .leading) {
                            Capsule().fill(color(fraction)).frame(width: 140 * min(max(fraction, 0.02), 1), height: 6)
                        }
                }
                Text(value).monospacedDigit().frame(minWidth: 120, alignment: .trailing)
            }
        }
    }

    private func color(_ fraction: Double) -> Color {
        fraction >= 0.9 ? IslandTheme.danger : fraction >= 0.7 ? IslandTheme.waiting : IslandTheme.shell
    }
}

/// 一台服务器：连接（地址、Key、角色）和状态（指纹、体检）。
///
/// 已有的服务器改完就存（回车或离开输入框），不再有「保存」按钮：
/// 以前改了 Key 忘点保存，回到项目页还是「还没有选 SSH Key」。新建的要先填齐再「添加」。
private struct ServerDetail: View {
    @Bindable var publisher: PublisherStore
    let server: PublishServer
    let isNew: Bool
    /// 新建保存、取消或删除后回调。参数是保存后的服务器，nil = 取消或已删除。
    let onFinish: (PublishServer?) -> Void

    @State private var draft: PublishServer
    @State private var error: String?
    @State private var showFingerprints = false
    @State private var showHealth = false
    @State private var confirmingDelete = false

    init(
        publisher: PublisherStore,
        server: PublishServer,
        isNew: Bool,
        onFinish: @escaping (PublishServer?) -> Void
    ) {
        self.publisher = publisher
        self.server = server
        self.isNew = isNew
        self.onFinish = onFinish
        _draft = State(initialValue: server)
    }

    var body: some View {
        Form {
            connectionSection
            if !isNew {
                statusSection
                if let health = publisher.health(serverID: server.id), !health.containerList.isEmpty {
                    DeployedProjectsSection(publisher: publisher, server: server, projects: health.projects)
                }
                Section {
                    HStack {
                        Spacer()
                        Button("删除这台服务器", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: server) { _, new in draft = new }
        .alert("删除「\(server.name)」？", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if publisher.removeServer(id: server.id) { onFinish(nil) }
            }
        } message: {
            Text("用到它的项目会变成「没选服务器」。导入的 SSH Key 不会删。")
        }
    }

    // MARK: - 连接

    private var connectionSection: some View {
        Section {
            ServerField(title: "名称", prompt: "例如 测试机 1", value: draft.name) { draft.name = $0; autosave() }
            ServerField(title: "地址", prompt: "域名或 IP", value: draft.host) { draft.host = $0; autosave() }
            ServerField(title: "用户", prompt: "例如 deploy", value: draft.user) { draft.user = $0; autosave() }
            ServerField(title: "端口", prompt: "22", value: String(draft.port), width: 90) { text in
                draft.port = Int(text.trimmingCharacters(in: .whitespaces)) ?? draft.port
                autosave()
            }
            Picker("角色", selection: Binding(get: { draft.role }, set: { draft.role = $0; autosave() })) {
                ForEach(ServerRole.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            SSHKeyPicker(publisher: publisher, selection: draft.identityID) { id in
                draft.identityID = id
                autosave()
            }
            if let error {
                PublishStyle.problem(error)
            }
            if isNew {
                HStack {
                    Spacer()
                    Button("取消") { onFinish(nil) }
                    Button("添加", action: create).buttonStyle(.borderedProminent)
                }
            }
        } header: {
            Text(isNew ? "添加服务器" : "连接")
        }
    }

    /// 已有的服务器：改一项存一项。填得不完整（比如地址清空了）先不存，把原因摆出来。
    private func autosave() {
        guard !isNew else { return }
        let candidate = trimmed(draft)
        guard candidate != server else { return }
        if let problem = candidate.validationError {
            error = problem
            return
        }
        guard publisher.saveServer(candidate) else {
            error = publisher.saveError ?? "保存失败"
            return
        }
        error = nil
    }

    private func create() {
        let candidate = trimmed(draft)
        if let problem = candidate.validationError {
            error = problem
            return
        }
        guard publisher.saveServer(candidate) else {
            error = publisher.saveError ?? "保存失败"
            return
        }
        onFinish(candidate)
    }

    private func trimmed(_ server: PublishServer) -> PublishServer {
        var candidate = server
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.host = candidate.host.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.user = candidate.user.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate
    }

    // MARK: - 状态

    private var statusSection: some View {
        Section {
            LabeledContent("指纹") { fingerprintStatus }
            if server.hostKey == nil || publisher.hostKeyScans[server.id] != nil {
                scanControls
            } else if let pin = server.hostKey {
                DisclosureGroup("查看指纹", isExpanded: $showFingerprints) {
                    fingerprintRows(pin)
                    HStack {
                        Spacer()
                        Button("重新获取指纹") { publisher.scanHostKey(serverID: server.id) }
                    }
                }
            }
            LabeledContent("连接") {
                HStack(spacing: 10) {
                    let light = ServerLight(publisher: publisher, server: server)
                    if light.blinking { ProgressView().controlSize(.small) }
                    PublishStyle.status(light.label, color: light.color)
                    Button("测试连接") { publisher.testConnection(serverID: server.id) }
                        .disabled(!publisher.canTestConnection(serverID: server.id))
                        .help(publisher.canTestConnection(serverID: server.id)
                              ? "连上去看负载、内存、磁盘和容器。只跑只读命令。" : testHint)
                }
            }
            connectionProblem
            if let health = publisher.health(serverID: server.id) {
                DisclosureGroup(healthSummary(health), isExpanded: $showHealth) {
                    healthRows(health)
                }
            }
        } header: {
            Text("状态")
        } footer: {
            if server.hostKey == nil {
                Text("连接前要先固定指纹。之后服务器身份一变就拒绝连接，防止连到冒充的机器。")
            }
        }
    }

    @ViewBuilder
    private var fingerprintStatus: some View {
        if server.hostKey != nil {
            PublishStyle.status("已固定", color: IslandTheme.shell)
        } else {
            PublishStyle.status("还没有固定", color: IslandTheme.waiting)
        }
    }

    /// 体检结果收成一行：要紧的（磁盘快满）直接写在这一行里，不用展开就看得到。
    private func healthSummary(_ health: ServerHealth) -> String {
        var parts: [String] = []
        if let percent = health.diskUsedPercent { parts.append("磁盘 \(percent)%") }
        if let fraction = health.memoryFraction { parts.append("内存 \(Int(fraction * 100))%") }
        if let containers = health.containers { parts.append("\(containers) 个容器") }
        return parts.isEmpty ? "体检详情" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var scanControls: some View {
        switch publisher.hostKeyScans[server.id] {
        case .running:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在获取指纹…").foregroundStyle(.secondary)
            }
        case .found(let pin):
            if server.hostKey != nil, server.hostKey?.fingerprints != pin.fingerprints {
                PublishStyle.problem("取到的指纹和已固定的不一样。如果没有重装过这台服务器，不要信任。")
            }
            fingerprintRows(pin, label: "取到的指纹")
            Text("在服务器上运行 ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub，或到云厂商控制台核对。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack {
                Spacer()
                Button("重新获取") { publisher.scanHostKey(serverID: server.id) }
                Button("核对无误，固定") { publisher.trustScannedHostKey(serverID: server.id) }
                    .buttonStyle(.borderedProminent)
            }
        case .failed(let reason):
            PublishStyle.problem(reason)
            HStack {
                Spacer()
                Button("重试") { publisher.scanHostKey(serverID: server.id) }
            }
        case nil:
            HStack {
                Spacer()
                Button("获取指纹") { publisher.scanHostKey(serverID: server.id) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func fingerprintRows(_ pin: HostKeyPin, label: String = "指纹") -> some View {
        ForEach(pin.fingerprints, id: \.self) { fingerprint in
            LabeledContent("\(label) \(fingerprint.keyType)") {
                Text(fingerprint.sha256)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - 体检

    @ViewBuilder
    private func healthRows(_ health: ServerHealth) -> some View {
        if let load = health.load {
            HealthGauge(
                title: "负载", fraction: health.loadFraction,
                value: String(format: "%.2f", load) + (health.cpus.map { " / \($0) 核" } ?? "")
            )
        }
        if let used = health.memoryUsedMB, let total = health.memoryTotalMB {
            HealthGauge(
                title: "内存", fraction: health.memoryFraction,
                value: String(format: "%.1f / %.1f GB", Double(used) / 1024, Double(total) / 1024)
            )
        }
        if let percent = health.diskUsedPercent {
            HealthGauge(
                title: "磁盘", fraction: health.diskFraction,
                value: "\(percent)%" + (health.diskFreeKB.map {
                    "，剩 " + ByteCountFormatter.string(fromByteCount: Int64($0) * 1024, countStyle: .file)
                } ?? "")
            )
        }
        if let containers = health.containers {
            LabeledContent("运行中的容器", value: "\(containers) 个")
        }
        if let uptime = health.uptimeSeconds {
            LabeledContent("已运行", value: uptime >= 86400 ? "\(uptime / 86400) 天" : "\(uptime / 3600) 小时")
        }
        if !health.system.isEmpty {
            LabeledContent("系统", value: health.system)
        }
    }

    @ViewBuilder
    private var connectionProblem: some View {
        switch publisher.connectionStates[server.id] {
        case .finished(.hostKeyChanged):
            PublishStyle.problem("服务器指纹和固定的不一样，已拒绝连接。确认服务器重装过之后，再重新获取并固定。")
        case .finished(.keyRejected):
            PublishStyle.problem("服务器拒绝了这把 key。点「复制公钥」，加到 \(server.user) 的 ~/.ssh/authorized_keys。")
        case .finished(.unreachable(let reason)):
            PublishStyle.problem("连不上：\(reason)")
        case .finished(.failed(let reason)):
            PublishStyle.problem("体检失败：\(reason)")
        default:
            EmptyView()
        }
    }

    private var testHint: String {
        var missing: [String] = []
        if server.identityID == nil { missing.append("选择 SSH Key") }
        if server.hostKey == nil { missing.append("固定指纹") }
        return missing.joined(separator: "并") + "后可以测试连接。"
    }
}

/// 回车或离开输入框才提交的一行。每敲一个字写一次加密库没有必要，也会让地址改到一半就去扫指纹。
private struct ServerField: View {
    let title: String
    let prompt: String
    let value: String
    var width: CGFloat? = nil
    let onCommit: (String) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            TextField("", text: $text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: width ?? 320)
                .frame(width: width)
                .focused($focused)
                .onSubmit(commit)
        }
        .onAppear { text = value }
        .onChange(of: value) { _, new in if !focused { text = new } }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
        .onDisappear(perform: commit)
    }

    private func commit() {
        guard text != value else { return }
        onCommit(text)
    }
}

/// 服务器上跑着哪些项目：按 compose 目录归组，列出目录、容器和 docker 日志的位置与大小。
///
/// 数据来自体检（只读命令），这里只看不改。docker 的 json 日志默认不轮转，一直长到把磁盘写满，
/// 所以按日志大小排序、大的标黄标红。
private struct DeployedProjectsSection: View {
    @Bindable var publisher: PublisherStore
    let server: PublishServer
    let projects: [ServerHealth.DeployedProject]

    @State private var expanded: Set<String> = []

    private static let warnBytes: Int64 = 200 * 1024 * 1024
    private static let dangerBytes: Int64 = 1024 * 1024 * 1024

    var body: some View {
        Section {
            ForEach(projects) { project in
                DisclosureGroup(isExpanded: Binding(
                    get: { expanded.contains(project.id) },
                    set: { open in if open { expanded.insert(project.id) } else { expanded.remove(project.id) } }
                )) {
                    ForEach(project.containers, id: \.name) { container in
                        containerRow(container)
                    }
                } label: {
                    projectRow(project)
                }
            }
        } header: {
            Text("部署的项目")
        } footer: {
            Text("来自上次体检，只读，不会改服务器。日志是 docker 记的容器输出，默认不轮转，会一直长。")
        }
    }

    private func projectRow(_ project: ServerHealth.DeployedProject) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(project.name).fontWeight(.medium)
                    if let hub = hubProject(for: project) {
                        Text("Hub 发布：\(hub)")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(IslandTheme.shell.opacity(0.18), in: Capsule())
                            .foregroundStyle(IslandTheme.shell)
                    }
                }
                Text(project.directory.isEmpty ? "不是 compose 起的" : project.directory)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer()
            Text("\(project.containers.count) 个容器").font(.caption).foregroundStyle(.secondary)
            logSize(project.logBytes)
                .frame(minWidth: 80, alignment: .trailing)
        }
    }

    private func containerRow(_ container: ServerHealth.Container) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(container.name)
                Text(container.image).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help("容器创建时用的镜像。Hub 发布是替换容器里的文件，不换镜像，所以这里的版本号可能比线上旧。")
                Spacer()
                logSize(container.logBytes ?? 0, known: container.logBytes != nil)
            }
            Text(container.logPath)
                .font(.caption.monospaced()).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
                .help(container.logPath)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func logSize(_ bytes: Int64, known: Bool = true) -> some View {
        if known {
            Text("日志 " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .monospacedDigit()
                .foregroundStyle(bytes >= Self.dangerBytes ? IslandTheme.danger
                                 : bytes >= Self.warnBytes ? IslandTheme.waiting : .secondary)
        } else {
            Text("日志大小读不到").font(.caption).foregroundStyle(.tertiary)
                .help("日志在 /var/lib/docker 下，要免密 sudo 才能看大小")
        }
    }

    /// Hub 里配了「发到这台服务器、这个目录」的项目。目录对得上（项目目录在部署目录里面或反过来）就算。
    private func hubProject(for project: ServerHealth.DeployedProject) -> String? {
        guard !project.directory.isEmpty else { return nil }
        let match = publisher.projectConfigs.first { _, config in
            guard config.targetServerID == server.id, config.remotePath.hasPrefix("/") else { return false }
            let remote = config.remotePath.hasSuffix("/") ? String(config.remotePath.dropLast()) : config.remotePath
            return project.directory == remote || project.directory.hasPrefix(remote + "/") || remote.hasPrefix(project.directory + "/")
        }
        return match.map { URL(fileURLWithPath: $0.key).lastPathComponent }
    }
}
