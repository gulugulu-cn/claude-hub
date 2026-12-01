import AppKit
import Foundation
import HubCore
import HubProbe

/// 磁盘清理：Claude / Codex 产生的缓存和旧会话，以及各类构建缓存。
///
/// 背景：实测这台机器上 `~/.codex/sessions` 一个目录就涨到 25 GB（单个会话
/// 能有 1.8 GB），Docker 的 buildx 构建器缓存 37 GB，`go-build` 13 GB ——
/// 都是 AI 工具和构建一跑就自己长、从来没人回收的东西。
///
/// ## 安全边界
///
/// - 清单是**写死的白名单**，不接受外部传入路径。一个能 `rm -rf` 任意路径的
///   入口迟早会被一个算错的变量喂进 `$HOME`。
/// - 目录类只清**内容**，目录本身留着：很多工具发现缓存目录不存在会报错，
///   而发现它是空的只会重建。
/// - 会话类只删 N 天前的文件：最近的会话可能还要 resume。
/// - Docker 只删匿名卷（Docker ≥ 23 的 `volume prune` 默认行为），
///   有名字的卷里通常是本地数据库的数据，删了就真没了。
public enum CleanupGroup: String, CaseIterable, Sendable {
    case claude = "Claude"
    case codex = "Codex"
    case build = "构建缓存"
}

public enum CleanupRisk: Sendable {
    /// 纯缓存，删了工具会自己重建，代价只是下次慢一点。默认勾选。
    case safe
    /// 删了会丢点东西（旧会话没法 resume、图片没了、要重新下载）。默认不勾。
    case careful
}

public enum CleanupAction: Sendable, Equatable {
    /// 清空这些目录的内容（目录本身保留），跳过名字在 `keep` 里的直接子项。
    case emptyDirectories([String], keep: Set<String> = [])
    /// 只删修改时间早于 `days` 天的普通文件，再删掉因此变空的子目录。
    case oldFiles([String], days: Int)
    /// 所有构建器的构建缓存（默认构建器 + docker-container 驱动的 buildx 构建器）。
    case dockerBuildCache
    /// 已停止的容器、没有容器在用的镜像、没人用的匿名卷。
    case dockerIdle
}

public struct CleanupTarget: Identifiable, Sendable {
    public let id: String
    public let group: CleanupGroup
    public let title: String
    /// 是什么、删了有什么后果。界面上原样展示，要写人话。
    public let detail: String
    public let risk: CleanupRisk
    public let action: CleanupAction
    /// 这个 app 在跑时不能清（它正握着这些文件）。存 bundle id。
    public let blockingApp: String?

    public init(
        id: String, group: CleanupGroup, title: String, detail: String,
        risk: CleanupRisk, action: CleanupAction, blockingApp: String? = nil
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.detail = detail
        self.risk = risk
        self.action = action
        self.blockingApp = blockingApp
    }
}

/// 一项能腾出多少。`unavailable` 非空表示量不出来（比如 Docker 没开），此时不能清。
public struct CleanupEstimate: Sendable, Equatable {
    public let bytes: Int64
    public let unavailable: String?

    public init(bytes: Int64, unavailable: String? = nil) {
        self.bytes = bytes
        self.unavailable = unavailable
    }
}

public struct CleanupOutcome: Sendable, Equatable {
    public let freed: Int64
    /// 部分失败也算失败：照实报，不吞。
    public let error: String?

    public init(freed: Int64, error: String? = nil) {
        self.freed = freed
        self.error = error
    }
}

/// 详情里的一行：这一项具体会删掉的一个东西。
public struct CleanupDetail: Identifiable, Sendable, Equatable {
    /// 删这一行时具体动的是什么。
    public enum Handle: Sendable, Equatable, Hashable {
        case path(String)
        case dockerContainer(String)
        case dockerImage(String)
        case dockerVolume(String)
        /// nil = 默认构建器。
        case dockerBuilder(String?)
    }

