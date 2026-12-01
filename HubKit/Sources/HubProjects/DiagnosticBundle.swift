import Darwin
import Foundation
import HubCore
import HubProbe

/// 一键导出的诊断包。
///
/// 目的：别人用的时候报了错，维护者拿到一个 zip 就能看到现场，
/// 不用远程一句句问「你点了什么、报了什么」。
///
/// ## 安全边界
///
/// 这个 zip 是要发给别人的，所以规矩反过来：**只拿明确点名的文件**，
/// 不做「整个目录打包再排除」——排除清单漏一项就是一次泄漏，点名清单漏一项只是少一份日志。
/// 点名之外再过一道排除清单兜底（`isExcluded`），最后所有文本统一脱敏（`redact`）。
///
/// 已知密钥值从调用方传进来：读法在 `HubIPC.SecretLeakGuard` 里，
/// 而 `HubProjects` 不依赖 `HubIPC`（见 `Package.swift`），抄一份读法又会漂。
public struct DiagnosticBundle: Sendable {

    /// 界面层才知道的几件事。
    public struct Facts: Sendable {
        public var projectsFile: String?
        public var projectCount: Int
        public var hookHealthy: Bool?
        public var socketListening: Bool?

        public init(
            projectsFile: String? = nil,
            projectCount: Int = 0,
            hookHealthy: Bool? = nil,
            socketListening: Bool? = nil
        ) {
            self.projectsFile = projectsFile
            self.projectCount = projectCount
            self.hookHealthy = hookHealthy
            self.socketListening = socketListening
        }
    }

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// 带几天的 hub 日志。
    static let logDays = 3
    /// launch.log 只要尾巴。
    static let launchLogLines = 2000
    /// 带最近几次发布。
    static let publishRuns = 10

