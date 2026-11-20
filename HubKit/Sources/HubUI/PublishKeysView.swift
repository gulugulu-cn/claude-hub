import AppKit
import HubPublisher
import SwiftUI

/// SSH key 管理。
///
/// 私钥不显示在界面上，选文件或读剪贴板都一样。导入后复制进加密库，原文件不动。
struct PublishKeysView: View {
    @Bindable var publisher: PublisherStore
    /// 去哪找本机的 key。可注入：测试不能去读用户真实的 `~/.ssh`。
    var keyDirectory = NSHomeDirectory() + "/.ssh"

    @State private var localKeys: [LocalSSHKey] = []
    @State private var pendingKey: String?
    @State private var pendingSource = ""
    @State private var name = ""
    @State private var passphrase = ""
    @State private var needsPassphrase = false
    @State private var importing = false
    @State private var message: String?
    @State private var copied: UUID?

    var body: some View {
        Form {
            ForEach(publisher.identities) { identity in
                identitySection(identity)
            }
            if pendingKey == nil, !localKeys.isEmpty { localSection }
            importSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // 分组表单有最大宽度并且自己居中；钉在左边，左边缘才和页面标题对齐。
        .frame(maxWidth: 744)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            let directory = keyDirectory
            localKeys = await Task.detached { LocalSSHKeys.discover(in: directory) }.value
        }
    }

    // MARK: - 本机的 key

    private var localSection: some View {
        Section {
            ForEach(localKeys) { key in
                LabeledContent {
                    if isImported(key) {
                        Text("已导入").foregroundStyle(.secondary)
                    } else {
                        Button("导入") { pickLocal(key) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key.fileName)
                        Text(describe(key)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        } header: {
            Text("本机的 key")
        } footer: {
            Text("来自 ~/.ssh。这里只是列出来，点「导入」才会把那一把复制进加密库，原文件不动。")
        }
    }

    private func isImported(_ key: LocalSSHKey) -> Bool {
        guard let publicKey = key.publicKey else { return false }
        return publisher.identities.contains { $0.publicKey == publicKey }
    }

    private func describe(_ key: LocalSSHKey) -> String {
        [key.keyType, key.comment, key.needsPassphrase ? "有口令" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func pickLocal(_ key: LocalSSHKey) {
        guard let text = try? String(contentsOfFile: key.path, encoding: .utf8) else {
            message = "读不了 \(key.fileName)。"
            return
        }
        prepare(text, source: key.fileName, suggestedName: key.fileName)
        needsPassphrase = key.needsPassphrase
    }

    // MARK: - 导入

    private var importSection: some View {
        Section {
            if pendingKey == nil {
                LabeledContent(localKeys.isEmpty ? "私钥" : "不在上面的 key") {
                    HStack(spacing: 8) {
                        Button("选择文件…", action: pickFile)
                        Button("从剪贴板读取", action: readClipboard)
                    }
                }
            } else {
                LabeledContent("私钥", value: "已读取：\(pendingSource)")
                PublishStyle.field("名称", text: $name, prompt: "例如 生产部署 key")
                if needsPassphrase {
                    LabeledContent("口令") {
                        SecureField("", text: $passphrase, prompt: Text("这把 key 的口令"))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 320)
                            .onSubmit(runImport)
                    }
                }
                HStack {
                    Spacer()
                    Button("取消", action: reset).disabled(importing)
                    Button(importing ? "正在检查…" : "导入", action: runImport)
                        .buttonStyle(.borderedProminent)
                        .disabled(importing || !publisher.vaultState.canWrite)
                }
            }
            if let message {
                PublishStyle.problem(message)
            }
        } header: {
            Text("导入 SSH Key")
        } footer: {
            Text("建议用部署专用的 key，不要用平时登录的那把。AI 能用它连服务器，但读不到它。")
        }
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= SSHKeyInspector.maximumSize, let text = try? String(contentsOf: url, encoding: .utf8) else {
            message = "这个文件不像私钥：太大或者不是文本。"
            return
        }
        prepare(text, source: url.lastPathComponent, suggestedName: url.lastPathComponent)
    }

    private func readClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "剪贴板里没有文本。"
            return
        }
        prepare(text, source: "剪贴板", suggestedName: "")
    }

    private func prepare(_ text: String, source: String, suggestedName: String) {
        pendingKey = text
        pendingSource = source
        name = suggestedName
        passphrase = ""
        needsPassphrase = false
        message = nil
    }

    private func runImport() {
        guard let key = pendingKey, !importing else { return }
        importing = true
        message = nil
        Task {
            let result = await publisher.importIdentity(
                name: name, privateKey: key, passphrase: needsPassphrase ? passphrase : nil
            )
            importing = false
            switch result {
            case .success:
                reset()
            case .failure(.invalid(.passphraseRequired)):
                needsPassphrase = true
                message = "这把 key 有口令，填上后再导入。"
            case .failure(let error):
                message = Self.describe(error)
            }
        }
    }

    private func reset() {
        pendingKey = nil
        pendingSource = ""
        name = ""
        passphrase = ""
        needsPassphrase = false
        message = nil
    }

    private static func describe(_ error: PublisherStore.IdentityImportError) -> String {
        switch error {
        case .duplicate(let existing): return "这把 key 已经导入过了，名称是「\(existing)」。"
        case .saveFailed: return "保存失败，原有数据没有改动。"
        case .invalid(let failure):
            switch failure {
            case .empty: return "内容是空的。"
            case .tooLarge: return "内容太大，不像私钥。"
            case .publicKeyGiven: return "这是公钥。这里要的是私钥，通常是不带 .pub 的那个文件。"
            case .invalidFormat: return "不是能识别的 OpenSSH 私钥。PuTTY 的 .ppk 要先转换。"
            case .passphraseRequired: return "这把 key 有口令，填上后再导入。"
            case .wrongPassphrase: return "口令不对。"
            case .failed(let reason): return "导入失败：\(reason)"
            }
        }
    }

    // MARK: - 已导入

    private func identitySection(_ identity: SSHIdentity) -> some View {
        let users = publisher.servers(using: identity)
        return Section {
            LabeledContent("指纹") {
                Text(identity.fingerprint)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            LabeledContent("使用中", value: users.isEmpty ? "还没有服务器在用" : users.map(\.name).joined(separator: "、"))
            HStack {
                Spacer()
                Button("删除") { publisher.removeIdentity(identity) }
                    .disabled(!users.isEmpty)
                    .help(users.isEmpty ? "" : "先把这些服务器换成别的 key")
                Button(copied == identity.id ? "已复制" : "复制公钥") {
                    Clipboard.copy(identity.publicKey)
                    copied = identity.id
                }
            }
        } header: {
            Text("\(identity.name) · \(identity.keyType)")
        } footer: {
            if users.isEmpty {
                Text("把公钥加到服务器用户的 ~/.ssh/authorized_keys 里才能连接。")
            }
        }
    }
}
