import AppKit
import HubCore
import HubIPC
import HubProbe
import HubProjects
import HubPublisher
import SwiftUI

struct SessionsPane: View {
    let store: SessionStore
    let projects: ProjectStore
    let onJump: (String) -> Void
    let onOpenLedger: (AgentSession) -> Void

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(
                title: "会话",
                subtitle: "\(store.sessions.count) 个运行中 · \(store.waitingCount) 个等待你"
            )
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(store.sessions) { session in
                        Card {
                            HStack(spacing: 12) {
                                SpriteScreen(cornerRadius: 8) {
                                    PixelSprite(session: session, pixelSize: 2, gridSize: 16)
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        StatusDot(status: session.status, size: 7)
                                        Text(session.name ?? session.sessionId)
                                            .font(.system(size: 14, weight: .semibold,
                                                          design: .rounded))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if session.kind == .bg {
                                            Text("后台")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.quaternary, in: .capsule)
                                        }
                                    }
                                    Text(projectLabel(for: session))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    if let waitingFor = session.waitingFor {
                                        Text(waitingFor)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(IslandTheme.waiting)
                                    }
                                }

                                Spacer(minLength: 8)

                                GitChip(info: gitInfo(for: session))

                                Button("清单") { onOpenLedger(session) }
                                    .buttonStyle(.borderless)
                                    .font(.system(size: 12, weight: .medium))

                                Button("跳转") { onJump(session.sessionId) }
                                    .buttonStyle(.borderless)
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
    }

    private func projectLabel(for session: AgentSession) -> String {
        projects.projectName(forPath: session.cwd) ?? session.fallbackProjectName
    }

    private func gitInfo(for session: AgentSession) -> GitInfo? {
        guard let name = projects.projectName(forPath: session.cwd),
              let project = projects.projects.first(where: { $0.name == name })
        else { return nil }
        return projects.git(for: project)
    }
}
