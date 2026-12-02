import HubProjects
import SwiftUI

/// 「密钥」：共用密钥和账号密码，侧栏一个入口、里面两个页签。
///
/// 合进一个入口只是为了侧栏短一些。两个页签仍是两个互不相干的页面，各自的存储、各自的说明：
/// 共用密钥会写成明文 .env 给 AI 用，账号密码绝不给任何自动化看到。
/// 页签名把这个区别直接写出来 —— 填之前一眼就知道这一格谁能看到。
struct KeysPane: View {
    /// `.secrets` 或 `.credentials`。直接绑主窗口的分区：脚本和车间能落到指定页签。
    @Binding var section: DashboardSection
    @Bindable var secrets: SharedSecretStore
    @Bindable var credentials: CredentialStore
    @Bindable var projects: ProjectStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("密钥").font(.system(size: 28, weight: .bold, design: .rounded))
                Spacer()
                Picker("", selection: $section) {
                    Text("共用密钥 · AI 可用").tag(DashboardSection.secrets)
                    Text("账号密码 · 仅自己看").tag(DashboardSection.credentials)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            switch section {
            case .credentials:
                CredentialsPane(credentials: credentials, projects: projects, embedded: true)
            default:
                SecretsPane(secrets: secrets, projects: projects, embedded: true)
            }
        }
    }
}