    public var id: Handle { handle }
    public let name: String
    public let handle: Handle
    public let note: String
    public let bytes: Int64

    /// 本地路径（能「在访达中显示」）。Docker 的条目没有。
    public var path: String? {
        if case .path(let p) = handle { return p }
        return nil
    }

    public init(name: String, handle: Handle, note: String = "", bytes: Int64) {
        self.name = name
        self.handle = handle
        self.note = note
        self.bytes = bytes
    }
}

public enum DiskCleanup {

    static let claudeDesktop = "com.anthropic.claudefordesktop"

    /// 清理清单。顺序就是界面顺序。
    public static func catalog(home: String = NSHomeDirectory()) -> [CleanupTarget] {
        let lib = home + "/Library"
        let claudeSupport = lib + "/Application Support/Claude"
        return [
            CleanupTarget(
                id: "claude-cli-cache", group: .claude, title: "Claude Code 缓存",
                detail: "~/Library/Caches/claude-cli-nodejs。Claude Code 按需重建。",
                risk: .safe, action: .emptyDirectories([lib + "/Caches/claude-cli-nodejs"])
            ),
            CleanupTarget(
                id: "claude-desktop-cache", group: .claude, title: "Claude 桌面版网页缓存",
                detail: "Cache / Code Cache / GPUCache 等。需要先退出 Claude 桌面版。",
                risk: .safe,
                action: .emptyDirectories([
                    "Cache", "Code Cache", "GPUCache", "GPUPersistentCache",
                    "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache",
                ].map { claudeSupport + "/" + $0 }),
                blockingApp: claudeDesktop
            ),
            CleanupTarget(
                id: "claude-vm", group: .claude, title: "Claude 桌面版虚拟机镜像",
                detail: "vm_bundles，Cowork 等沙盒用的虚拟机。下次用到时会重新下载（约 10 GB）。需要先退出 Claude 桌面版。",
                risk: .careful, action: .emptyDirectories([claudeSupport + "/vm_bundles"]),
                blockingApp: claudeDesktop
            ),
            CleanupTarget(
                id: "claude-sessions", group: .claude, title: "Claude Code 30 天前的会话",
                detail: "~/.claude/projects 里的旧会话记录。删了这些会话就不能 resume，用量页也统计不到。",
                risk: .careful, action: .oldFiles([home + "/.claude/projects"], days: 30)
            ),
            CleanupTarget(
                id: "codex-cache", group: .codex, title: "Codex 缓存",
                detail: "~/Library/Caches/com.openai.codex。自动更新程序的目录保留，删了会让正在进行的更新失败。",
                risk: .safe,
                action: .emptyDirectories(
                    [lib + "/Caches/com.openai.codex"], keep: ["org.sparkle-project.Sparkle"]
                )
            ),
            CleanupTarget(
                id: "codex-sessions", group: .codex, title: "Codex 7 天前的会话",
                detail: "~/.codex/sessions 和 archived_sessions。单个会话能有 1 GB 以上。删了这些会话就不能 resume。",
                risk: .careful,
                action: .oldFiles(
                    [home + "/.codex/sessions", home + "/.codex/archived_sessions"], days: 7
                )
            ),
            CleanupTarget(
                id: "codex-images", group: .codex, title: "Codex 生成的图片",
                detail: "~/.codex/generated_images。要留的图请先另存。",
                risk: .careful, action: .emptyDirectories([home + "/.codex/generated_images"])
            ),
            CleanupTarget(
                id: "docker-build", group: .build, title: "Docker 构建缓存",
                detail: "所有构建器（含 buildx 自建的构建器）的缓存。下次构建会从头来，慢一些。",
                risk: .safe, action: .dockerBuildCache
            ),
            CleanupTarget(
                id: "docker-idle", group: .build, title: "Docker 闲置容器和镜像",
                detail: "已停止的容器、没有容器在用的镜像、匿名卷。正在运行的容器和有名字的数据卷不动。",
                risk: .careful, action: .dockerIdle
            ),
            CleanupTarget(
                id: "go-build", group: .build, title: "Go 编译缓存",
                detail: "~/Library/Caches/go-build。下次编译自动重建。",
                risk: .safe, action: .emptyDirectories([lib + "/Caches/go-build"])
            ),
            CleanupTarget(
                id: "golangci-lint", group: .build, title: "golangci-lint 缓存",
                detail: "~/Library/Caches/golangci-lint。",
                risk: .safe, action: .emptyDirectories([lib + "/Caches/golangci-lint"])
            ),
            CleanupTarget(
                id: "npm", group: .build, title: "npm 缓存",
                detail: "~/.npm/_cacache。下次安装依赖会重新下载。",
                risk: .safe, action: .emptyDirectories([home + "/.npm/_cacache"])
            ),
            CleanupTarget(
                id: "python", group: .build, title: "uv / pip 缓存",
                detail: "~/.cache/uv 和 ~/Library/Caches/pip。下次安装依赖会重新下载。",
                risk: .safe,
                action: .emptyDirectories([home + "/.cache/uv", lib + "/Caches/pip"])
            ),
            CleanupTarget(
                id: "xcode", group: .build, title: "Xcode / SwiftPM 构建缓存",
                detail: "DerivedData 和 SwiftPM 缓存。下次构建会慢一些。",
                risk: .safe,
                action: .emptyDirectories([
                    lib + "/Developer/Xcode/DerivedData", lib + "/Caches/org.swift.swiftpm",
                ])
            ),
            CleanupTarget(
                id: "gradle", group: .build, title: "Gradle 缓存",
                detail: "~/.gradle/caches。下次构建会重新下载依赖。",
                risk: .safe, action: .emptyDirectories([home + "/.gradle/caches"])
            ),
        ]
    }

