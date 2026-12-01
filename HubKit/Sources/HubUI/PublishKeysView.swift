import AppKit
import HubPublisher
import SwiftUI

/// 服务器详情里的「SSH Key」一行：选、导入、删，全在一个下拉菜单里。
///
/// 以前 Key 单独一个页签：先去那边导入，再回服务器页选。Key 本来就是「用什么连这台机器」，
/// 拆成两页只是让人来回跑。现在 `~/.ssh` 里的 key 直接列在菜单里，选中就导入并用上。
///
/// 私钥不显示在界面上。导入后复制进加密库，原文件不动。
struct SSHKeyPicker: View {
    @Bindable var publisher: PublisherStore
    /// 当前选的 key。
    let selection: UUID?
    /// 选好（或导入好）一把 key 之后回调，由服务器详情负责保存。
    let onSelect: (UUID?) -> Void
    /// 去哪找本机的 key。可注入：测试不能去读用户真实的 `~/.ssh`。
    var keyDirectory = NSHomeDirectory() + "/.ssh"

    @State private var localKeys: [LocalSSHKey] = []
    /// 读进来、还差名字或口令才能导入的私钥。
    @State private var pending: PendingKey?
    @State private var importing = false
    @State private var message: String?
    @State private var copied = false

    private struct PendingKey {
        var text: String
        var source: String
        var name: String
        var passphrase = ""
        var needsPassphrase: Bool
    }

    private var selected: SSHIdentity? {
        publisher.identities.first { $0.id == selection }
    }

    /// 本机有、还没导入的。已经导入的按公钥认，换了文件名也认得出来。
    private var unimported: [LocalSSHKey] {
        localKeys.filter { key in
            guard let publicKey = key.publicKey else { return true }
            return !publisher.identities.contains { $0.publicKey == publicKey }
        }
    }

    private var unused: [SSHIdentity] {
        publisher.identities.filter { publisher.servers(using: $0).isEmpty && $0.id != selection }
    }

    var body: some View {
        LabeledContent("SSH Key") {
            HStack(spacing: 8) {
                if importing { ProgressView().controlSize(.small) }
                menu
                if let selected {
                    Button(copied ? "已复制" : "复制公钥") {
                        Clipboard.copy(selected.publicKey)
                        copied = true
                    }
                    .help("把公钥加到服务器用户的 ~/.ssh/authorized_keys 里才能连接")
                }
            }
        }
        .task {
            let directory = keyDirectory
            localKeys = await Task.detached { LocalSSHKeys.discover(in: directory) }.value
        }
        .onChange(of: selection) { _, _ in copied = false }
        if let pending {
            pendingRows(pending)
        }
        if let message {
            PublishStyle.problem(message)
        }
    }

    private var menu: some View {
        Menu {
            if !publisher.identities.isEmpty {
                Section("已导入") {
                    ForEach(publisher.identities) { identity in
                        Button {
                            onSelect(identity.id)
                        } label: {
                            if identity.id == selection {
                                Label("\(identity.name) · \(identity.keyType)", systemImage: "checkmark")
                            } else {
                                Text("\(identity.name) · \(identity.keyType)")
                            }
                        }
                    }
                }
            }
            if !unimported.isEmpty {
                Section("~/.ssh 里的（选中即导入）") {
                    ForEach(unimported) { key in
                        Button(describe(key)) { pickLocal(key) }
                    }
                }
            }
            Section {
                Button("选择文件…", action: pickFile)
                Button("从剪贴板读取", action: readClipboard)
            }
            if !unused.isEmpty {
                Section("没有服务器在用") {
                    ForEach(unused) { identity in
                        Button("删除 \(identity.name)", role: .destructive) { publisher.removeIdentity(identity) }
                    }
                }
            }
        } label: {
            Text(selected.map { "\($0.name) · \($0.keyType)" } ?? "选择 SSH Key")
        }
        .fixedSize()
        .disabled(importing || !publisher.vaultState.canWrite)
    }

    private func describe(_ key: LocalSSHKey) -> String {
        ([key.fileName] + [key.keyType, key.needsPassphrase ? "有口令" : nil].compactMap { $0 }).joined(separator: " · ")
    }

    // MARK: - 导入

    /// 差名字或口令时才多出这几行；本机没口令的 key 选中就直接导入，不多问。
    @ViewBuilder
    private func pendingRows(_ key: PendingKey) -> some View {
        LabeledContent("导入", value: "已读取：\(key.source)")
        PublishStyle.field("名称", text: Binding(
            get: { pending?.name ?? "" }, set: { pending?.name = $0 }
        ), prompt: "例如 生产部署 key")
        if key.needsPassphrase {
            LabeledContent("口令") {
                SecureField("", text: Binding(
                    get: { pending?.passphrase ?? "" }, set: { pending?.passphrase = $0 }
                ), prompt: Text("这把 key 的口令"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: 320)
                .onSubmit(runImport)
            }
        }
        HStack {
            Spacer()
            Button("取消") { pending = nil; message = nil }.disabled(importing)
            Button(importing ? "正在检查…" : "导入并使用", action: runImport)
                .buttonStyle(.borderedProminent)
                .disabled(importing)
        }
    }

    private func pickLocal(_ key: LocalSSHKey) {
        guard let text = try? String(contentsOfFile: key.path, encoding: .utf8) else {
            message = "读不了 \(key.fileName)。"
            return
        }
        pending = PendingKey(text: text, source: key.fileName, name: key.fileName, needsPassphrase: key.needsPassphrase)
        if !key.needsPassphrase { runImport() }
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: keyDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= SSHKeyInspector.maximumSize, let text = try? String(contentsOf: url, encoding: .utf8) else {
            message = "这个文件不像私钥：太大或者不是文本。"
            return
        }
        pending = PendingKey(text: text, source: url.lastPathComponent, name: url.lastPathComponent, needsPassphrase: false)
        runImport()
    }

    private func readClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "剪贴板里没有文本。"
            return
        }
        // 剪贴板没有文件名可用，要人起个名字再导入。
        pending = PendingKey(text: text, source: "剪贴板", name: "", needsPassphrase: false)
        message = nil
    }

    private func runImport() {
        guard let key = pending, !importing else { return }
        importing = true
        message = nil
        Task {
            let result = await publisher.importIdentity(
                name: key.name, privateKey: key.text, passphrase: key.needsPassphrase ? key.passphrase : nil
            )
            importing = false
            switch result {
            case .success(let identity):
                pending = nil
                onSelect(identity.id)
            case .failure(.duplicate(let existing)):
                // 已经导入过：直接用那一把，不算错。
                pending = nil
                if let identity = publisher.identities.first(where: { $0.name == existing }) { onSelect(identity.id) }
            case .failure(.invalid(.passphraseRequired)):
                pending?.needsPassphrase = true
                message = "这把 key 有口令，填上后再导入。"
            case .failure(let error):
                message = Self.describe(error)
            }
        }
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
}