    public var home: URL
    /// `~/Library/Application Support/claude-hub`。
    public var supportDirectory: URL
    public var logsDirectory: URL
    public var knownSecrets: [String]
    public var facts: Facts
    /// UserDefaults 里本 app 的设置，已经转成字符串。见 `appSettings`。
    public var settings: [String: String]
    /// 探测外部命令版本要跑十来个进程、最长几十秒；测试里关掉。
    public var probeTools: Bool
    public var now: Date

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        supportDirectory: URL? = nil,
        logsDirectory: URL? = nil,
        knownSecrets: [String] = [],
        facts: Facts = Facts(),
        settings: [String: String] = [:],
        probeTools: Bool = true,
        now: Date = Date()
    ) {
        let support = supportDirectory
            ?? home.appendingPathComponent("Library/Application Support/claude-hub")
        self.home = home
        self.supportDirectory = support
        self.logsDirectory = logsDirectory ?? support.appendingPathComponent("logs")
        self.knownSecrets = knownSecrets
        self.facts = facts
        self.settings = settings
        self.probeTools = probeTools
        self.now = now
    }

    /// 默认文件名：`VibeForeman-诊断-2026-11-30.zip`。
    public static func defaultFileName(now: Date = Date()) -> String {
        "VibeForeman-诊断-\(day(now)).zip"
    }

    // MARK: - 导出

    /// 生成 zip 并放到 `destination`（已存在就覆盖 —— 保存对话框已经问过了）。
    ///
    /// 先在临时目录里摆好、打好包，最后一步才移过去：
    /// 中途失败不会在用户选的位置留下半个 zip。
    public func export(to destination: URL) throws {
        HubLog.file.flush()

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("hub-diagnostic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }

        let folderName = destination.deletingPathExtension().lastPathComponent
        let staging = work.appendingPathComponent(folderName.isEmpty ? "diagnostic" : folderName)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try stage(into: staging)

        let zip = work.appendingPathComponent("bundle.zip")
        // --keepParent：解压出来是一个文件夹，不会把一堆文件撒在对方桌面上。
        let r = Shell.run(
            "/usr/bin/ditto", ["-c", "-k", "--keepParent", staging.path, zip.path], timeout: 120
        )
        guard r.answered, r.succeeded else {
            throw Failure(message: "打包失败：\(r.diagnostic)")
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: zip, to: destination)
        HubLog.app.info("已导出诊断包：\(redact(destination.path))")
    }

    /// 把要打包的文件摆进 `directory`。返回写了哪些（相对路径），测试用。
    @discardableResult
    func stage(into directory: URL) throws -> [String] {
        var written: [String] = []

        func put(_ relative: String, _ text: String) throws {
            let url = directory.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(redact(text).utf8).write(to: url)
            written.append(relative)
        }

        // 1) 最近几天的 hub 日志
        for url in recentLogs() {
            guard let text = readText(url) else { continue }
            try put("logs/" + url.lastPathComponent, text)
        }

        // 2) launch.log 的尾巴
        let launch = supportDirectory.appendingPathComponent("launch.log")
        if let text = readTail(launch) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            try put("launch.log", lines.suffix(Self.launchLogLines).joined(separator: "\n"))
        }

        // 3) 最近几次发布：只要 record.json 和 events.log，plan.json 等其余文件不带
        for run in recentRuns() {
            for name in ["record.json", "events.log"] {
                let url = run.appendingPathComponent(name)
                guard let text = readText(url) else { continue }
                try put("publisher-runs/\(run.lastPathComponent)/\(name)", text)
            }
        }

        try put("system.txt", systemReport())
        try put("settings.txt", settingsReport())
        return written
    }

    // MARK: - 挑文件

    func recentLogs() -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: logsDirectory.path)
        else { return [] }
        let earliest = Self.day(
            Calendar.current.date(byAdding: .day, value: -(Self.logDays - 1), to: now) ?? now
        )
        return names
            .filter { name in HubLogFile.day(ofFileName: name).map { $0 >= earliest } ?? false }
            .sorted()
            .map { logsDirectory.appendingPathComponent($0) }
    }

    func recentRuns() -> [URL] {
        let root = supportDirectory.appendingPathComponent("publisher/runs")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path)
        else { return [] }

        // 按 record.json 的修改时间排：目录的 mtime 只在增删文件时变，
        // 一次发布写了很久的 events.log 不会刷新它。
        func stamp(_ dir: URL) -> Date {
            let candidates = ["record.json", "events.log"].map { dir.appendingPathComponent($0).path }
            return candidates.compactMap {
                (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
            }.max() ?? .distantPast
        }
        return names
            .map { root.appendingPathComponent($0) }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .map { ($0, stamp($0)) }
            .sorted { $0.1 > $1.1 }
            .prefix(Self.publishRuns)
            .map(\.0)
    }

    // MARK: - 排除清单

    /// 绝不能进包的位置。点名清单本来就不会挑到它们，这里是兜底。
    ///
    /// 前四项抄自 `HubIPC.SensitivePaths.prefixes`（`HubProjects` 看不见 `HubIPC`），
    /// `HubUITests/SensitivePathsAgreementTests` 会对账，那边加了这边没加会红。
    public static let excludedFragments = [
        ".vibe-foreman/env/",
        "Library/Application Support/claude-hub/shared-secrets.dat",
        "Library/Application Support/claude-hub/credentials.dat",
        "Library/Application Support/claude-hub/publisher.dat",
        "/.ssh/",
        // 审批日志里全是命令原文，可能带着凭据。
        "approval-log.json",
    ]

    /// 也按文件名拦：测试和自定义目录下，路径不一定长得像真实家目录。
    static let excludedNames: Set<String> = [
        "publisher.dat", "shared-secrets.dat", "credentials.dat", "approval-log.json",
    ]

    public static func isExcluded(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if excludedNames.contains(name) || name.hasSuffix(".dat") || name.hasSuffix(".hubbak") { return true }
        return excludedFragments.contains { path.contains($0) }
    }

    // MARK: - 读

    /// 只读点名清单里的文件，过一遍排除清单；读不了就当没有。
    func readText(_ url: URL) -> String? {
        guard !Self.isExcluded(url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 只读文件末尾一段：launch.log 从不轮转，可能已经几十 MB。
    func readTail(_ url: URL, maxBytes: UInt64 = 4 * 1024 * 1024) -> String? {
        guard !Self.isExcluded(url.path), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > maxBytes ? size - maxBytes : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 脱敏

    static let mask = "‹已打码›"

    /// 进包之前每一份文本都要过这里。
    public func redact(_ text: String) -> String {
        Self.redact(text, home: home.path, secrets: knownSecrets)
    }

    /// 顺序有讲究：先换已知密钥值（整段精确匹配，最可靠），再按格式打码，
    /// 最后才把家目录换成 `~` —— 反过来的话，一个恰好包含家目录的值就对不上了。
    public static func redact(_ text: String, home: String, secrets: [String]) -> String {
        var out = text

        // 长的先换：一个值是另一个值的前缀时，先换短的会留下半截。
        for secret in Set(secrets).filter({ $0.count >= 8 }).sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(of: secret, with: mask)
        }

        // 私钥整块。没有 END 的（被截断的日志）一直删到结尾。
        out = replace(
            #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#,
            in: out
        ) { _ in "-----私钥已删除-----" }

        // 有固定前缀的 token。
        out = replace(#"\bsk-[A-Za-z0-9_\-]{16,}"#, in: out) { _ in "sk-" + mask }
        out = replace(#"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#, in: out) { _ in mask }
        out = replace(#"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#, in: out) { _ in mask }
        out = replace(#"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{8,}"#, in: out) { $0[1] + " " + mask }

        // Authorization 头：整行的值都打掉。
        out = replace(#"(?im)(authorization\s*:\s*)[^\r\n]*"#, in: out) { $0[1] + mask }

        // key=value / "key": "value" 形式。键名允许带前缀（GITHUB_TOKEN、db_password），
        // 但后面必须是词边界 —— 不然 `tokens: 1234` 这种用量统计也会被打掉。
        out = replace(
            #"(?i)(\b[A-Za-z0-9_\-]*(?:password|passwd|token|secret|api[_\-]?key|access[_\-]?key)\b"?\s*[:=]\s*)("[^"\n]*"|'[^'\n]*'|[^\s"',;&]+)"#,
            in: out
        ) { groups in
            let value = groups[2]
            if value.hasPrefix("\"") { return groups[1] + "\"" + mask + "\"" }
            if value.hasPrefix("'") { return groups[1] + "'" + mask + "'" }
            return groups[1] + mask
        }

        // URL 里内嵌的凭据：https://user:pass@host
        out = replace(#"(://)[^/\s:@]+:[^/\s@]+@"#, in: out) { $0[1] + mask + "@" }

        // 家目录 → ~。带上结尾的斜杠一起比，免得 /Users/li 把 /Users/lizi 也换了。
        if !home.isEmpty, home != "/" {
            let base = home.hasSuffix("/") ? String(home.dropLast()) : home
            out = out.replacingOccurrences(of: base + "/", with: "~/")
            out = replace("\(NSRegularExpression.escapedPattern(for: base))(?![A-Za-z0-9_.\\-])", in: out) { _ in "~" }
        }
        return out
    }

    /// 正则替换，`transform` 拿到的是各分组（0 = 整段，没匹配上的分组是空串）。
    static func replace(_ pattern: String, in text: String, transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map { i -> String in
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            out += transform(groups)
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    // MARK: - system.txt / settings.txt

    func systemReport() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "未知（不是从 app 里跑的）"
        let build = info["CFBundleVersion"] as? String ?? "未知"

        var lines = [
            "导出时间：\(ISO8601DateFormatter().string(from: now))",
            "软件版本：\(version)（build \(build)）",
            "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "芯片架构：\(Self.machine())",
            "",
            "## 项目配置",
            "projects.yaml：\(facts.projectsFile ?? "找不到")",
            "项目数：\(facts.projectCount)",
            "",
            "## Hook",
            "hook 安装：\(Self.yesNo(facts.hookHealthy, yes: "正常", no: "有缺失或指向旧的 hubctl"))",
            "socket 监听：\(Self.yesNo(facts.socketListening, yes: "在监听", no: "没在监听"))",
            "",
            "## 外部命令",
        ]
        if probeTools {
            lines += Self.tools.map { tool in "\(tool.name)：\(probe(tool))" }
        } else {
            lines.append("（未探测）")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func settingsReport() -> String {
        guard !settings.isEmpty else { return "（没有本 app 的 UserDefaults 设置）\n" }
        return settings.keys.sorted().map { "\($0) = \(settings[$0] ?? "")" }.joined(separator: "\n") + "\n"
    }

    /// UserDefaults 里属于本 app 的非敏感项。
    ///
    /// 键名像密钥的整项不要（值再脱敏也只是打码，不如压根不带）；
    /// 系统自己塞的 `NS*` / `Apple*`（窗口位置之类）没有排障价值，也不要。
    public static func appSettings(
        _ defaults: UserDefaults = .standard,
        domain: String = "dev.hengjun.claude-hub"
    ) -> [String: String] {
        let all = defaults.persistentDomain(forName: domain) ?? [:]
        var out: [String: String] = [:]
        for (key, value) in all {
            let lower = key.lowercased()
            if key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple") { continue }
            if ["secret", "token", "password", "apikey", "api_key", "credential"].contains(where: lower.contains) {
                continue
            }
            out[key] = String(describing: value)
        }
        return out
    }

    struct Tool: Sendable {
        let name: String
        let versionArgs: [String]
    }

    static let tools: [Tool] = [
        Tool(name: "git", versionArgs: ["--version"]),
        Tool(name: "gh", versionArgs: ["--version"]),
        Tool(name: "tmux", versionArgs: ["-V"]),
        Tool(name: "docker", versionArgs: ["--version"]),
        Tool(name: "node", versionArgs: ["--version"]),
        Tool(name: "go", versionArgs: ["version"]),
        Tool(name: "claude", versionArgs: ["--version"]),
        Tool(name: "codex", versionArgs: ["--version"]),
        Tool(name: "sqlite3", versionArgs: ["--version"]),
    ]

    /// GUI app 从 launchd 拿到的 PATH 里没有 Homebrew 和各种用户目录，只能自己挨个找。
    /// 这里要回答的就是「app 看不看得见这个命令」，所以用的是 app 自己会去找的那几个位置。
    func searchDirectories() -> [String] {
        let h = home.path
        return [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
            "/usr/local/go/bin", "/opt/homebrew/opt/go/bin",
            "/Applications/Docker.app/Contents/Resources/bin",
            h + "/.local/bin", h + "/.claude/local", h + "/.npm-global/bin",
            h + "/.bun/bin", h + "/go/bin", h + "/.volta/bin",
        ]
    }

    func probe(_ tool: Tool) -> String {
        guard let path = searchDirectories()
            .map({ $0 + "/" + tool.name })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return "找不到" }

        let r = Shell.run(path, tool.versionArgs, timeout: 8)
        guard r.answered, r.succeeded else { return "\(path)（版本查不到：\(r.diagnostic)）" }
        let first = r.stdout.split(separator: "\n").first.map(String.init) ?? ""
        return "\(path)  \(first.trimmingCharacters(in: .whitespaces))"
    }

    /// socket 有没有人在 accept。只看文件在不在不够：app 崩了之后文件会留着。
    public static func socketAccepts(path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) == 0 }
        }
    }

    static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func yesNo(_ value: Bool?, yes: String, no: String) -> String {
        value.map { $0 ? yes : no } ?? "未知"
    }

    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
