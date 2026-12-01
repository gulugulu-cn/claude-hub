# Vibe Foreman 增加「发布器」+ 本机 Codex 支持

## Context

团队现在靠「和 Claude 对话 + 本机 Skill」发布，依赖个人登录态和个人 SSH 配置，换人换机器就不可复现。目标是在代码管理器 Vibe Foreman（`~/Documents/code/claude-hub`，Swift 原生 Mac 应用）里增加发布器：**选项目 → 选本地或远程打包 → AI 出计划 → 人确认 → AI 在沙盒里打包并 SSH 部署**。

沙盒 AI 必须与宿主机隔离：只用 API Key，不读个人 Claude/Codex 配置、钥匙串、`~/.ssh`；SSH key 由用户显式导入。原有本机 Claude 功能全部保留，并新增本机 Codex 的启动和会话可见。

### 已确认的决定（用户）
| 问题 | 决定 |
|---|---|
| 目标项目 | `claude-hub`（Vibe Foreman），在新 worktree 开发 |
| 执行模式 | AI 先出计划，人确认后 AI 在沙盒里执行；生产和危险操作再确认；命令留痕 |
| 沙盒强度 | Seatbelt 系统级沙盒 + 独立 HOME，CLI 用 App 自管的固定版本 + API Key |
| Codex 升级 | 一键启动 + 会话可见可跳转，状态判断不准时标「未知」 |
| 范围 | 只做单机 App；飞书、Web、审批流、Runner、Webhook 都不做，沿用 deploy.yaml 和已有部署经验 |

### 与早先平台规划的差异
「AI 不碰 shell、类型化 Action 引擎、控制中心」本期不采用。保留：不在生产机编译、原子切换、留 `.bak`、健康检查、失败回滚、命令留痕。

### 现状关键事实
- `claude-hub` 里 Codex 只出现在文档中，没有任何代码，这部分是新增。
- 仓库公开（MIT，`gulugulu-cn/vibe-foreman`），README 承诺「不读代码、无额外联网、只写四个位置、订阅认证」，发布器会改变这些承诺。
- 调研过的既有内部项目都保留宿主 HOME、继承环境，没有可照抄的隔离方案，只借鉴 CLI 固定版本校验和 Codex 配置项。

## 总体架构

**两个世界严格分开**：

| | 本机模式（现有 + Codex） | 发布器沙盒（新增） |
|---|---|---|
| CLI | 宿主机安装的 claude/codex | App 下载管理的固定版本，不回退宿主 CLI |
| 认证 | 用户个人登录态 | 仅 API Key，存 App 加密库 |
| 配置 | `~/.claude`、`~/.codex` | 每阶段全新 HOME |
| 运行位置 | 用户终端（tmux/iTerm） | App 子进程 + Seatbelt |
| 被 Foreman 监控 | 是 | 否，由发布页面展示 |

**代码落点**：新增库 target `HubPublisher`（依赖 HubCore、HubProbe、HubProjects），`HubUI` 依赖它，`hubctl` 不依赖。页面 `HubUI/PublisherPane.swift` 放主窗口（`MainWindow.swift` 的 `DashboardSection`），刘海只提示进度和待确认。功能默认关闭，在设置中开启（沿用 `VerifierSettings` 的立场）。

## 模块设计

### 1. 运行时 `AgentRuntime`
- 首次使用时下载固定版本 CLI 到 `~/.vibe-foreman/runtime/<engine>/<version>/`。不打进 dmg（体积和再分发问题，我的判断）。
- 代码里写死版本和 **`darwin-<arch>` 平台包的完整性哈希**（顶层 npm 包只有元数据，校验它覆盖不到二进制；运行时从 registry 取哈希也不算固定）。再校验架构和 `--version`。

### 2. 加密库 `PublisherVault`
- 基于 `EncryptedFile<Payload>`（`HubProjects/EncryptedFile.swift`，`@MainActor`）新建 `publisher.dat`，存 API Key、SSH 私钥及口令、服务器清单（含固定的 host key）、项目发布配置。库处于 `.locked` 时阻止运行。
- **不复用** `SharedSecretStore`（明文 `.env`）和 `CredentialStore`（仅供人用）。路径加入 `HubIPC/SensitivePaths.swift` 及其一致性测试。
- SSH key 导入：文件选择或粘贴，复制进库，原文件不动；带口令的 key 把口令也存进库，加载时经 askpass 提供，不产生明文临时文件。
- 服务器导入：`ssh-keyscan` 取指纹，用户确认后固定；标记角色（构建机 / 测试 / 生产）。

