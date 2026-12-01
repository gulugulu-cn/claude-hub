import Foundation
import os

/// 统一日志。
///
/// ## 为什么不用 `NSLog`
///
/// 被坑过两次：`NSLog("会话数 \(count)")` 在 `log show` 里显示成 `<private>` ——
/// 统一日志默认把所有插值当敏感数据。排障时看到一串 `<private>`，等于没打日志。
///
/// 而 `NSLog("%{public}d", count)` 也是错的：`{public}` 是 `os_log` 的格式语法，
/// `NSLog` 不认，会把 `{public}d` 原样打出来。**只有 `Logger` 的 `privacy:` 参数
/// 是对的做法。**
///
/// 这里的内容都是本机路径、会话数、决策结果，没有敏感信息，所以一律 public。
///
/// ## 为什么还要落一份文件
///
/// `log show` 只在这台机器上、只在会用的人手里有用。别人用的时候报了错，
/// 维护者要的是一个能直接发过来的文件 —— 所以每条同时写进
/// `~/Library/Application Support/claude-hub/logs/hub-YYYY-MM-DD.log`，
/// 诊断包从这里取。另外本机实测 ad-hoc 签名的包 `log show` 经常什么都看不到
/// （见 `TerminalDispatch.trace` 的注释），文件是唯一靠得住的那份。
///
/// 用法和原来几乎一样，只是插值不用再写 `privacy:`：
///
///     HubLog.app.info("已自动装好 \(count) 类 hook")
///     HubLog.shell.warning("tmux 退出码 \(status)")
public enum HubLog {

    static let subsystem = "dev.hengjun.claude-hub"

    public static let app = HubLogChannel("app")
    public static let island = HubLogChannel("island")
    public static let ipc = HubLogChannel("ipc")
    public static let jump = HubLogChannel("jump")
    public static let publish = HubLogChannel("publish")
    public static let cleanup = HubLogChannel("cleanup")
    public static let shell = HubLogChannel("shell")

    /// 落盘的那一份。目录可以换（测试里换成临时目录），见 `HubLogFile`。
    public static let file = HubLogFile(directory: HubLogFile.defaultDirectory)

    // MARK: - 级别

    static let verboseKey = "hub.log.verbose"

    /// 「详细」= 连 debug 也记。默认关（「普通」只记 info 及以上）。
    ///
    /// 存 UserDefaults 而不是跟其他设置一样存 json：日志在 app 起来的第一时间就要写，
    /// 那时候任何 store 都还没加载。
    public static var verbose: Bool {
        get { UserDefaults.standard.bool(forKey: verboseKey) }
        set { UserDefaults.standard.set(newValue, forKey: verboseKey) }
    }

    /// 看日志的命令，写在这里省得每次去翻。
    ///
    ///     log stream --predicate 'subsystem == "dev.hengjun.claude-hub"' --style compact
    ///     log show   --predicate 'subsystem == "dev.hengjun.claude-hub"' --last 10m --style compact
    public static let howToRead = """
    log stream --predicate 'subsystem == "dev.hengjun.claude-hub"' --style compact
    """
}

public enum HubLogLevel: Int, Sendable, Comparable {
    case debug, info, warning, error

    /// 文件里的级别列。定宽，`grep` 和肉眼对齐都方便。
    var label: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO "
        case .warning: "WARN "
        case .error: "ERROR"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 一个日志分类。同时写 `os.Logger` 和日志文件。
///
/// 只收 `String`：`Logger` 的插值是编译期展开的专用类型，没法原样转手给文件。
/// 统一先拼成字符串再一律按 public 记，正好也消灭了「忘写 privacy 变成 <private>」那类坑。
public struct HubLogChannel: Sendable {
    public let category: String
    private let logger: Logger

    public init(_ category: String) {
        self.category = category
        self.logger = Logger(subsystem: HubLog.subsystem, category: category)
    }

    public func debug(_ message: String) { emit(.debug, message) }
    public func info(_ message: String) { emit(.info, message) }
    public func warning(_ message: String) { emit(.warning, message) }
    public func error(_ message: String) { emit(.error, message) }

    private func emit(_ level: HubLogLevel, _ message: String) {
        if level == .debug, !HubLog.verbose { return }
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        HubLog.file.append(level: level, category: category, message: message)
    }
}

/// 按天滚动的日志文件。
///
/// 写入全在一个串行队列里异步做：调用方很多在主线程（界面事件）或者
/// 卡在 `Shell.run` 的探测线程上，不能因为一次磁盘写入把它们拖住。
/// 可变状态（目录、打开的文件）只在这个队列里碰，所以标 `@unchecked Sendable`。
public final class HubLogFile: @unchecked Sendable {

