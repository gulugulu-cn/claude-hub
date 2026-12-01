import HubProjects
import HubPublisher
import SwiftUI

/// 「怎么发」下面一组：以前怎么部署的（server-maintenance）、要带上哪些部署手册（skills）。
///
/// 这些都只影响 AI 出的计划。推荐的目标和目录要人点「采用」才写进配置。
struct PublishPlaybookSection: View {
    @Bindable var publisher: PublisherStore
    let repoID: String
    let projectName: String

    @State private var showAllSkills = false

    private var config: ProjectPublishConfig { publisher.config(forKey: repoID) }

    var body: some View {
        Section {
            hints
            skills
            history
        } header: {
            Text("给 AI 的参考资料（可选）")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = "勾上的手册和下面的部署记录，AI 写计划时会参考；和部署说明冲突时以部署说明为准。"
        if let root = publisher.maintenance?.root {
            text += "历史和推荐来自 \((root as NSString).abbreviatingWithTildeInPath)。"
        }
        return text
    }

    // MARK: - 推荐

    @ViewBuilder
    private var hints: some View {
        let hints = publisher.deploymentHints(projectName: projectName)
        ForEach(Array(hints.enumerated()), id: \.offset) { _, item in
            let adopted = config.remotePath == item.hint.directory
                && (item.server.map { $0.id == config.targetServerID } ?? false)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("以前部署在 \(item.hint.alias) · \(item.hint.directory)")
                    Text(item.hint.row)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(item.hint.row)
                }
                Spacer()
                if adopted {
                    Label("已采用", systemImage: "checkmark").foregroundStyle(.secondary).font(.caption)
                } else if let server = item.server {
                    Button("采用") { adopt(server: server, directory: item.hint.directory) }
                        .help("部署到 \(server.name)，部署目录 \(item.hint.directory)")
                } else {
                    Text("先到「服务器」页导入 \(item.hint.alias)")
                        .font(.caption).foregroundStyle(IslandTheme.waiting)
                }
            }
        }
    }

    private func adopt(server: PublishServer, directory: String) {
        var updated = config
        updated.targetServerID = server.id
        updated.remotePath = directory
        publisher.setConfig(updated, forKey: repoID)
    }

    // MARK: - 手册

    private var sortedSkills: [SkillCatalog.Skill] {
        SkillCatalog.sorted(publisher.skillCatalog, for: projectName)
    }

    /// 默认只列和这个项目对得上的和已经勾上的。以前把所有 deploy-* 都摆出来，
    /// 选 ai-deployer 时下面列着 shadowsocks、vless，看起来像项目和手册之间有什么对应关系。
    private var visibleSkills: [SkillCatalog.Skill] {
        guard !showAllSkills else { return sortedSkills }
        return sortedSkills.filter { skill in
            config.skills.contains(skill.name) || SkillCatalog.isRecommended(skill, for: projectName)
        }
    }

    @ViewBuilder
    private var skills: some View {
        if !publisher.skillCatalog.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("部署手册（skills）").font(.caption).foregroundStyle(.secondary)
                if visibleSkills.isEmpty {
                    Text("没有和 \(projectName) 相关的手册").foregroundStyle(.secondary)
                }
                ForEach(visibleSkills) { skill in
                    Toggle(isOn: skillBinding(skill.name)) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(skill.name)
                                if SkillCatalog.isRecommended(skill, for: projectName) {
                                    tag("推荐", IslandTheme.shell)
                                } else if skill.name == "deploy-project" {
                                    tag("通用", .secondary)
                                }
                                Text(skill.source).font(.caption2).foregroundStyle(.tertiary)
                            }
                            if !skill.description.isEmpty {
                                Text(skill.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .help(skill.description)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                if visibleSkills.count < sortedSkills.count || showAllSkills {
                    Button(showAllSkills ? "只看相关的" : "从其他 \(sortedSkills.count - visibleSkills.count) 个手册里挑…") { showAllSkills.toggle() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                ForEach(publisher.missingSkills(forKey: repoID), id: \.self) { name in
                    Label("勾过的 \(name) 在本机找不到了", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(IslandTheme.waiting)
                }
            }
        }
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: .capsule)
    }

    private func skillBinding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { config.skills.contains(name) },
            set: { on in
                var updated = config
                updated.skills.removeAll { $0 == name }
                if on { updated.skills.append(name) }
                publisher.setConfig(updated, forKey: repoID)
            }
        )
    }

    // MARK: - 历史

    @ViewBuilder
    private var history: some View {
        let entries = publisher.deploymentHistory(projectName: projectName)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("上次怎么部署的（会作为事实交给 AI）").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(entry.date) · \(entry.alias) · \(entry.action)")
                        Text(entry.result)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .help(entry.result)
                    }
                }
            }
        }
    }
}