### 3. 沙盒 `SandboxRun`

**目录**（根路径要短且无空格：实测 `Application Support` 下的路径超过 Unix 套接字长度上限，且空格会破坏 `PATH`/Makefile）。`~/.vibe-foreman/p/<8hex>/`：

| 目录 | 沙盒权限 | 内容 |
|---|---|---|
| `control/` | 只读 | `ssh`/`scp` 包装、`ssh_config`、`known_hosts`、CLI 配置 |
| `home/`、`tmp/` | 读写，**每阶段重建** | 独立 HOME 和临时目录 |
| `workspace/` | 打包阶段读写，其余只读 | 导出的源码 |
| `out/` | 打包阶段读写 | 产物，结束时 App 计算哈希并复制到 `input/` |
| `input/` | 只读 | 部署阶段使用的已校验产物 |

日志由 App 从输出流写到沙盒外（`Application Support/claude-hub/publisher/logs/<id>`），沙盒内改不到。

**Seatbelt 规则**：
- 基线 `(deny default)(import "system.sb")`，**不能用 allow-default 加禁读**。已实测后者挡不住 Unix 套接字：tmux（`new-window` 可在沙盒外执行命令）、`docker.sock`、`hub.sock`、宿主 ssh-agent、LaunchServices 都能连通。
- 放行：出站 TCP、`mDNSResponder`、本阶段控制和 agent 套接字（按字面路径）、`/dev/null`/`tty`/`dtracehelper`、`sysctl-read`、祖先目录的元数据读取（否则 node `realpathSync` 报 EPERM）、Darwin T/C 目录（`xcrun`、`swift` 不看 `TMPDIR`）、运行时目录和项目声明的工具链只读路径。
- mach 服务放行 `dnssd`、`opendirectoryd.libinfo`、`trustd`、`trustd.agent`、`SecurityServer`、`SystemConfiguration`。**不能禁 `SecurityServer`/`trustd.agent`，否则 Codex TLS 失败**；禁 `securityd.xpc`，钥匙串靠文件规则挡住，并用金丝雀条目测试。
- 屏蔽本机回环 TCP（待实测）。

**进程**：新写 `StreamingProcess`（流式输出、进程组终止、可取消、空环境起步），不用 `Shell.run`（阻塞缓冲、占探针槽位、环境只能合并、只杀直接子进程）。每阶段结束扫描进程表，清理 cwd/argv 落在运行目录内的残留（防 `setsid` 逃出进程组）。

**环境**：白名单，只传 `HOME`、`PATH`、`TMPDIR`、`LANG`、`GIT_SSH_COMMAND`、`GIT_CONFIG_NOSYSTEM=1`、`CLAUDE_CONFIG_DIR`/`CODEX_HOME`、API Key。Git 显式设 `credential.helper=`（Xcode 的 gitconfig 带 `osxkeychain`）。绝不设置进程全局变量，否则现有 5 个 `claude -p` 调用方会改走 API 计费。

**源码**：App 用 `git archive <commit>` 导出到 `workspace`，带 `GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`，需要时再 `git init --template=`。**不用 `git clone`**：本地克隆会硬链接 `.git/objects`（可能污染原仓库），还会把全部历史（含旧 `.env`）暴露给 AI。

**CLI 调用**：
- Claude：`--bare --setting-sources '' --tools … --print --output-format stream-json --no-session-persistence --strict-mcp-config`。`--allowed-tools` 只授权不限制，要用 `--tools`。计划阶段用 `--restricted --tools Read,Grep,Glob`。`CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`、`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` 需实测。
- Codex：私有 `CODEX_HOME` + 只读 `config.toml`（`project_root_markers=[]`、关闭历史/分析/更新检查、`shell_environment_policy.inherit="none"`），`exec --json --ephemeral`，stdin 关闭，内层 `-s danger-full-access`（已实测嵌套 Seatbelt 会失败）。因此计划阶段的只读完全靠 Seatbelt。`CODEX_API_KEY` 和 `env_key` 提供商 M1 实测后二选一，不写 `auth.json`。

