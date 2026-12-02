import CryptoKit
import Foundation
import HubProjects
import Observation

/// 发布页的状态：API Key、CLI 安装、连接测试、SSH key、服务器、项目的发布配置。
///
/// Key 只经过这里和沙盒子进程的环境，不写明文文件、不进 App 自身环境。
/// 所以也不复用 `SharedSecretStore`（故意写明文 .env）。
@Observable
@MainActor
public final class PublisherStore {

    public enum InstallState: Equatable, Sendable {
        case notInstalled
        case downloading(Double)
        case installed(version: String)
        case failed(String)
    }

    public enum TestState: Equatable, Sendable {
        case idle
        case running
        case finished(AgentConnectionTest.Outcome)
    }

    public private(set) var vaultState: VaultLoadState = .empty
    public private(set) var installStates: [AgentEngine: InstallState] = [:]
    public private(set) var testStates: [AgentEngine: TestState] = [:]
    /// 能不能写。`false` 时界面要禁用保存，文件打不开时写入会盖掉好数据。
    public private(set) var saveError: String?

    public private(set) var identities: [SSHIdentity] = []
    public private(set) var servers: [PublishServer] = []
    public private(set) var projectConfigs: [String: ProjectPublishConfig] = [:]
    /// 以前部署用的 server-maintenance 仓库。没有就是 nil，相关界面整块不显示。
    public internal(set) var maintenance: ServerMaintenance? = ServerMaintenance.locate()
    /// 本机的 skills，给项目勾选部署手册。
    public internal(set) var skillCatalog: [SkillCatalog.Skill] = []
    /// 磁盘上每个项目最近一次发布的结论。重启后车间靠它。
    public internal(set) var lastRuns: [String: PublishRunSummary] = [:]
    /// 每个项目最近一次上线成功的记录，发布页上「线上版本」用。
    public internal(set) var lastDeployed: [String: PublishRunSummary] = [:]
    public private(set) var hostKeyScans: [UUID: HostKeyScanState] = [:]
    public private(set) var connectionStates: [UUID: ConnectionState] = [:]
    /// 每台服务器上次体检成功的时间。发布页据此决定要不要自动再查一次。
    public private(set) var healthCheckedAt: [UUID: Date] = [:]
    /// 每个仓库一个发布会话，键同发布配置。
    public private(set) var sessions: [String: PublishSession] = [:]

    /// 全部落盘内容。里面有私钥，所以不进可观察状态，界面只看上面那几份公开的副本。
    @ObservationIgnored private var payload = Payload()
    @ObservationIgnored private let file: EncryptedFile<Payload>
    @ObservationIgnored private let runtime: AgentRuntime
    @ObservationIgnored private var installTasks: [AgentEngine: Task<Void, Never>] = [:]
    /// 发布记录写到哪。不落盘的 store（测试、演示）不写。
    @ObservationIgnored var recordsDirectory: String?

    public enum HostKeyScanState: Equatable, Sendable {
        case running
        case found(HostKeyPin)
        case failed(String)
    }

    public enum ConnectionState: Equatable, Sendable {
        case running
        case finished(SSHConnectionTest.Outcome)
    }

    public enum IdentityImportError: Error, Equatable, Sendable {
        case invalid(SSHKeyInspector.Failure)
        case duplicate(String)
        case saveFailed
    }

