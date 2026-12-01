import Foundation
import HubProjects

/// server-maintenance、部署手册、上线。和加密库无关的部分都在这里。
extension PublisherStore {

    // MARK: - server-maintenance

    /// 用 projects.yaml 里登记的路径重新找一次。界面拿到项目列表后调。
    public func locateMaintenance(projects: [Project]) {
        let registered = projects.first { $0.name == "server-maintenance" }?.path
        let found = ServerMaintenance.locate(registeredPath: registered)
        if found?.root != maintenance?.root { maintenance = found }
        refreshSkills()
    }

    public func refreshSkills() {
        var directories = [NSHomeDirectory() + "/.claude/skills"]
        if let maintenance { directories.append(maintenance.skillsDirectory) }
        skillCatalog = SkillCatalog.discover(directories: directories)
    }

    public func refreshLastRuns() {
        guard let recordsDirectory else { return }
        lastRuns = PublishRunSummary.latestByProject(directory: recordsDirectory)
        lastDeployed = PublishRunSummary.lastDeployedByProject(directory: recordsDirectory)
    }

    /// 导入预览的一行。
    public struct MaintenanceImportCandidate: Identifiable, Sendable {
        public var server: ServerMaintenance.Server
        public var resolved: ServerMaintenance.Resolved?
        /// 已经导入过（同名或同地址）。
        public var existing: PublishServer?
        /// `~/.ssh/config` 里给它配的 key，已经在发布器里的话就是它。
        public var identity: SSHIdentity?
        /// 配了 key 但还没导入发布器：本机路径。
        public var missingKeyPath: String?
        public var id: String { server.alias }

        public var problem: String? {
            guard let resolved else { return "~/.ssh/config 里解析不出这个别名" }
            if resolved.usesJump { return "走跳板机，发布器暂不支持" }
            if resolved.user.isEmpty { return "没有配置登录用户" }
            return nil
        }
    }

    /// 读 servers.yaml，再用 `ssh -G` 解析每个别名。阻塞，界面从后台调。
    nonisolated public static func maintenanceCandidates(
        _ maintenance: ServerMaintenance, servers: [PublishServer], identities: [SSHIdentity]
    ) -> [MaintenanceImportCandidate] {
        let localKeys = LocalSSHKeys.discover()
        return maintenance.servers().map { server in
            let resolved = ServerMaintenance.resolve(alias: server.alias)
            let existing = servers.first { candidate in
                candidate.maintenanceAlias == server.alias || candidate.name == server.alias
                    || (resolved.map { candidate.host == $0.host && candidate.port == $0.port } ?? false)
            }
            var identity: SSHIdentity?
            var missing: String?
            for path in resolved?.identityFiles ?? [] {
                guard let local = localKeys.first(where: { ($0.path as NSString).resolvingSymlinksInPath == (path as NSString).resolvingSymlinksInPath }) else { continue }
                if let match = identities.first(where: { Self.samePublicKey($0.publicKey, local.publicKey) }) {
                    identity = match
                    break
                }
                missing = missing ?? local.path
            }
            return MaintenanceImportCandidate(
                server: server, resolved: resolved, existing: existing,
                identity: identity, missingKeyPath: identity == nil ? missing : nil
            )
        }
    }

    nonisolated static func samePublicKey(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.split(separator: " ").prefix(2) == b.split(separator: " ").prefix(2)
    }

    /// 导入勾选的。已经有的更新别名和 key，不动指纹（地址变了 `saveServer` 会自己作废指纹）。
    @discardableResult
    public func importMaintenanceServers(_ candidates: [MaintenanceImportCandidate]) -> Int {
        var count = 0
        for candidate in candidates where candidate.problem == nil {
            guard let resolved = candidate.resolved else { continue }
            var server = candidate.existing ?? PublishServer(name: candidate.server.alias)
            server.host = resolved.host
            server.port = resolved.port
            server.user = resolved.user
            server.maintenanceAlias = candidate.server.alias
            if candidate.existing == nil {
                server.role = candidate.server.isProduction ? .production : .staging
            }
            if let identity = candidate.identity { server.identityID = identity.id }
            if saveServer(server) { count += 1 }
        }
        return count
    }

    /// 以前部署过这个项目的地方，且那台服务器已经在发布器里。
    public func deploymentHints(projectName: String) -> [(hint: ServerMaintenance.ProjectHint, server: PublishServer?)] {
        guard let maintenance else { return [] }
        return maintenance.projectHints(project: projectName).map { hint in
            (hint, servers.first { $0.maintenanceAlias == hint.alias || $0.name == hint.alias })
        }
    }