### 4. SSH 接入
用户说「key 导入复制进去，让 AI 连接」。**我的调整：AI 能用 key 但读不到 key**。

- 每阶段 App 启动私有 `ssh-agent -D -a <随机短路径>`（`-D` 防止脱离进程管理），向其灌入 key（`ssh-add -` 待 M4 实测，备选 FIFO）。
- **硬限制放在 agent 上**：`ssh-add -h <host> -H <known_hosts>` 把 key 绑定到授权主机。agent 在沙盒外，即使 AI 直接调 `/usr/bin/ssh` 也绕不过。生产 key 再加 `-c`：每次签名经 askpass 问 App；能关联到已批准 `hubssh` 请求的自动放行，关联不上的弹确认。M4 先做原型，走不通则如实列入限制。
- OpenSSH 不看 `$HOME`（已实测），所以需要包装：新 helper `hubssh` 放 `control/` 并置于 `PATH` 最前，强制 `-F control/ssh_config`（`StrictHostKeyChecking yes`、指定 `UserKnownHostsFile`、`IdentityAgent`），**参数用白名单**。`scp` 走 `-S`（系统 scp 写死了 `/usr/bin/ssh`）。首版不包装 rsync（系统 rsync 是 openrsync），`git` 走 `GIT_SSH_COMMAND`。
- 确认走每次运行独立的套接字，不用 `hub.sock`，超时即拒绝（`hubctl` 是放行，不能复用这条路径）。
- `hubssh` 要加入 `Package.swift`、`build-swift-app.sh`、`release.sh`（含 universal 循环），放 `Contents/Helpers/` 并单独签名。

**确认规则**：
- **生产**：远程命令不是已批准计划中的原样步骤，就逐条确认。`bash /tmp/deploy.sh` 这类命令因此自然被拦下。
- **非生产**：用 `HubPublisher` 自己的危险命令表判断（`compose down -v`、`systemctl stop`、`shutdown`、`find -delete`、`iptables`、`crontab -r`、`rm -rf` 等）。
- `RiskClassifier` 只用于显示标签，不当关卡：实测它把上面这些大多判成 `normal`。它还有个现成 bug（文本已转小写，模式却要 `-D`，`git branch -D` 永不匹配），属相关修复，顺手修掉。

### 5. 发布流程 `PublishPipeline`
每阶段一个独立 CLI 进程，全新 HOME 和 tmp，随机 agent 套接字。

| 阶段 | 做什么 | SSH 权限 | 人工关卡 |
|---|---|---|---|
| 勘察 | App 跑固定探针（`uname`、磁盘、内存、容器状态），AI 不参与 | App 自身 | 无 |
| 计划 | AI 读 workspace、deploy.yaml、探针结果，输出结构化计划（schema 校验） | 无，只读 | **确认计划** |
| 打包 | 本地：在 workspace 构建。远程：`tar` 推送到构建机构建，产物拉回 | 本地无；远程仅构建机 | 无 |
| 部署 | 备份 → 传 `input/` 产物 → 原子切换 → 健康检查，失败回滚；workspace 只读 | 仅目标机 | 生产逐条确认 |
| 记录 | App 写计划、命令、日志、结果 | 无 | 无 |

- App 拒绝把生产主机选作构建机。
- 通用铁律写进公开仓库的系统提示；项目专有内容（deploy.yaml、域名、路径）只存加密库，不进 tracked 文件和 demo 数据。
- deploy.yaml 是可选的自由文本，交给 AI，App 不解析。**不要写进 `projects.yaml`**（解析器会被嵌套 `path:` 覆盖项目路径）。

### 6. 发布页面 `PublisherPane`
选项目（复用 `ProjectStore`、`ProjectOrdering`、`GitChip`，身份用 `ProjectKey.key(for:)`，目录缺失时拒绝）→ 选引擎、本地或远程、目标 → 计划审阅 → 实时日志 → 确认卡片 → 历史（运行目录列表）。设置里管理 API Key、SSH key、服务器和 CLI 状态。以 `SecretsPane.swift`、`CloneProjectSheet.swift` 为模板。