    /// 旧文件没有后面几个字段，缺字段不能算解析失败：
    /// `EncryptedFile` 解析失败会把整个文件改名，已存的 API Key 就读不到了。
    private struct Payload: Codable, Sendable {
        /// 键是 `AgentEngine.rawValue`。
        var apiKeys: [String: String] = [:]
        var identities: [SSHIdentity] = []
        /// 键是 `SSHIdentity.id`。
        var identitySecrets: [String: SSHIdentitySecret] = [:]
        var servers: [PublishServer] = []
        var projectConfigs: [String: ProjectPublishConfig] = [:]
        /// 通过了隔离测试的引擎 → 当时的 Key 和 CLI 版本的指纹。
        var verifiedEngines: [String: String] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            apiKeys = try container.decodeIfPresent([String: String].self, forKey: .apiKeys) ?? [:]
            identities = try container.decodeIfPresent([SSHIdentity].self, forKey: .identities) ?? []
            identitySecrets = try container.decodeIfPresent(
                [String: SSHIdentitySecret].self, forKey: .identitySecrets
            ) ?? [:]
            servers = try container.decodeIfPresent([PublishServer].self, forKey: .servers) ?? []
            projectConfigs = try container.decodeIfPresent(
                [String: ProjectPublishConfig].self, forKey: .projectConfigs
            ) ?? [:]
            verifiedEngines = try container.decodeIfPresent(
                [String: String].self, forKey: .verifiedEngines
            ) ?? [:]
        }
    }

    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/claude-hub/publisher.dat")
    }

    /// - Parameter url: nil = 不落盘（测试和演示模式）。
    public init(
        url: URL? = PublisherStore.defaultURL,
        keys keySource: VaultKeySource = .keychain,
        runtime: AgentRuntime = AgentRuntime(),
        loadInBackground: Bool = false
    ) {
        self.file = EncryptedFile<Payload>(url: url, context: "publisher.v1", keys: keySource)
        self.runtime = runtime
        recordsDirectory = url.map { $0.deletingLastPathComponent().path + "/publisher/runs" }
        // 同 `SharedSecretStore`：app 启动走后台，等钥匙串授权时不卡住整个 Hub；测试走同步。
        if loadInBackground {
            vaultState = .pending
            Task { [weak self] in
                guard let self else { return }
                if let loaded = await self.file.loadInBackground() { self.apply(loaded) }
                self.vaultState = self.file.state
                // 等授权时点过保存会留下「保存失败」；现在能写了，那条提示已经不对。
                if self.vaultState.canWrite { self.saveError = nil }
                self.keyVersion += 1
            }
        } else {
            if let loaded = file.load() { apply(loaded) }
            vaultState = file.state
        }
        runtime.removeStaleStaging()
        SSHWorkspace.removeStale()
        Self.removeStaleRuns()
        refreshInstallStates()
        if url != nil {
            refreshSkills()
            refreshLastRuns()
        }
    }

    // MARK: - API Key

    public func hasKey(for engine: AgentEngine) -> Bool {
        _ = keyVersion
        return payload.apiKeys[engine.rawValue] != nil
    }

    /// 界面上显示的尾号。
    public func keyHint(for engine: AgentEngine) -> String? {
        _ = keyVersion
        guard let key = payload.apiKeys[engine.rawValue] else { return nil }
        return key.count > 8 ? "…" + key.suffix(4) : "已保存"
    }

    /// 触发界面刷新。Key 本身不进可观察状态，免得被调试工具或日志连带打出来。
    private var keyVersion = 0

    /// 保存。首尾空白去掉：从网页复制 Key 经常带换行，带着发出去就是 401，
    /// 而用户看到的是「Key 不对」，很难想到是多了个换行。
    @discardableResult
    public func setKey(_ value: String, for engine: AgentEngine) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var updated = payload
        updated.apiKeys[engine.rawValue] = trimmed
        updated.verifiedEngines[engine.rawValue] = nil
        return commit(updated, resetting: engine)
    }

    @discardableResult
    public func removeKey(for engine: AgentEngine) -> Bool {
        var updated = payload
        updated.apiKeys[engine.rawValue] = nil
        updated.verifiedEngines[engine.rawValue] = nil
        return commit(updated, resetting: engine)
    }

    private func commit(_ updated: Payload, resetting engine: AgentEngine) -> Bool {
        guard commit(updated) else { return false }
        // 上次的测试结果说的是旧 Key。
        testStates[engine] = .idle
        return true
    }

    private func commit(_ updated: Payload) -> Bool {
        let saved = file.save(updated)
        vaultState = file.state
        guard saved else {
            saveError = file.state == .pending
                ? "还在等钥匙串授权，这次改动没保存。授权后再改一次。"
                : "保存失败，原有数据没有改动"
            return false
        }
        apply(updated)
        saveError = nil
        keyVersion += 1
        return true
    }

    private func apply(_ loaded: Payload) {
        payload = loaded
        identities = loaded.identities
        servers = loaded.servers
        projectConfigs = loaded.projectConfigs
    }

    // MARK: - SSH key

    /// 导入一把 key。内容复制进加密库，原文件不动。
    public func importIdentity(
        name: String,
        privateKey: String,
        passphrase: String?
    ) async -> Result<SSHIdentity, IdentityImportError> {
        let inspected = await Task.detached {
            SSHKeyInspector.inspect(privateKey: privateKey, passphrase: passphrase)
        }.value
        switch inspected {
        case .failure(let failure):
            return .failure(.invalid(failure))
        case .success(let key):
            if let existing = payload.identities.first(where: { $0.fingerprint == key.fingerprint }) {
                return .failure(.duplicate(existing.name))
            }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let identity = SSHIdentity(
                name: trimmedName.isEmpty ? key.keyType : trimmedName,
                publicKey: key.publicKey,
                fingerprint: key.fingerprint,
                keyType: key.keyType
            )
            var updated = payload
            updated.identities.append(identity)
            let usablePassphrase = (passphrase ?? "").isEmpty ? nil : passphrase
            updated.identitySecrets[identity.id.uuidString] = SSHIdentitySecret(
                privateKey: key.privateKey, passphrase: usablePassphrase
            )
            return commit(updated) ? .success(identity) : .failure(.saveFailed)
        }
    }

    /// 用这把 key 的服务器。还有服务器在用时界面不让删。
    public func servers(using identity: SSHIdentity) -> [PublishServer] {
        servers.filter { $0.identityID == identity.id }
    }

    @discardableResult
    public func removeIdentity(_ identity: SSHIdentity) -> Bool {
        guard servers(using: identity).isEmpty else { return false }
        var updated = payload
        updated.identities.removeAll { $0.id == identity.id }
        updated.identitySecrets[identity.id.uuidString] = nil
        return commit(updated)
    }

    // MARK: - 服务器

    /// 保存。**地址或端口变了，旧指纹就作废**：它说的是另一台机器。
    @discardableResult
    public func saveServer(_ server: PublishServer) -> Bool {
        guard server.validationError == nil else { return false }
        var saved = server
        var updated = payload
        if let index = updated.servers.firstIndex(where: { $0.id == server.id }) {
            let old = updated.servers[index]
            let addressChanged = old.host != server.host || old.port != server.port
            saved.hostKey = addressChanged ? nil : old.hostKey
            updated.servers[index] = saved
            guard commit(updated) else { return false }
            if addressChanged { hostKeyScans[server.id] = nil }
        } else {
            saved.hostKey = nil
            updated.servers.append(saved)
            guard commit(updated) else { return false }
        }
        connectionStates[server.id] = nil
        return true
    }

    @discardableResult
    public func removeServer(id: UUID) -> Bool {
        var updated = payload
        updated.servers.removeAll { $0.id == id }
        for (key, var config) in updated.projectConfigs {
            if config.buildServerID == id { config.buildServerID = nil }
            if config.targetServerID == id { config.targetServerID = nil }
            updated.projectConfigs[key] = config
        }
        guard commit(updated) else { return false }
        hostKeyScans[id] = nil
        connectionStates[id] = nil
        return true
    }

    public func scanHostKey(serverID: UUID) {
        guard let server = servers.first(where: { $0.id == serverID }),
              hostKeyScans[serverID] != .running else { return }
        hostKeyScans[serverID] = .running
        Task { [weak self] in
            let result = await Task.detached { HostKeyScanner.scan(server) }.value
            guard let self else { return }
            // 扫描期间改了地址，这份结果说的是旧机器，不能拿来固定。
            guard let current = self.servers.first(where: { $0.id == serverID }),
                  current.host == server.host, current.port == server.port else {
                self.hostKeyScans[serverID] = nil
                return
            }
            switch result {
            case .success(let pin):
                self.hostKeyScans[serverID] = .found(pin)
            case .failure(.noKeys):
                self.hostKeyScans[serverID] = .failed("没有取到指纹。检查地址、端口，以及本机能不能访问这台服务器。")
            case .failure(.invalidServer(let reason)), .failure(.failed(let reason)):
                self.hostKeyScans[serverID] = .failed(reason)
            }
        }
    }

    /// 人核对过之后才走到这里。扫描本身不等于信任。
    @discardableResult
    public func trustScannedHostKey(serverID: UUID) -> Bool {
        guard case .found(let pin) = hostKeyScans[serverID],
              let index = payload.servers.firstIndex(where: { $0.id == serverID }) else { return false }
        var updated = payload
        updated.servers[index].hostKey = pin
        guard commit(updated) else { return false }
        hostKeyScans[serverID] = nil
        connectionStates[serverID] = nil
        return true
    }

    /// 上次体检的结果。没测过或没连上时为 nil。
    public func health(serverID: UUID) -> ServerHealth? {
        guard case .finished(.connected(let info)) = connectionStates[serverID] else { return nil }
        return ServerHealth.parse(info)
    }

    #if DEBUG
    func setConnectionStateForTesting(_ state: ConnectionState?, serverID: UUID) {
        connectionStates[serverID] = state
    }

    func setHostKeyForTesting(_ pin: HostKeyPin, serverID: UUID) {
        hostKeyScans[serverID] = .found(pin)
        trustScannedHostKey(serverID: serverID)
    }
    #endif

    public func canTestConnection(serverID: UUID) -> Bool {
        guard let server = servers.first(where: { $0.id == serverID }),
              server.hostKey != nil,
              let identityID = server.identityID,
              payload.identitySecrets[identityID.uuidString] != nil else { return false }
        return connectionStates[serverID] != .running
    }

    public func testConnection(serverID: UUID) {
        guard canTestConnection(serverID: serverID),
              let server = servers.first(where: { $0.id == serverID }),
              let identityID = server.identityID,
              let identity = identities.first(where: { $0.id == identityID }),
              let secret = payload.identitySecrets[identityID.uuidString] else { return }
        connectionStates[serverID] = .running
        Task { [weak self] in
            let outcome = await Task.detached {
                SSHConnectionTest.run(server: server, identity: identity, secret: secret)
            }.value
            self?.connectionStates[serverID] = .finished(outcome)
            if case .connected = outcome { self?.healthCheckedAt[serverID] = Date() }
        }
    }

    // MARK: - 项目的发布配置

    public func config(forKey key: String) -> ProjectPublishConfig {
        projectConfigs[key] ?? ProjectPublishConfig()
    }

    @discardableResult
    public func setConfig(_ config: ProjectPublishConfig, forKey key: String) -> Bool {
        var updated = payload
        updated.projectConfigs[key] = config
        return commit(updated)
    }

    public func config(for project: Project) -> ProjectPublishConfig {
        config(forKey: ProjectKey.key(for: project))
    }

    @discardableResult
    public func setConfig(_ config: ProjectPublishConfig, for project: Project) -> Bool {
        setConfig(config, forKey: ProjectKey.key(for: project))
    }

    /// 能当构建机的服务器。**生产机不行**：构建会跑项目里不可信的脚本。
    public var buildServers: [PublishServer] {
        servers.filter { $0.role != .production }
    }

    public func readiness(for project: Project, directoryExists: Bool) -> [ReadinessItem] {
        readiness(forKey: ProjectKey.key(for: project), directoryExists: directoryExists)
    }

    /// 发布前要满足的条件，每一项都说清楚下一步。
    public func readiness(forKey key: String, directoryExists: Bool) -> [ReadinessItem] {
        let config = config(forKey: key)
        var items = [ReadinessItem(
            title: "项目目录",
            problem: directoryExists ? nil : "目录不存在",
            requiredForBuild: true
        )]

        let engineName = config.engine == .claude ? "Claude Code" : "Codex"
        var engineProblem: String?
        if !hasKey(for: config.engine) {
            engineProblem = "到「AI 引擎」页填写 \(engineName) 的 API Key"
        } else if case .installed = installState(for: config.engine) {
            if !isVerified(config.engine) {
                engineProblem = "到「AI 引擎」页点「测试连接」，通过后才能用"
            }
        } else {
            engineProblem = "到「AI 引擎」页下载 \(engineName) CLI"
        }
        items.append(ReadinessItem(
            title: "AI 引擎：\(engineName)", problem: engineProblem, requiredForBuild: true
        ))

        if config.buildMode == .remote {
            items.append(ReadinessItem(
                title: "构建机", problem: buildServerProblem(config), requiredForBuild: true
            ))
        }
        items.append(ReadinessItem(title: "部署服务器", problem: targetServerProblem(config)))
        items.append(ReadinessItem(
            title: "部署目录",
            problem: config.remotePath.hasPrefix("/") ? nil : "填写服务器上的绝对路径，例如 /srv/app"
        ))
        let missing = missingSkills(forKey: key)
        if !missing.isEmpty {
            items.append(ReadinessItem(title: "部署手册", problem: "本机找不到 \(missing.joined(separator: "、"))，这次计划不会带上它们"))
        }
        return items
    }

    private func buildServerProblem(_ config: ProjectPublishConfig) -> String? {
        guard let server = servers.first(where: { $0.id == config.buildServerID }) else {
            return "选择一台构建机"
        }
        // 选的时候不是生产机，之后可能改了角色，所以这里还要再查。
        if server.role == .production { return "「\(server.name)」是生产机，不能当构建机" }
        return connectionProblem(server)
    }

    func targetServerProblemPublic(_ config: ProjectPublishConfig) -> String? { targetServerProblem(config) }

    func secret(forIdentity id: UUID) -> SSHIdentitySecret? { payload.identitySecrets[id.uuidString] }

    private func targetServerProblem(_ config: ProjectPublishConfig) -> String? {
        guard let server = servers.first(where: { $0.id == config.targetServerID }) else {
            return "选择要部署到的服务器"
        }
        return connectionProblem(server)
    }

    private func connectionProblem(_ server: PublishServer) -> String? {
        if server.identityID == nil { return "「\(server.name)」还没有选 SSH Key" }
        if server.hostKey == nil { return "「\(server.name)」还没有固定指纹" }
        return nil
    }

    // MARK: - CLI 安装

    public func installState(for engine: AgentEngine) -> InstallState {
        installStates[engine] ?? .notInstalled
    }

    public func refreshInstallStates() {
        for engine in AgentEngine.allCases {
            if case .downloading = installStates[engine] { continue }
            guard let pin = PinnedCLI.current(for: engine) else { continue }
            installStates[engine] = runtime.installedBinary(for: pin) == nil
                ? .notInstalled
                : .installed(version: pin.version)
        }
    }

    public func install(_ engine: AgentEngine) {
        guard let pin = PinnedCLI.current(for: engine) else {
            installStates[engine] = .failed(AgentRuntimeError.noPin(engine).description)
            return
        }
        installStates[engine] = .downloading(0)
        let runtime = self.runtime
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.updateProgress(fraction, for: engine) }
        }
        installTasks[engine] = Task { [weak self] in
            do {
                try await runtime.install(pin, onProgress: report)
                self?.installStates[engine] = .installed(version: pin.version)
            } catch is CancellationError {
                self?.installStates[engine] = .notInstalled
            } catch {
                self?.installStates[engine] = .failed("\(error)")
            }
            self?.installTasks[engine] = nil
        }
    }

    public func cancelInstall(_ engine: AgentEngine) {
        installTasks[engine]?.cancel()
    }

    private func updateProgress(_ fraction: Double, for engine: AgentEngine) {
        // 进度回调是异步投递的，可能晚于「已完成」到达，不能把状态改回去。
        guard case .downloading = installStates[engine] else { return }
        installStates[engine] = .downloading(fraction)
    }

    // MARK: - 连接测试

    public func testState(for engine: AgentEngine) -> TestState {
        testStates[engine] ?? .idle
    }

    public func canTest(_ engine: AgentEngine) -> Bool {
        guard hasKey(for: engine), testState(for: engine) != .running else { return false }
        if case .installed = installState(for: engine) { return true }
        return false
    }

    /// 发一次真实模型请求。阻塞操作放后台，界面不能跟着卡住。
    public func test(_ engine: AgentEngine) {
        guard canTest(engine),
              let pin = PinnedCLI.current(for: engine),
              let binary = runtime.installedBinary(for: pin),
              let key = payload.apiKeys[engine.rawValue] else { return }
        testStates[engine] = .running
        let directory = runtime.directory(for: pin)
        Task { [weak self] in
            let outcome = await Task.detached {
                AgentConnectionTest.run(
                    engine: engine, binary: binary, apiKey: key, runtimeDirectory: directory
                )
            }.value
            self?.testStates[engine] = .finished(outcome)
            if outcome == .passed { self?.recordVerified(engine) }
        }
    }

    // MARK: - 隔离验证

    /// 这个引擎用现在这把 Key、这个 CLI 版本通过过「测试连接」吗。
    ///
    /// 测试验证的是「AI 的 shell 读不到 Key」。没验证过就让它跑不可信的构建脚本，
    /// 等于把 Key 交给仓库里的任何一个 postinstall。
    public func isVerified(_ engine: AgentEngine) -> Bool {
        _ = keyVersion
        guard let stamp = verificationStamp(for: engine) else { return false }
        return payload.verifiedEngines[engine.rawValue] == stamp
    }

    private func verificationStamp(for engine: AgentEngine) -> String? {
        guard let key = payload.apiKeys[engine.rawValue],
              let pin = PinnedCLI.current(for: engine) else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(pin.version):\(digest)"
    }

    private func recordVerified(_ engine: AgentEngine) {
        guard let stamp = verificationStamp(for: engine) else { return }
        var updated = payload
        updated.verifiedEngines[engine.rawValue] = stamp
        _ = commit(updated)
    }

    #if DEBUG
    func markVerifiedForTesting(_ engine: AgentEngine) { recordVerified(engine) }
    #endif

    // MARK: - 发布

    /// Claude 用的模型。打包要读懂陌生项目、处理构建报错，用能力最强的。
    static let claudeModel = "claude-opus-5-5"

    public func session(forKey key: String) -> PublishSession {
        if let existing = sessions[key] { return existing }
        let created = PublishSession()
        sessions[key] = created
        return created
    }

    /// 能不能开始。原因说给人看。
    public func startProblem(forKey key: String, directoryExists: Bool) -> String? {
        let config = config(forKey: key)
        if config.buildMode == .remote { return "远程打包还没接上，先用本地打包。" }
        let blocking = readiness(forKey: key, directoryExists: directoryExists)
            .first { $0.requiredForBuild && !$0.passed }
        return blocking.map { "\($0.title)：\($0.problem ?? "")" }
    }

    /// 开始一次发布：导出 `snapshot` 那个提交，让 AI 出计划。
    public func startPublish(
        key: String,
        projectName: String,
        sourcePath: String,
        snapshot: CheckoutSnapshot,
        release: PublishSession.ReleaseSteps? = nil,
        oneClick: Bool = false
    ) {
        let config = config(forKey: key)
        // 一键发布：计划出来不等人，所以目标现在就得齐。
        let autoTarget = oneClick ? deployTarget(forKey: key) : nil
        if oneClick, autoTarget == nil || targetProblem(forKey: key) != nil { return }
        guard startProblem(forKey: key, directoryExists: true) == nil,
              let pin = PinnedCLI.current(for: config.engine),
              let binary = runtime.installedBinary(for: pin),
              let apiKey = payload.apiKeys[config.engine.rawValue] else { return }
        let target = servers.first { $0.id == config.targetServerID }
        let references = publishReferences(forKey: key, projectName: projectName)
        session(forKey: key).start(PublishSession.Request(
            projectName: projectName,
            sourcePath: sourcePath,
            snapshot: snapshot,
            config: config,
            targetDescription: target.map {
                "\($0.name)（\($0.role.label)），\($0.user)@\($0.host)，端口 \($0.port)"
            } ?? "还没选",
            engine: config.engine,
            binary: binary,
            runtimeDirectory: runtime.directory(for: pin),
            apiKey: apiKey,
            model: config.engine == .claude ? Self.claudeModel : nil,
            recordsDirectory: recordsDirectory,
            skills: snapshotSkills(forKey: key),
            serverMemory: references.0,
            history: references.1,
            release: release,
            autoDeployTo: autoTarget,
            // 部署历史记到 GitHub。origin 不是 github.com 的就只记本机。
            repoSlug: release.flatMap { $0.repoSlug.isEmpty ? nil : $0.repoSlug } ?? GitHubCLI.repoSlug(repository: sourcePath)
        ))
    }

    /// 演示数据，截图用。只该用在不落盘的 store 上。
    public func seedDemo(
        servers: [PublishServer],
        health: [UUID: String],
        configs: [String: ProjectPublishConfig],
        sessions: [String: PublishSession]
    ) {
        var updated = payload
        updated.servers = servers
        updated.projectConfigs = configs
        _ = commit(updated)
        for (id, info) in health {
            connectionStates[id] = .finished(.connected(info))
            healthCheckedAt[id] = Date()
        }
        self.sessions = sessions
    }

    /// 上次留下的运行目录（源码副本、依赖、产物），一天前的清掉。
    /// 只在启动时调。不清更近的：可能是另一个实例或测试正在用。
    nonisolated static func removeStaleRuns(
        base: String = NSHomeDirectory() + "/.vibe-foreman/p",
        olderThan age: TimeInterval = 24 * 3600
    ) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: base)) ?? [] {
            let path = base + "/" + name
            guard let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > age else { continue }
            ProcessSweeper.sweep(under: path)
            try? manager.removeItem(atPath: path)
        }
    }
}