    // MARK: - 量

    public static func measure(_ target: CleanupTarget, now: Date = Date()) -> CleanupEstimate {
        switch target.action {
        case .emptyDirectories(let roots, let keep):
            return CleanupEstimate(bytes: diskUsage(roots.flatMap { children(of: $0, skipping: keep) }))
        case .oldFiles(let roots, let days):
            let files = roots.flatMap { oldFiles(under: $0, days: days, now: now) }
            return CleanupEstimate(bytes: files.reduce(0) { $0 + $1.size })
        case .dockerBuildCache:
            guard let docker = dockerPath() else { return dockerMissing }
            let df = dockerDiskUsage(docker)
            guard let df else { return dockerDown }
            let buildx = containerBuilders(docker).reduce(Int64(0)) { sum, name in
                let r = Shell.run(docker, ["buildx", "du", "--builder", name], timeout: 60)
                return sum + (parseLabeledSize(r.stdout, label: "Total:") ?? 0)
            }
            return CleanupEstimate(bytes: (df["Build Cache"] ?? 0) + buildx)
        case .dockerIdle:
            guard let docker = dockerPath() else { return dockerMissing }
            let r = Shell.run(docker, ["system", "df", "-v", "--format", "json"], timeout: 120)
            guard r.answered, r.succeeded else { return dockerDown }
            return CleanupEstimate(bytes: dockerIdleBytes(r.stdout))
        }
    }

    // MARK: - 详情