### 7. 本机 Codex
走本机世界，使用用户自己的 codex 和登录态。
- **启动**：`TerminalDispatch.swift` 的 `LaunchMode` 增加 Codex（`ProjectMenu.swift:59` 用 `allCases` 自动出现），**跳过 `ensureProjectConfig`**（它会装 Claude 配置）；未安装时明确提示。
- **发现**：`ProcessTree` 现在只存 pid→ppid，要扩展 `p_comm`、cwd（`proc_pidinfo`）、启动时间。**只算 tmux pane 或 iTerm 标签后代的 `codex` 进程**，并排除 `~/.vibe-foreman/p/`（本机还跑着 ChatGPT 应用内的 `CodexCLI`，也要排除）。
- **身份**：合成 ID `codex-<pid>-<start>`，注意 `sessionId` 原先约定是 UUID。
- **状态**：复用已有的 `.unknown`（`AgentSession.swift:17`），`rawStatus` 设「未知」否则标签空白；`StallDetector.swift:169` 已跳过它。
- **改动点**：不泛化 `JumpEngine.bind`（只用 pid 和 sessionId，改名徒增约 20 处改动）。给 `SessionStore` 注入合并后的会话来源，并处理 `JumpEngine.swift:129`、`SessionStore.swift:131`、`TerminalReply.swift:129,221`、`SessionDetailCard.swift:379` 这些 Claude 专属逻辑。恢复会话和已关闭记录仍只限 Claude。
- **不做**：等待提醒、卡住检测、密钥拦截。README 说明 Codex 会话没有密钥拦截保护。

## 里程碑（按风险排序）
- **M0**：建 worktree `~/Documents/code/claude-hub-wt-publisher`，分支 `feat/publisher`，基于本地 `main`（比 origin/main 多 23 个提交，不带入 main 上未提交的改动）；写设计文档到 `docs/superpowers/specs/`。不推送，推送和 PR 届时再问。
- **M1 隔离验证**：`AgentRuntime`、`StreamingProcess`、`SandboxRun` 和隔离测试，无 UI。必须通过真实构建矩阵，不能只跑 `--version`。**这步不通过，后面都不做。**
- **M2 凭证与计划**：`PublisherVault`、设置页、页面骨架、计划阶段。
- **M3 本地打包**：先打通 Claude，再接 Codex。
- **M4 SSH 部署**：`hubssh`、agent 约束、部署阶段、确认卡片、历史。
- **M5 远程打包**：复用 M4 通道。
- **M6 本机 Codex**：与发布器独立，可并行。
- **M7 收尾**：README 更新承诺和威胁模型、`HubKit/NOTES.md` 记坑、发布脚本。

**首版砍掉**：本地 Docker 构建开关（`docker.sock` 等于宿主 root；需要 Docker 的项目走远程构建机）、AI 起草 deploy.yaml、rsync 包装、历史保留策略。

## 已知限制（如实告知）
- `hubssh` 是审计护栏，不是安全边界：AI 直接调 `/usr/bin/ssh` 可绕过命令级确认和记录，但绕不过 agent 的主机绑定；生产 `-c` 原型成功后，绕过也会弹确认。
- API Key 对 CLI 进程可见，恶意仓库内容的提示注入理论上可外传。应使用发布专用、可限额、可吊销的 Key。出站网络无法按域名限制。
- Darwin T/C 目录是用户级共享的，沙盒可写，是跨阶段的残留通道。
- 通过 stdin 传给远程 shell 的脚本内容，确认关卡看不到。
- 本期不支持：钥匙串签名的 iOS/macOS 打包、私有依赖（无凭证通道）、Git 子模块和 LFS（`git archive` 不带）。`swift build` 可能要 `--disable-sandbox`（待测）。

## 验证

