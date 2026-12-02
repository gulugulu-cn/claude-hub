import Foundation
import HubProbe

/// 部署历史记在 GitHub 上：Hub 没有后端，几个人各自用客户端发布，记录得放在大家都能看到的地方。
///
/// - 版本里有什么：标签上的 Release（打标签时建一次）。
/// - 什么时候、谁、发到哪台、结果如何：Deployments，每次上线一条，按服务器分环境。
///
/// 只写服务器的名字当环境名，不写 IP 和路径：公开仓库谁都能看到这些记录。
/// 这里的失败一律不影响发布本身，调用方只记一条日志。
public enum GitHubDeployments {

    /// 一条部署记录，从 GitHub 读回来的样子。
    public struct Entry: Equatable, Sendable, Identifiable {
        public var id: Int
        /// 服务器名。
        public var environment: String
        /// 发的标签或提交。
        public var ref: String
        public var commit: String
        public var creator: String
        public var createdAt: Date?
        /// 最近一次状态：SUCCESS / FAILURE / ERROR / IN_PROGRESS / PENDING / INACTIVE …，还没写过状态是 nil。
        public var state: String?
        public var description: String
        public var statusAt: Date?

        public init(
            id: Int, environment: String, ref: String, commit: String, creator: String,
            createdAt: Date?, state: String?, description: String, statusAt: Date?
        ) {
            self.id = id
            self.environment = environment
            self.ref = ref
            self.commit = commit
            self.creator = creator
            self.createdAt = createdAt
            self.state = state
            self.description = description
            self.statusAt = statusAt
        }

        /// 上线成功过。之后又有成功的上线时，GitHub 会把它标成 INACTIVE（被替换下来），也算成功过。
        public var succeeded: Bool { state == "SUCCESS" || state == "INACTIVE" }
        /// 是不是 Hub 写的：别的工具（Vercel、Actions）也会往 Deployments 里记。
        public var fromHub: Bool { description.hasPrefix(GitHubDeployments.marker) }
        public var shortCommit: String { String(commit.prefix(7)) }
        /// 给人看的说明，去掉 Hub 的前缀。
        public var detail: String {
            fromHub ? String(description.dropFirst(GitHubDeployments.marker.count)) : description
        }
    }

    /// 写进 description 的前缀，认出哪些是 Hub 记的。
    static let marker = "Hub："

    /// 上线结论 → GitHub 的状态。
    public enum Outcome: String, Sendable {
        case inProgress = "in_progress"
        case success
        /// 没上成，线上没动或已回滚。
        case failure
        /// 回滚也失败、或改了线上却没有回滚步骤：要人去看。
        case error
    }

    /// 开始上线时建一条，返回 GitHub 的部署 id。
    ///
    /// `required_contexts` 给空：不然 CI 没全绿 GitHub 会拒绝记录（409），可人已经决定要发了。
    /// `auto_merge` 关掉：默认会尝试把默认分支合进 ref，Hub 只想记一笔。
    public static func start(
        repoSlug: String, ref: String, environment: String, description: String,
        gh: GitHubTool = .default
    ) -> Result<Int, ReleaseError> {
        guard ReleaseInput.isRepoSlug(repoSlug) else { return .failure(.invalidInput("仓库名不合法：\(repoSlug)")) }
        guard ReleaseInput.isSafeRefName(ref) else { return .failure(.invalidInput("版本名不合法：\(ref)")) }
        let body: [String: Any] = [
            "ref": ref,
            "environment": environment,
            "description": clip(marker + description),
            "auto_merge": false,
            "required_contexts": [String](),
            "production_environment": true,
        ]
        switch post("repos/\(repoSlug)/deployments", body: body, gh: gh) {
        case .failure(let error): return .failure(error)
        case .success(let object):
            guard let id = object["id"] as? Int else { return .failure(.commandFailed("GitHub 没返回部署 id")) }
            return .success(id)
        }
    }

    /// 写上线结论。成功时 GitHub 自动把同一环境之前的成功记录标成 INACTIVE。
    @discardableResult
    public static func finish(
        repoSlug: String, id: Int, outcome: Outcome, description: String,
        gh: GitHubTool = .default
    ) -> Result<Void, ReleaseError> {
        guard ReleaseInput.isRepoSlug(repoSlug), id > 0 else { return .failure(.invalidInput("部署记录不合法")) }
        let body: [String: Any] = ["state": outcome.rawValue, "description": clip(description)]
        return post("repos/\(repoSlug)/deployments/\(id)/statuses", body: body, gh: gh).map { _ in () }
    }