    public func deploymentHistory(projectName: String) -> [ServerMaintenance.HistoryEntry] {
        maintenance?.history(project: projectName) ?? []
    }

    // MARK: - 部署手册

    /// 勾了但本机已经找不到的。
    public func missingSkills(forKey key: String) -> [String] {
        let names = Set(skillCatalog.map(\.name))
        return config(forKey: key).skills.filter { !names.contains($0) }
    }

    /// 发布开始时冻结：原文 + 指纹。
    func snapshotSkills(forKey key: String) -> [SkillCatalog.Snapshot] {
        let wanted = config(forKey: key).skills
        return wanted.compactMap { name in skillCatalog.first { $0.name == name }.flatMap(SkillCatalog.snapshot) }
    }

    func publishReferences(forKey key: String, projectName: String) -> (PublishSession.ServerMemory?, [ServerMaintenance.HistoryEntry]) {
        guard let maintenance else { return (nil, []) }
        let target = servers.first { $0.id == config(forKey: key).targetServerID }
        let alias = target?.maintenanceAlias
        let memory = alias.flatMap { a in maintenance.memoryText(alias: a).map { PublishSession.ServerMemory(alias: a, text: $0) } }
        return (memory, maintenance.history(project: projectName))
    }

    // MARK: - 上线

    /// 部署目标配没配齐。nil = 齐了。确认计划之前就要知道：确认之后一路跑到底，
    /// 打包完才发现上不了线，等于白等十分钟。
    public func targetProblem(forKey key: String) -> String? {
        let config = config(forKey: key)
        if let problem = targetServerProblemPublic(config) { return problem }
        if !config.remotePath.hasPrefix("/") { return "部署目录要填服务器上的绝对路径" }
        if deployTarget(forKey: key) == nil { return "加密库里读不到这台服务器的 SSH Key，到「服务器」页重新选一次" }
        return nil
    }

    /// 确认计划时不能继续的原因。nil = 可以确认。
    public func approveProblem(forKey key: String) -> String? {
        let session = session(forKey: key)
        guard session.stage == .awaitingApproval, let plan = session.plan else { return "还没有计划" }
        guard plan.canBuild else { return plan.blockers.isEmpty ? "计划里没有打包步骤" : "AI 认为现在发不了" }
        return plan.deploy.isEmpty ? nil : targetProblem(forKey: key)
    }

    /// 一键发布能不能点。nil = 能。
    public func publishProblem(forKey key: String, directoryExists: Bool = true) -> String? {
        // 钥匙串还没放行时 Key、服务器、配置都读不到，下面每条都会误报「没填」。
        if vaultState == .pending { return "等钥匙串授权，授权后自动读取配置" }
        return startProblem(forKey: key, directoryExists: directoryExists) ?? targetProblem(forKey: key)
    }

    /// 自检没过停下来之后，人看过了说继续。AI 说发不了的（blockers）不能继续。
    public func continueHeld(key: String) {
        let session = session(forKey: key)
        guard !session.holds.isEmpty, approveProblem(forKey: key) == nil else { return }
        session.approve(deployTo: deployTarget(forKey: key))
    }

    /// 人确认计划：打包成功后直接上线到配置的服务器。
    public func approve(key: String) {
        guard approveProblem(forKey: key) == nil else { return }
        let session = session(forKey: key)
        let target = session.plan?.deploy.isEmpty == false ? deployTarget(forKey: key) : nil
        session.approve(deployTo: target)
    }

    /// 打包完了还没上线（计划里本来没有部署步骤以外的情况）时手动上线的原因。nil = 可以。
    public func deployProblem(forKey key: String) -> String? {
        let session = session(forKey: key)
        guard session.canDeploy || session.canRedeploy else { return "先打包" }
        return targetProblem(forKey: key)
    }

    public func deployTarget(forKey key: String) -> DeployTarget? {
        let config = config(forKey: key)
        guard let server = servers.first(where: { $0.id == config.targetServerID }),
              let identityID = server.identityID,
              let identity = identities.first(where: { $0.id == identityID }),
              let secret = secret(forIdentity: identityID) else { return nil }
        return DeployTarget(
            server: server, identity: identity, secret: secret,
            remotePath: config.remotePath, healthCheckURL: config.healthCheckURL, maintenance: maintenance
        )
    }

    /// 上线，或拿同一份产物重新上线。用最新的配置：比如刚换了 SSH Key。
    public func deploy(key: String) {
        guard deployProblem(forKey: key) == nil, let target = deployTarget(forKey: key) else { return }
        session(forKey: key).deploy(to: target)
    }
}