    /// 这一项具体会删哪些东西，按大小降序。只读，不删任何东西。
    public static func details(_ target: CleanupTarget, now: Date = Date()) -> [CleanupDetail] {
        let home = NSHomeDirectory()
        func short(_ path: String) -> String {
            path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        }
        switch target.action {
        case .emptyDirectories(let roots, let keep):
            let items = roots.flatMap { children(of: $0, skipping: keep) }
            let sizes = diskUsageEach(items)
            return items.map { path in
                CleanupDetail(
                    name: (path as NSString).lastPathComponent,
                    handle: .path(path),
                    note: short((path as NSString).deletingLastPathComponent),
                    bytes: sizes[path] ?? 0
                )
            }
            .sorted { $0.bytes > $1.bytes }
        case .oldFiles(let roots, let days):
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return roots.flatMap { oldFiles(under: $0, days: days, now: now) }.map { file in
                let modified = (try? URL(fileURLWithPath: file.path)
                    .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return CleanupDetail(
                    name: (file.path as NSString).lastPathComponent,
                    handle: .path(file.path),
                    note: [modified.map { "改于 " + formatter.string(from: $0) }, 
                           short((file.path as NSString).deletingLastPathComponent)]
                        .compactMap { $0 }.joined(separator: " · "),
                    bytes: file.size
                )
            }
            .sorted { $0.bytes > $1.bytes }
        case .dockerBuildCache:
            guard let docker = dockerPath(), let df = dockerDiskUsage(docker) else { return [] }
            var rows = [CleanupDetail(
                name: "默认构建器", handle: .dockerBuilder(nil), note: "docker builder",
                bytes: df["Build Cache"] ?? 0
            )]
            for name in containerBuilders(docker) {
                let r = Shell.run(docker, ["buildx", "du", "--builder", name], timeout: 60)
                rows.append(CleanupDetail(
                    name: name, handle: .dockerBuilder(name), note: "buildx 构建器",
                    bytes: parseLabeledSize(r.stdout, label: "Total:") ?? 0
                ))
            }
            return rows.sorted { $0.bytes > $1.bytes }
        case .dockerIdle:
            guard let docker = dockerPath() else { return [] }
            let r = Shell.run(docker, ["system", "df", "-v", "--format", "json"], timeout: 120)
            guard r.answered, r.succeeded else { return [] }
            return dockerIdleItems(r.stdout).sorted { $0.bytes > $1.bytes }
        }
    }

    /// 只删详情里勾上的那几行。
    public static func clean(_ items: [CleanupDetail], of target: CleanupTarget) -> CleanupOutcome {
        logged(cleanSelected(items, of: target), target: target)
    }

    static func cleanSelected(_ items: [CleanupDetail], of target: CleanupTarget) -> CleanupOutcome {
        if let app = target.blockingApp, isRunning(bundleID: app) {
            return CleanupOutcome(freed: 0, error: "\(appName(app)) 还在运行，先退出再清")
        }
        let paths = items.compactMap(\.path)
        var outcome = paths.isEmpty ? CleanupOutcome(freed: 0) : remove(paths)
        if case .oldFiles(let roots, _) = target.action {
            for root in roots { pruneEmptyDirectories(under: root) }
        }

        let dockerItems = items.filter { $0.path == nil }
        guard !dockerItems.isEmpty else { return outcome }
        guard let docker = dockerPath() else {
            return CleanupOutcome(freed: outcome.freed, error: dockerMissing.unavailable)
        }
        var freed = outcome.freed
        var failures: [String] = outcome.error.map { [$0] } ?? []
        for item in dockerItems {
            let r: Shell.Result
            switch item.handle {
            case .dockerContainer(let id): r = Shell.run(docker, ["rm", id], timeout: 120)
            case .dockerImage(let id): r = Shell.run(docker, ["rmi", id], timeout: 300)
            case .dockerVolume(let name): r = Shell.run(docker, ["volume", "rm", name], timeout: 120)
            case .dockerBuilder(let name):
                let args = name.map { ["buildx", "prune", "--builder", $0, "-a", "-f"] }
                    ?? ["builder", "prune", "-a", "-f"]
                r = Shell.run(docker, args, timeout: 600)
            case .path: continue
            }
            if r.answered, r.succeeded {
                freed += item.bytes
            } else {
                failures.append("\(item.name) 删不掉")
            }
        }
        outcome = CleanupOutcome(freed: freed, error: failures.isEmpty ? nil : failures.joined(separator: "；"))
        return outcome
    }

    // MARK: - 清

    public static func clean(_ target: CleanupTarget, now: Date = Date()) -> CleanupOutcome {
        logged(cleanAll(target, now: now), target: target)
    }

    /// 清理失败落一条日志。界面上的红字关掉就没了，
    /// 而「清理页报过什么错」正是别人发诊断包过来时最想看到的。
    static func logged(_ outcome: CleanupOutcome, target: CleanupTarget) -> CleanupOutcome {
        if let error = outcome.error {
            HubLog.cleanup.warning("\(target.title)（\(target.id)）清理出错，已释放 \(outcome.freed) 字节：\(error)")
        }
        return outcome
    }

    static func cleanAll(_ target: CleanupTarget, now: Date) -> CleanupOutcome {
        if let app = target.blockingApp, isRunning(bundleID: app) {
            return CleanupOutcome(freed: 0, error: "\(appName(app)) 还在运行，先退出再清")
        }
        switch target.action {
        case .emptyDirectories(let roots, let keep):
            return remove(roots.flatMap { children(of: $0, skipping: keep) })
        case .oldFiles(let roots, let days):
            let outcome = remove(roots.flatMap { oldFiles(under: $0, days: days, now: now).map(\.path) })
            for root in roots { pruneEmptyDirectories(under: root) }
            return outcome
        case .dockerBuildCache:
            guard let docker = dockerPath() else { return CleanupOutcome(freed: 0, error: dockerMissing.unavailable) }
            var runs = [Shell.run(docker, ["builder", "prune", "-a", "-f"], timeout: 600)]
            for name in containerBuilders(docker) {
                runs.append(Shell.run(docker, ["buildx", "prune", "--builder", name, "-a", "-f"], timeout: 600))
            }
            return dockerOutcome(runs)
        case .dockerIdle:
            guard let docker = dockerPath() else { return CleanupOutcome(freed: 0, error: dockerMissing.unavailable) }
            // 顺序有讲究：先删停止的容器，它们引用的镜像和卷才会变成"没人用"。
            let runs = [
                Shell.run(docker, ["container", "prune", "-f"], timeout: 300),
                Shell.run(docker, ["image", "prune", "-a", "-f"], timeout: 600),
                Shell.run(docker, ["volume", "prune", "-f"], timeout: 300),
            ]
            return dockerOutcome(runs)
        }
    }

    /// 家目录所在卷的可用空间。
    public static func freeSpace() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// 挡着这一项的 app 名（在跑才返回）。
    public static func blocker(for target: CleanupTarget) -> String? {
        guard let app = target.blockingApp, isRunning(bundleID: app) else { return nil }
        return appName(app)
    }

    // MARK: - 文件

    static func children(of root: String, skipping keep: Set<String>) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { return [] }
        return names.filter { !keep.contains($0) }.map { root + "/" + $0 }
    }

