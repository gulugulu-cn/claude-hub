import HubPublisher
import SwiftUI

/// 从 server-maintenance 导入服务器：servers.yaml 给别名和用途，`ssh -G` 给地址、用户、端口和 key。
///
/// 只导入地址和角色。key 要已经在「SSH Key」页导入过才会关联；指纹照旧要人点「扫描并固定」。
struct MaintenanceImportView: View {
    @Bindable var publisher: PublisherStore
    let maintenance: ServerMaintenance
    let onDone: () -> Void

    @State private var candidates: [PublisherStore.MaintenanceImportCandidate]?
    @State private var picked: Set<String> = []
    @State private var imported: Int?

    var body: some View {
        Form {
            Section {
                if let candidates {
                    if candidates.isEmpty {
                        Text("servers.yaml 里没有服务器").foregroundStyle(.secondary)
                    }
                    ForEach(candidates) { candidate in row(candidate) }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读 servers.yaml、解析 ~/.ssh/config…").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("从 server-maintenance 导入")
            } footer: {
                Text("角色按 servers.yaml 的 tags：带 production 的设为生产机，上线时每一步都要你确认。已经导入过的会更新地址和关联的 key，地址变了旧指纹会作废。")
            }
            Section {
                HStack {
                    if !publisher.vaultState.canWrite {
                        // 加密库还没读出来（等钥匙串授权）或打不开时，存不进去；别让人点了以为导入了。
                        Text("加密库还没就绪，暂时不能导入").foregroundStyle(IslandTheme.waiting)
                    } else if let imported {
                        Text("已导入 \(imported) 台").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("完成", action: onDone)
                    Button("导入选中的 \(picked.count) 台", action: importPicked)
                        .buttonStyle(.borderedProminent)
                        .disabled(picked.isEmpty || !publisher.vaultState.canWrite)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await load() }
    }

    private func row(_ candidate: PublisherStore.MaintenanceImportCandidate) -> some View {
        Toggle(isOn: Binding(
            get: { picked.contains(candidate.id) },
            set: { on in if on { picked.insert(candidate.id) } else { picked.remove(candidate.id) } }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(candidate.server.alias).fontWeight(.medium)
                    Text(candidate.server.isProduction ? "生产" : "测试")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(candidate.server.isProduction ? IslandTheme.waiting : .secondary)
                    if candidate.existing != nil {
                        Text("已导入").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if !candidate.server.label.isEmpty {
                    Text(candidate.server.label).font(.caption).foregroundStyle(.secondary)
                }
                if let resolved = candidate.resolved {
                    // 端口用 String(_:)：直接插值 Int 会按地区格式化成「1,922」。
                    Text(verbatim: "\(resolved.user)@\(resolved.host):" + String(resolved.port))
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
                if let problem = candidate.problem {
                    Text(problem).font(.caption).foregroundStyle(IslandTheme.danger)
                } else if let identity = candidate.identity {
                    Text("key：\(identity.name)").font(.caption).foregroundStyle(.secondary)
                } else if let path = candidate.missingKeyPath {
                    Text("key \((path as NSString).abbreviatingWithTildeInPath) 还没导入发布器，先到「SSH Key」页导入，再回来导入一次")
                        .font(.caption).foregroundStyle(IslandTheme.waiting)
                } else {
                    Text("~/.ssh/config 没给它指定 key，导入后在详情里选").font(.caption).foregroundStyle(IslandTheme.waiting)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(candidate.problem != nil)
    }

    private func load() async {
        let maintenance = self.maintenance
        let servers = publisher.servers
        let identities = publisher.identities
        let found = await Task.detached {
            PublisherStore.maintenanceCandidates(maintenance, servers: servers, identities: identities)
        }.value
        // 只在第一次默认勾上没问题、还没导入的；导入后重新读，不能把人刚取消的又勾回去。
        if candidates == nil {
            picked = Set(found.filter { $0.problem == nil && $0.existing == nil }.map(\.id))
        }
        candidates = found
    }

    private func importPicked() {
        guard let candidates else { return }
        imported = publisher.importMaintenanceServers(candidates.filter { picked.contains($0.id) })
        picked = []
        Task { await load() }
    }
}
