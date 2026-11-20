import HubPublisher
import SwiftUI

/// 服务器管理：上面一排机器，下面是选中那台的详情。
///
/// 机器排成一排、每台下面一根状态条，和灵动岛上的小人是同一套画法：
/// 蓝 = 正在体检，绿 = 正常，琥珀 = 该看一眼，红 = 连不上，灰 = 还没测。
struct PublishServersView: View {
    @Bindable var publisher: PublisherStore

    @State private var selection: UUID?
    /// 正在新建的服务器，保存前不在列表里。
    @State private var creating: PublishServer?

    private var selected: PublishServer? {
        publisher.servers.first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            rack
            detail
        }
        .onAppear {
            if selection == nil { selection = publisher.servers.first?.id }
        }
    }

    // MARK: - 机架

    private var rack: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(publisher.servers) { server in
                    Button {
                        creating = nil
                        selection = server.id
                    } label: {
                        ServerTile(
                            server: server,
                            state: ServerLight(publisher: publisher, server: server),
                            selected: creating == nil && selection == server.id
                        )
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    selection = nil
                    creating = PublishServer()
                } label: {
                    AddServerTile(selected: creating != nil)
                }
                .buttonStyle(.plain)
            }
            .padding(10)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PublishStyle.panel, in: .rect(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    @ViewBuilder
    private var detail: some View {
        if let creating {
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
            PublishStyle.placeholder("server.rack", "点上面的加号添加第一台服务器")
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

private struct ServerTile: View {
    let server: PublishServer
    let state: ServerLight
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            PixelServer(light: state.color, blinking: state.blinking)
            Capsule().fill(state.color).frame(width: 30, height: 4)
            Text(server.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text("\(server.role.label) · \(state.label)")
                .font(.system(size: 10))
                // 生产机用琥珀提醒：对它做的事都要多确认一次。
                .foregroundStyle(server.role == .production ? IslandTheme.waiting : .white.opacity(0.55))
                .lineLimit(1)
        }
        .frame(width: 96)
        .padding(.vertical, 10)
        .background(.white.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 10, style: .continuous))
        .contentShape(.rect)
    }
}

private struct AddServerTile: View {
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 48, height: 33)
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.white.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            Capsule().fill(.clear).frame(width: 30, height: 4)
            Text("添加服务器")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
            Text(" ").font(.system(size: 10))
        }
        .frame(width: 96)
        .padding(.vertical, 10)
        .background(.white.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 10, style: .continuous))
        .contentShape(.rect)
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

/// 一台服务器：连接信息、指纹、体检。
private struct ServerDetail: View {
    @Bindable var publisher: PublisherStore
    let server: PublishServer
    let isNew: Bool
    /// 保存或取消后回调。参数是保存后的服务器，nil = 取消或已删除。
    let onFinish: (PublishServer?) -> Void

    @State private var draft: PublishServer
    @State private var error: String?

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

    /// 比对时不看指纹：指纹不是这个表单能改的。
    private var hasChanges: Bool {
        var comparable = draft
        comparable.hostKey = server.hostKey
        return comparable != server
    }

    private var addressChanged: Bool {
        !isNew && (draft.host != server.host || draft.port != server.port)
    }

    var body: some View {
        Form {
            basicsSection
            if !isNew {
                hostKeySection
                connectionSection
                Section {
                    HStack {
                        Spacer()
                        Button("删除这台服务器") {
                            if publisher.removeServer(id: server.id) { onFinish(nil) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 连接信息

    private var basicsSection: some View {
        Section {
            PublishStyle.field("名称", text: $draft.name, prompt: "例如 测试机 1")
            PublishStyle.field("地址", text: $draft.host, prompt: "域名或 IP")
            LabeledContent("端口") {
                TextField("", value: $draft.port, format: .number.grouping(.never), prompt: Text("22"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .frame(width: 90)
            }
            PublishStyle.field("用户", text: $draft.user, prompt: "例如 deploy")
            Picker("角色", selection: $draft.role) {
                ForEach(ServerRole.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if publisher.identities.isEmpty {
                LabeledContent("SSH Key", value: "先到「SSH Key」页导入")
            } else {
                Picker("SSH Key", selection: $draft.identityID) {
                    Text("未选择").tag(UUID?.none)
                    ForEach(publisher.identities) { identity in
                        Text(identity.name).tag(UUID?.some(identity.id))
                    }
                }
            }
            if let error {
                PublishStyle.problem(error)
            }
            HStack {
                Spacer()
                if isNew { Button("取消") { onFinish(nil) } }
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isNew && !hasChanges)
            }
        } header: {
            Text(isNew ? "添加服务器" : "连接信息")
        } footer: {
            if addressChanged {
                Text("改了地址或端口，保存后要重新固定指纹。")
            } else if draft.role == .production {
                Text("生产机不能选作构建机。")
            }
        }
    }

    private func save() {
        var candidate = draft
        candidate.name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.host = candidate.host.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.user = candidate.user.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = candidate.validationError {
            error = problem
            return
        }
        guard publisher.saveServer(candidate) else {
            error = publisher.saveError ?? "保存失败"
            return
        }
        error = nil
        draft = publisher.servers.first { $0.id == candidate.id } ?? candidate
        if isNew { onFinish(candidate) }
    }

    // MARK: - 指纹

    private var hostKeySection: some View {
        Section {
            if let pin = server.hostKey {
                LabeledContent("状态") { PublishStyle.status("已固定", color: IslandTheme.shell) }
                fingerprintRows(pin)
            } else {
                LabeledContent("状态", value: "还没有固定")
            }
            scanControls
        } header: {
            Text("服务器指纹")
        } footer: {
            if server.hostKey == nil {
                Text("连接前要先固定指纹。之后服务器身份一变就拒绝连接，防止连到冒充的机器。")
            }
        }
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
                Button(server.hostKey == nil ? "获取指纹" : "重新获取指纹") {
                    publisher.scanHostKey(serverID: server.id)
                }
                .disabled(hasChanges)
            }
        }
    }

    private func fingerprintRows(_ pin: HostKeyPin, label: String = "指纹") -> some View {
        ForEach(pin.fingerprints, id: \.self) { fingerprint in
            LabeledContent("\(label) \(fingerprint.keyType)") {
                Text(fingerprint.sha256)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - 体检

    private var connectionSection: some View {
        Section {
            LabeledContent("状态") {
                let light = ServerLight(publisher: publisher, server: server)
                HStack(spacing: 8) {
                    if light.blinking { ProgressView().controlSize(.small) }
                    PublishStyle.status(light.label, color: light.color)
                }
            }
            if let health = publisher.health(serverID: server.id) {
                healthRows(health)
            }
            connectionProblem
            HStack {
                Spacer()
                Button("体检") { publisher.testConnection(serverID: server.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!publisher.canTestConnection(serverID: server.id) || hasChanges)
            }
        } header: {
            Text("体检")
        } footer: {
            Text(publisher.canTestConnection(serverID: server.id)
                ? "连上去看负载、内存、磁盘和容器。只用这里导入的 key 和固定的指纹，只跑只读命令。"
                : testHint)
        }
    }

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
            PublishStyle.problem("服务器拒绝了这把 key。确认公钥已加到 \(server.user) 的 ~/.ssh/authorized_keys。")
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
        return missing.joined(separator: "并") + "后可以体检。"
    }
}