    /// 保留几天。超过的文件启动时删掉。
    public static let retentionDays = 7
    /// 所有日志文件加起来的上限。超了从最旧的删起。
    public static let maxTotalBytes: Int64 = 50 * 1024 * 1024

    /// 默认目录。**只有真的跑在 app 里才给**：`swift test`、hubprobe 这些
    /// 也会走到 HubLog，它们不该往用户真实的日志目录里掺东西。
    /// 用 bundle id 判断，不用"有没有 XCTest"——后者对 hubprobe 没用。
    public static var defaultDirectory: URL? {
        guard Bundle.main.bundleIdentifier == HubLog.subsystem else { return nil }
        return standardDirectory
    }

    /// 真实的日志目录，不管当前是不是 app。设置页「打开日志目录」和诊断包用。
    public static var standardDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/claude-hub/logs")
    }

    private let queue = DispatchQueue(label: "hub.log.file")
    private var directory: URL?
    private var handle: FileHandle?
    private var handleDay: String?

    private let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public init(directory: URL?) {
        self.directory = directory
        // 「启动时清理」就放在这里：`HubLog.file` 是懒加载的，第一条日志 = app 刚起来。
        queue.async { self.pruneLocked(now: Date()) }
    }

    /// 换目录（nil = 不落盘）。测试用它指到临时目录。
    public func setDirectory(_ url: URL?) {
        queue.async {
            self.closeLocked()
            self.directory = url
            self.pruneLocked(now: Date())
        }
    }

    /// 时间在调用方取：异步写入时再取的话，排队久了时间线会错位。
    public func append(level: HubLogLevel, category: String, message: String, at date: Date = Date()) {
        queue.async {
            guard self.directory != nil else { return }
            // 多行消息的后续行缩进两格，一眼就能看出它们属于上一条。
            let body = message.replacingOccurrences(of: "\n", with: "\n  ")
            let line = "\(self.stampFormatter.string(from: date)) \(level.label) \(category) \(body)\n"
            self.writeLocked(Data(line.utf8), day: self.dayFormatter.string(from: date))
        }
    }

    /// 等队列里已有的写入落完。测试、导出诊断包前用。
    public func flush() {
        queue.sync { try? self.handle?.synchronize() }
    }

    /// 删掉超期和超量的文件。
    public func prune(now: Date = Date()) {
        queue.sync { self.pruneLocked(now: now) }
    }

    // MARK: - 队列内

    private func writeLocked(_ data: Data, day: String) {
        guard let directory else { return }
        if handleDay != day {
            closeLocked()
            let url = directory.appendingPathComponent("hub-\(day).log")
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
            handleDay = day
        }
        try? handle?.write(contentsOf: data)
    }

    private func closeLocked() {
        try? handle?.close()
        handle = nil
        handleDay = nil
    }

    private func pruneLocked(now: Date) {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }

        // 按文件名里的日期判断，不看 mtime：mtime 会被拷贝、解压、touch 改掉。
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.retentionDays, to: now) ?? now
        let cutoffDay = dayFormatter.string(from: cutoff)

        var kept: [(name: String, size: Int64)] = []
        for name in names {
            guard let day = Self.day(ofFileName: name) else { continue }
            let url = directory.appendingPathComponent(name)
            if day <= cutoffDay {
                if day == handleDay { closeLocked() }
                try? FileManager.default.removeItem(at: url)
                continue
            }
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            kept.append((name, (attributes?[.size] as? Int64) ?? 0))
        }

        // 总量超了从最旧的删起。文件名里的日期是定宽的，字典序 = 时间序。
        var total = kept.reduce(0) { $0 + $1.size }
        for file in kept.sorted(by: { $0.name < $1.name }) where total > Self.maxTotalBytes {
            if Self.day(ofFileName: file.name) == handleDay { closeLocked() }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file.name))
            total -= file.size
        }
    }

    /// `hub-2026-11-30.log` → `2026-11-30`。不是这个形状的文件一律不碰。
    public static func day(ofFileName name: String) -> String? {
        guard name.hasPrefix("hub-"), name.hasSuffix(".log") else { return nil }
        let day = String(name.dropFirst(4).dropLast(4))
        guard day.count == 10,
              day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        else { return nil }
        return day
    }
}