    /// 实际占的磁盘块（`du -sk`），不是逻辑大小 —— Docker.raw 那种稀疏文件逻辑上
    /// 926 GB，实际 8 GB。
    ///
    /// 不用 FileManager 逐个文件累加：`go-build` 有几十万个小文件，
    /// 那样一项要量几十秒，`du` 几秒。
    static func diskUsage(_ paths: [String]) -> Int64 {
        diskUsageEach(paths).values.reduce(0, +)
    }

    /// 每个路径各占多少。`du -sk a b c` 本来就一行一个，一次 fork 量完。
    static func diskUsageEach(_ paths: [String]) -> [String: Int64] {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        var sizes: [String: Int64] = [:]
        // 分批：会话目录能有上千个文件，一次塞进参数会撞 ARG_MAX。
        for start in stride(from: 0, to: existing.count, by: 500) {
            let batch = Array(existing[start..<min(start + 500, existing.count)])
            let r = Shell.run("/usr/bin/du", ["-sk"] + batch, timeout: 300)
            for line in r.stdout.split(separator: "\n") {
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let kb = Int64(parts[0]) else { continue }
                sizes[String(parts[1]), default: 0] += kb * 1024
            }
        }
        return sizes
    }

    static func oldFiles(under root: String, days: Int, now: Date) -> [(path: String, size: Int64)] {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .totalFileAllocatedSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: []
        ) else { return [] }
        var found: [(String, Int64)] = []
        for case let file as URL in walker {
            guard let v = try? file.resourceValues(forKeys: Set(keys)),
                  v.isRegularFile == true,
                  let modified = v.contentModificationDate, modified < cutoff
            else { continue }
            found.append((file.path, Int64(v.totalFileAllocatedSize ?? 0)))
        }
        return found
    }

    static func remove(_ paths: [String]) -> CleanupOutcome {
        let before = diskUsage(paths)
        var failures: [String] = []
        for path in paths {
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch {
                failures.append((path as NSString).lastPathComponent)
            }
        }
        // 删不掉的（或删了一半的）还在原处，量一遍剩下的就是没腾出来的。
        let freed = max(0, before - diskUsage(paths))
        guard !failures.isEmpty else { return CleanupOutcome(freed: freed) }
        let shown = failures.prefix(3).joined(separator: "、")
        let more = failures.count > 3 ? " 等 \(failures.count) 项" : ""
        return CleanupOutcome(freed: freed, error: "\(shown)\(more) 删不掉")
    }

    /// 自底向上删空目录，根目录本身保留。
    static func pruneEmptyDirectories(under root: String) {
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: root) else { return }
        let dirs = walker.compactMap { $0 as? String }
            .map { root + "/" + $0 }
            .filter { var isDir: ObjCBool = false; return fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue }
            .sorted { $0.count > $1.count }
        for dir in dirs where (try? fm.contentsOfDirectory(atPath: dir))?.isEmpty == true {
            try? fm.removeItem(atPath: dir)
        }
    }

    // MARK: - Docker

    private static let dockerMissing = CleanupEstimate(bytes: 0, unavailable: "没装 Docker")
    private static let dockerDown = CleanupEstimate(bytes: 0, unavailable: "Docker 没在运行")

    /// GUI app 从 launchd 拿到的 PATH 里没有 /usr/local/bin，只能自己找。
    static func dockerPath() -> String? {
        [
            "/usr/local/bin/docker", "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `docker system df` 每一类的可回收量。Docker 没在跑时返回 nil。
    static func dockerDiskUsage(_ docker: String) -> [String: Int64]? {
        let r = Shell.run(docker, ["system", "df", "--format", "{{json .}}"], timeout: 60)
        guard r.answered, r.succeeded else { return nil }
        var result: [String: Int64] = [:]
        for line in r.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = row["Type"] as? String,
                  let reclaimable = row["Reclaimable"] as? String
            else { continue }
            // "3.965GB (94%)" —— 只要前半截。
            let size = reclaimable.split(separator: " ").first.map(String.init) ?? ""
            result[type] = parseDockerSize(size) ?? 0
        }
        return result
    }

    /// docker-container 驱动的 buildx 构建器。它们的缓存存在构建器自己的卷里，
    /// `docker builder prune` 管不到 —— 实测漏掉的就是这 37 GB。
    static func containerBuilders(_ docker: String) -> [String] {
        let r = Shell.run(docker, ["buildx", "ls", "--format", "json"], timeout: 30)
        guard r.answered, r.succeeded else { return [] }
        return r.stdout.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  row["Driver"] as? String == "docker-container"
            else { return nil }
            return row["Name"] as? String
        }
    }

    /// 「闲置」真正能腾出多少：已停止容器 + 没有运行中容器在用的镜像 + 没人挂的匿名卷。
    ///
    /// 不能直接用 `docker system df` 的 Reclaimable：它把运行中容器在用的镜像
    /// 也算成可回收（实测 7 个镜像全在用，它报 3.7 GB / 100%），照着清一个字节都腾不出来。
    static func dockerIdleBytes(_ json: String) -> Int64 {
        dockerIdleItems(json).reduce(0) { $0 + $1.bytes }
    }

    static func dockerIdleItems(_ json: String) -> [CleanupDetail] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        let containers = root["Containers"] as? [[String: Any]] ?? []
        let images = root["Images"] as? [[String: Any]] ?? []
        let volumes = root["Volumes"] as? [[String: Any]] ?? []
        func size(_ row: [String: Any], _ key: String) -> Int64 {
            parseDockerSize(row[key] as? String ?? "") ?? 0
        }
        var items: [CleanupDetail] = []

        let running = containers.filter { $0["State"] as? String == "running" }
        let inUse = Set(running.compactMap { $0["Image"] as? String })
        for c in containers where c["State"] as? String != "running" {
            items.append(CleanupDetail(
                name: c["Names"] as? String ?? "容器",
                handle: .dockerContainer(c["ID"] as? String ?? ""),
                note: "已停止的容器 · \(c["Image"] as? String ?? "") · \(c["Status"] as? String ?? "")",
                bytes: size(c, "Size")
            ))
        }

        for image in images {
            let repo = image["Repository"] as? String ?? ""
            let tag = image["Tag"] as? String ?? ""
            let id = image["ID"] as? String ?? ""
            let names: Set<String> = [
                "\(repo):\(tag)", tag == "latest" ? repo : "", id,
                String(id.dropFirst("sha256:".count).prefix(12)),
            ]
            guard inUse.isDisjoint(with: names) else { continue }
            items.append(CleanupDetail(
                name: repo == "<none>" ? String(id.dropFirst("sha256:".count).prefix(12)) : "\(repo):\(tag)",
                handle: .dockerImage(id),
                note: "没有运行中容器在用的镜像 · \(image["CreatedSince"] as? String ?? "")",
                bytes: size(image, "UniqueSize")
            ))
        }

        // 匿名卷的名字是 64 位十六进制；有名字的卷不删，所以也不列。
        for volume in volumes {
            let name = volume["Name"] as? String ?? ""
            let anonymous = name.count == 64 && name.allSatisfy(\.isHexDigit)
            guard anonymous, volume["Links"] as? String == "0" else { continue }
            items.append(CleanupDetail(
                name: String(name.prefix(12)), handle: .dockerVolume(name),
                note: "没人挂载的匿名卷", bytes: size(volume, "Size")
            ))
        }
        return items
    }

    static func dockerOutcome(_ runs: [Shell.Result]) -> CleanupOutcome {
        let freed = runs.reduce(Int64(0)) { sum, r in
            sum + (parseLabeledSize(r.stdout, label: "Total reclaimed space:")
                ?? parseLabeledSize(r.stdout, label: "Total:") ?? 0)
        }
        let failed = runs.filter { !($0.answered && $0.succeeded) }
        guard let first = failed.first else { return CleanupOutcome(freed: freed) }
        return CleanupOutcome(freed: freed, error: "Docker 命令失败：\(first.diagnostic)")
    }

    /// 在输出里找 `label` 开头的行，解析其后的大小。
    static func parseLabeledSize(_ output: String, label: String) -> Int64? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(label) else { continue }
            let rest = trimmed.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            if let size = parseDockerSize(rest) { return size }
        }
        return nil
    }

    /// Docker 的大小写法："0B"、"63B"、"523.1MB"、"3.965GB"、"12.5kB"。十进制单位。
    static func parseDockerSize(_ text: String) -> Int64? {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard let unitStart = s.firstIndex(where: { $0.isLetter }),
              let value = Double(s[..<unitStart])
        else { return nil }
        let units: [String: Double] = [
            "B": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12,
            "KIB": 1024, "MIB": 1_048_576, "GIB": 1_073_741_824,
        ]
        guard let scale = units[s[unitStart...].uppercased()] else { return nil }
        return Int64(value * scale)
    }

    // MARK: - App

    static func isRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    static func appName(_ bundleID: String) -> String {
        bundleID == claudeDesktop ? "Claude 桌面版" : bundleID
    }
}
