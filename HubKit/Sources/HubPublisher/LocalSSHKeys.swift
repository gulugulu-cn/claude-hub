import Foundation

/// 本机 `~/.ssh` 里的一把私钥。只是「可以导入的候选」，不等于已经在用。
public struct LocalSSHKey: Identifiable, Equatable, Sendable {
    public var path: String
    public var fileName: String
    /// 来自同名的 `.pub`。没有 `.pub` 时不知道。
    public var keyType: String?
    public var comment: String?
    /// `ssh-ed25519 AAAA…`，用来判断是不是已经导入过。
    public var publicKey: String?
    public var needsPassphrase: Bool
    public var id: String { path }
}

/// 列出本机的私钥，省得用户去文件选择框里找隐藏目录。
///
/// **只列，不导入。** 发布器的原则是不冒用宿主机的配置：哪把 key 交给发布用，
/// 必须是人点了才算。这里是 App 自己在读，沙盒里的 AI 仍然读不到 `~/.ssh`。
public enum LocalSSHKeys {

    public static func discover(in directory: String = NSHomeDirectory() + "/.ssh") -> [LocalSSHKey] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: directory)) ?? []
        return names.sorted().compactMap { name in
            // 公钥、known_hosts、config 这些一看名字就不是。
            guard !name.hasSuffix(".pub"), !name.hasPrefix("known_hosts"), !name.hasPrefix(".") else { return nil }
            let path = directory + "/" + name
            // 跟随符号链接看真实文件；目录、套接字（agent）跳过，太大的也不读。
            guard let attributes = try? manager.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.intValue <= SSHKeyInspector.maximumSize,
                  let text = try? String(contentsOfFile: path, encoding: .utf8),
                  text.hasPrefix("-----BEGIN "), text.contains("PRIVATE KEY-----") else { return nil }

            var key = LocalSSHKey(path: path, fileName: name, needsPassphrase: isEncrypted(text))
            if let publicLine = try? String(contentsOfFile: path + ".pub", encoding: .utf8) {
                let parts = publicLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: " ", maxSplits: 2).map(String.init)
                if parts.count >= 2 {
                    key.keyType = typeLabel(parts[0])
                    key.publicKey = parts[0] + " " + parts[1]
                    key.comment = parts.count == 3 ? parts[2] : nil
                }
            }
            return key
        }
    }

    static func typeLabel(_ algorithm: String) -> String {
        switch algorithm {
        case "ssh-ed25519": return "ED25519"
        case "ssh-rsa": return "RSA"
        case "ssh-dss": return "DSA"
        default: return algorithm.hasPrefix("ecdsa-") ? "ECDSA" : algorithm
        }
    }

    /// 有没有口令。提前知道，导入时就能直接问，不用先失败一次。
    ///
    /// 老格式（PEM）写在头里；OpenSSH 新格式要解开 base64 看加密算法是不是 `none`。
    static func isEncrypted(_ text: String) -> Bool {
        if text.contains("Proc-Type: 4,ENCRYPTED") || text.contains("BEGIN ENCRYPTED PRIVATE KEY") { return true }
        guard text.contains("BEGIN OPENSSH PRIVATE KEY") else { return false }
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        let magic = Array("openssh-key-v1\0".utf8)
        guard let data = Data(base64Encoded: body, options: .ignoreUnknownCharacters),
              data.count > magic.count + 4, Array(data.prefix(magic.count)) == magic else { return false }
        let bytes = Array(data.dropFirst(magic.count))
        let length = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, bytes.count >= 4 + length else { return false }
        return String(decoding: bytes[4..<(4 + length)], as: UTF8.self) != "none"
    }
}