    /// 最近的部署记录，新的在前。一次 GraphQL 拿全，不用每条再查一次状态。
    public static func list(
        repoSlug: String, limit: Int = 30, gh: GitHubTool = .default
    ) -> Result<[Entry], ReleaseError> {
        guard ReleaseInput.isRepoSlug(repoSlug) else { return .failure(.invalidInput("仓库名不合法：\(repoSlug)")) }
        let parts = repoSlug.split(separator: "/")
        guard let result = gh.run([
            "api", "graphql",
            "-f", "query=\(listQuery)",
            "-F", "owner=\(parts[0])", "-F", "name=\(parts[1])", "-F", "limit=\(max(1, min(limit, 100)))",
        ], timeout: 30) else { return .failure(.commandFailed("没找到 gh。先在终端装：brew install gh")) }
        guard result.succeeded else { return .failure(releaseFailure("读不到部署记录", result)) }
        guard let entries = parseList(result.stdout) else { return .failure(.commandFailed("GitHub 返回的部署记录看不懂")) }
        return .success(entries)
    }

    static let listQuery = """
    query($owner: String!, $name: String!, $limit: Int!) {
      repository(owner: $owner, name: $name) {
        deployments(first: $limit, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes {
            databaseId environment commitOid createdAt description
            ref { name }
            creator { login }
            latestStatus { state description createdAt }
          }
        }
      }
    }
    """

    static func parseList(_ json: String) -> [Entry]? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let data = object["data"] as? [String: Any],
              let repository = data["repository"] as? [String: Any],
              let deployments = repository["deployments"] as? [String: Any],
              let nodes = deployments["nodes"] as? [[String: Any]] else { return nil }
        let stamp = ISO8601DateFormatter()
        return nodes.compactMap { node in
            guard let id = node["databaseId"] as? Int else { return nil }
            let commit = node["commitOid"] as? String ?? ""
            let status = node["latestStatus"] as? [String: Any]
            // 标签删了 ref 会是 null，退回用提交。
            let ref = (node["ref"] as? [String: Any])?["name"] as? String ?? String(commit.prefix(7))
            // 状态的说明比创建时的新：成功 / 失败的原因写在那里。
            let description = (status?["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? node["description"] as? String ?? ""
            return Entry(
                id: id,
                environment: node["environment"] as? String ?? "",
                ref: ref,
                commit: commit,
                creator: (node["creator"] as? [String: Any])?["login"] as? String ?? "",
                createdAt: (node["createdAt"] as? String).flatMap(stamp.date(from:)),
                state: status?["state"] as? String,
                description: description,
                statusAt: (status?["createdAt"] as? String).flatMap(stamp.date(from:))
            )
        }
    }

    /// 每台服务器最近一次上线成功的记录：线上现在跑的版本，别人发的也算。
    public static func liveByEnvironment(_ entries: [Entry]) -> [String: Entry] {
        var result: [String: Entry] = [:]
        for entry in entries where entry.succeeded {
            if let existing = result[entry.environment],
               (existing.createdAt ?? .distantPast) >= (entry.createdAt ?? .distantPast) { continue }
            result[entry.environment] = entry
        }
        return result
    }

    // MARK: - Release

    /// 给已经推上去的标签建 Release，说明写这个版本包含的 PR。已经有了就不动（别人手写的说明不覆盖）。
    @discardableResult
    public static func createRelease(
        repoSlug: String, tag: String, notes: String, gh: GitHubTool = .default
    ) -> Result<Bool, ReleaseError> {
        guard ReleaseInput.isRepoSlug(repoSlug) else { return .failure(.invalidInput("仓库名不合法：\(repoSlug)")) }
        guard ReleaseInput.isSafeRefName(tag) else { return .failure(.invalidInput("标签名不合法：\(tag)")) }
        guard let view = gh.run(["release", "view", tag, "--repo", repoSlug, "--json", "tagName"], timeout: 30) else {
            return .failure(.commandFailed("没找到 gh"))
        }
        if view.succeeded { return .success(false) }
        guard let file = temporaryFile(Data(notes.utf8)) else { return .failure(.commandFailed("写不了临时文件")) }
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard let result = gh.run([
            "release", "create", tag, "--repo", repoSlug, "--title", tag, "--notes-file", file, "--verify-tag",
        ], timeout: 60) else { return .failure(.commandFailed("没找到 gh")) }
        guard result.succeeded else { return .failure(releaseFailure("建 Release 失败", result)) }
        return .success(true)
    }

    // MARK: - 细节

    /// GitHub 的 description 最多 140 个字符。
    static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count <= 140 ? flat : String(flat.prefix(139)) + "…"
    }

    /// 带数组、布尔的请求体用 `--input` 传文件：`-f` 只会传字符串，空数组也表达不了。
    private static func post(_ path: String, body: [String: Any], gh: GitHubTool) -> Result<[String: Any], ReleaseError> {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let file = temporaryFile(data) else { return .failure(.commandFailed("写不了临时文件")) }
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard let result = gh.run(["api", "-X", "POST", path, "--input", file], timeout: 30) else {
            return .failure(.commandFailed("没找到 gh。先在终端装：brew install gh"))
        }
        guard result.succeeded else { return .failure(releaseFailure("写部署记录失败", result)) }
        let object = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]) ?? [:]
        return .success(object)
    }

    private static func temporaryFile(_ data: Data) -> String? {
        let path = NSTemporaryDirectory() + "hub-gh-\(UUID().uuidString).json"
        guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        return path
    }
}