**隔离测试（M1，放 `HubKit/Tests/HubPublisherTests`）**
- 已登录宿主 + 不给 API Key：两个 CLI 都必须报认证错误，这是最关键的一条。
- 沙盒逃逸金丝雀，全部必须失败：读假 `~/.ssh/id_rsa`；连 tmux、`docker.sock`、`hub.sock`、宿主 ssh-agent；执行 `open`；读钥匙串金丝雀条目；改 `control/`；部署阶段写 `workspace`。
- 真实构建矩阵：node/npm、go、git、`xcodebuild -version`、`swift build`。
- Codex TLS 和 API 连通在沙盒内成功；`~/.claude/sessions` 不新增文件，Foreman 列表看不到沙盒进程。
- 恶意仓库（`.claude/settings.json` 的 hook/`env`/`apiKeyHelper`/`permissions`、`.mcp.json`、`AGENTS.md`）不生效。
- 取消后无残留，`setsid` 后台进程被扫描清除。
- 回归：现有 XCTest 全过（`swift test`），现有 `claude -p` 仍走订阅。

**端到端（需要测试机）**
- 示例项目走完本地打包到测试机，再走远程打包；人为造健康检查失败，确认回滚。
- 生产标记主机：不能选作构建机；计划外命令被拦下确认；未授权主机连接被 agent 拒绝。
- Claude 和 Codex 各跑一次。

**UI 自测**
- 原生应用，Chrome 测不了，用 computer-use 实际点击，配合 `scripts/shoot-screenshots.sh` 和 `HUB_WINDOW_SECTION`。`build-swift-app.sh` 会覆盖 `/Applications` 里正在用的版本，覆盖前先告知用户。

**Codex**：一键启动 → 列表出现且状态为「未知」→ 点击跳回终端 → 不误报卡住；ChatGPT 内置 CodexCLI 和沙盒 Codex 不出现；同时开 Claude 会话互不影响。

## 需要用户准备
- 发布专用的 Anthropic 和 OpenAI API Key（建议设限额），M1 开始需要。
- 一台测试服务器和专用 deploy key，M4 需要。

## 修订 2026-11-20：接入 server-maintenance，接上「上线」

**动机**：以前的部署都在 `~/Documents/code/server-maintenance`：`skills/deploy-*` 是部署手册，`servers.yaml` 是服务器清单，`memory/{alias}.md` 是每台服务器的知识库和 `## 操作历史`。发布器之前完全没用到这些，车间的「打包」「上线」两列一直空着。

**部署手册（skills）**
- 每个项目可以勾选 skill，存在 `ProjectPublishConfig.skills`。
- 每次发布时由 `SkillCatalog.snapshot` 把原文冻结下来，写进 `input/skills/`（AI 只读），同时拼进计划提示词，并把 sha256 记进 `record.json`。
- 沙盒仍然读不到 `~/.claude/skills`，所以可复现这一点不变。
- 提示词要求 AI 把手册改写成「上传产物」式的部署步骤，手册里 `git pull` 或在服务器上编译的写法要在 risks 里说明。

**server-maintenance**（`ServerMaintenance`，除回写外都是只读）
- 「服务器」页一键导入：`servers.yaml` 提供别名和角色（tags 含 production 的设为生产机），`ssh -G` 提供地址、用户、端口和 key。跳板机暂不支持。
- 项目表单从 memory 的表格或目录树推荐目标和目录，点「采用」后才写进配置。
- 目标服务器的 memory 全文和这个项目的操作历史进计划提示词，并在表单里显示「上次怎么部署的」。
- 上线结束后，往 `memory/{alias}.md` 的操作历史表追加一行，不提交。

**上线**（`DeployRunner` + `PublishSession`）。和上文第 4 节不同：**AI 不参与上线**。
- App 用私有 agent、固定指纹和单一 key 连目标机，流程：
  1. 用 scp 把产物传到 `<部署目录>/.vf-upload/<runID>/`，并逐个核对 sha256。这个路径在出计划时就写进提示词。
  2. 逐条执行计划里的 `deploy` 命令，每条用 `ssh -- <command>`，原文和人看到的一致。
  3. 用 curl 做健康检查。
- 确认规则：生产机每一步都要人确认；非生产机只有命中 `DeployRules.dangerousPatterns` 的命令要确认。
- 失败即停。`rollback` 步骤只在人点了以后才执行，而且只能执行一次。
- 因此不需要 hubssh 和 askpass。代价是：步骤失败后 AI 不能现场修复，只能交给人处理。
