# 验收体系通用化：acceptance-board 设计方案（待维护者确认）

| 项 | 值 |
|---|---|
| 状态 | **已确认**（2026-10-14，§8 五点均按推荐），先实现第一期 |
| 日期 | 2026-10-14 |
| 起因 | artux v3 跑通的「验收标准先行 + 在线验收台 + 里程碑闸门」要变成所有项目可用的通用机制，并与 Vibe Foreman 现有「验收」页（独立核对 + 盯梢）合并升级 |
| 参照实物 | `~/Documents/方案/artux升级/开发验收计划/`（01/02/03、acceptance-items.json、_build/）；在线台 https://claude.ai/artifact/BGhDLbtU2G2Q3VHrVAFhAf ；`HubKit/Sources/HubCore/Acceptance.swift`、`HubUI/AcceptanceStore.swift`、`HubProbe/{AcceptanceAuditor,RoundAnalyzer,AcceptanceVerifier,AcceptanceExtractor}.swift` |

---

## 0. 一句话

**条目是合同，证据是事实，判定是维护者的。** 开工前从 PRD/原型推出结构化验收条目（artux 的强项）；开发方按条目写自测与证据；Foreman 拿真实 diff / HEAD / 文件存在性逐条核对证据（Foreman 的强项）；维护者在验收台逐条判定、按里程碑签字。四列进度：**开发自测 / 维护者通过 / 不通过 / 证据不足**。

## 1. 两套现状对照

| 维度 | artux 验收体系 | Vibe Foreman 验收页 | 合并后 |
|---|---|---|---|
| 条目来源 | PRD/原型推导，开工前写好 | 用户原话 + 批准的计划，边聊边抽 | **有 PRD 走推导（正式条目）；没有 PRD 退回原话抽取（草稿条目，补齐步骤/预期/验证方式才转正）** |
| 条目结构 | 编号/模块/里程碑/优先级/前置/步骤/预期/验证方式/证据要求 | 文本 + 可执行验收命令 + 分项 | artux 结构 + Foreman 的 `check`（可执行命令）+ 新增 `files`（涉及文件 glob，供 diff 核对） |
| 条目存放 | 方案目录（仓库外）json + md | `~/Library/Application Support/claude-hub/acceptance/<path>.json` | 项目目录 `docs/acceptance/`（见 §3，可配置为仓库外路径） |
| 状态分权 | selftests(开发) / verdicts(维护者) / signoffs / config | open→claimed→confirmed/disputed→accepted/dropped，单一状态机 | 保留 artux 四个集合；Foreman 的 confirmed/disputed 变成独立的 **audits** 集合（第五个），不覆盖任何一方 |
| 独立核对 | 无，靠开发方自觉 | 模型读 diff 对照说辞；白名单跑命令 | 升级为按条目核对：证据文件存在、diff 触及 `files`、build 与 HEAD 关系、UI 条目必须有截图/GIF、再跑模型核对 |
| 盯梢追问 | 无 | 通用清单 + 清单生成的具体问题 | 新增一类问题：从 audits 生成（"A2-01 标了 dev_pass，但 build 之后 dispatcher.ts 又改了 40 行"） |
| 维护者界面 | claude.ai Artifact（手机可用，实时） | Foreman 主窗口「验收」页 | 两个都保留：Artifact 是远程判定端；Foreman 是本机总览 + 核对结果端 |
| 里程碑闸门 | P0 全过 → 签字 → 开下一个 | 无 | 保留；Foreman 显示闸门状态，skill 里要求开发方开工前检查 |
| 跨项目 | 无 | 按项目切换 | Foreman 新增总览：每项目一行四列 + 当前里程碑 + 验收台链接 |

## 2. 落地形态（claude-hub 内）

```
claude-hub/
├── skills/acceptance-board/
│   ├── SKILL.md                      # 给 Claude 的操作约定（开工 / 自测回写 / 读判定 / 闸门）
│   └── templates/
│       ├── 01-开发规范.template.md     # 通用段固定；项目段 {{占位}} 由 Claude 从仓库 CLAUDE.md 等推导
│       ├── 02-head.template.md        # UI 通用标准 UG-01…UG-20（通用），逐页部分由条目生成
│       ├── items.example.yaml         # 条目写法示例（人手/Claude 写 yaml，比写 python 代码舒服）
│       └── board.template.html        # 验收台模板（artux 那份去项目名 + 加「证据不足」列 + 读 audits）
├── scripts/acceptance/
│   ├── acc                            # 入口（bash），子命令见 §5
│   ├── build.py                       # items.yaml → items.json + 02/03 md + board.html
│   ├── state.py                       # 本地状态读写（selftests / verdicts / signoffs / config / audits）
│   └── sync.py                        # 生成推送包 / 吸收拉取结果（与 Artifact db 的桥，见 §4）
└── HubKit/...                         # Foreman 侧改动，见 §6（分期）
```

skill 发布方式沿用现状：源文件只在 hub，`~/.claude/skills/acceptance-board/SKILL.md` 符号链接；按需装到项目 `.claude/skills/`。

## 3. 每个项目里的东西

默认在项目仓库 `docs/acceptance/`，**进 git**（条目是合同，要有历史）。想放仓库外（像 artux 现在放在 方案/ 下）就在 `projects.yaml` 该项目加 `acceptance_dir:`，Foreman 和 `acc` 都按它找。

```
docs/acceptance/
├── items.yaml          # 唯一手写源：modules / milestones / items / config
├── items.json          # 生成物（验收台与 Foreman 读它）
├── 01-开发规范.md       # 模板填好后由 Claude 维护
├── 02-UI验收标准.md     # 生成物
├── 03-功能点与验收标准.md # 生成物
├── board.html          # 生成物（发布为 Artifact）
├── board.json          # {artifact_url, published_at, schema: 1}
└── state/              # 本地状态（也进 git，便于回溯；凭据永不进这里）
    ├── selftests.json  # {id: {status, build, note, evidence[], at, by}}
    ├── verdicts.json   # {id: {status: pass|fail|block|pending, note, at, by}}
    ├── signoffs.json   # {milestone: {signed, note, at, by}}
    ├── config.json     # {id: {provided, note, at}}
    ├── audits.json     # Foreman 写：{id: {ok, reasons[], head, at}}
    └── outbox.json     # 本地改了还没推到 Artifact 的 doc 列表
```

### 3.1 条目 schema（统一，项目无关）

```yaml
version: 1
project: artux-agent            # 项目名，验收台标题用
env:                            # 本项目的「真实环境」是什么，验证方式词表由此派生
  ui: 云机运维台（Chrome 1280/1024）
  api: 宿主机 + X-Artux-Ops-Token
  channels: [飞书真机, 钉钉真机]
modules:   [{id: G, name: 通用基座, desc: ...}]
milestones: [{id: M0, name: 合同与地基, desc: ..., after: []}, {id: A-M1, after: [M0]}]
items:
  - id: A2-01
    module: A2
    milestone: A-M1
    priority: P0                # P0 签字前必过 / P1 应过 / P2 可延
    title: 登记飞书机器人（热生效）
    desc: ...
    pre: 维护者提供附加飞书应用凭据（配置待办 C-01）
    steps: [打开 连接与触发 › 通道与机器人, 点「登记机器人」…, 观察列表状态]
    expect: [30 秒内状态变为 connected, …]
    verify: [云机UI, 接口]       # 词表来自 env + 固定项（单测/接口/指标/审计/云机）
    evidence: [截图(亮/暗), 接口回包不含明文]   # 证据要求
    files: [apps/api/src/services/channel-apps/**, apps/dashboard/src/views/ChannelApps*.vue]  # 供 diff 核对，可空
    check: npm run test -- channel-apps  # 可执行验收命令（Foreman 白名单语义），可空
    prd: PRD §7.2
    page: W02                    # UI 页面编号，可空
    origin: prd                  # prd | prototype | prompt | plan | manual | inferred
config:
  - {id: C-01, milestone: A-M1, title: 飞书附加应用 ≥ 2 个, desc: ...}
```

硬规则（build.py 校验，不过就不生成）：id 唯一；milestone/module 必须登记；steps 与 expect 非空；expect 里不出现「体验良好 / 正常 / 流畅」这类不可观测词（黑名单可配）；verify 非空。

### 3.2 selftests 文档形状（与 artux 线上 15 条实例一致，加两个字段）

```json
{"status":"dev_pass","build":"c95fc649","note":"…","evidence":[{"text":"…","url":"…","path":"docs/acceptance/evidence/A2-01-light.png"}],"at":"…","by":"dev"}
```

`path` 是新加的：本地证据文件相对路径，Foreman 核对它存在。`by` 区分写者。

## 4. 状态的真相源与同步（需维护者拍板，见 §8 Q1）

**推荐：本地 `state/*.json` 是真相源，Artifact db 是同步目标；同一 doc 以 `at` 新者为准。**

理由：离线能用；小项目可以不发 Artifact，维护者直接在 Foreman 判；Foreman 不依赖网络就能核对；Artifact db 只有 Claude 工具能读写，Swift 侧碰不到，它当真相源会让 Foreman 永远看二手数据。

同步由项目里的 Claude 会话执行（它本来就要写验收台），分两步：

- **push**：`acc push` 把 outbox 里的 doc 导出成 `state/_push/<collection>/<id>.json` 并打印 ArtifactData batch 清单（≤50 条一批，带上次拉到的 `version` 做 if_version）；Claude 照单调用 ArtifactData batch；成功后 `acc push --done` 清 outbox。推送内容：selftests、audits、config（开发方标出的待办项）。
- **pull**：Claude 用 ArtifactData `list` + `out_dir=state/_pull/` 拉 verdicts / signoffs / config，`acc pull` 吸收进本地 json（新者为准），同时记下每个 doc 的 version。

时机写进 SKILL.md：会话开始先 pull；每写一批 selftests 后 push；里程碑开工前必 pull 看签字。Foreman 在 Stop 时发现 outbox 非空会在时间轴节点上标「有 N 条自测未推送」。

Artifact 侧权限规则沿用 artux：selftests / audits `write: owner`；verdicts / signoffs / config `write: admin`（维护者）。板子在 `claude.ai` iframe 里 Chrome 扩展点不进去，发布前用本地 `board.html` 验交互（文件自带 `<meta charset>`）。

## 5. `acc` 子命令

| 命令 | 作用 |
|---|---|
| `acc init [--dir docs/acceptance]` | 铺目录、拷模板、写空 state、在 projects.yaml 登记 `acceptance_dir`（非默认路径时） |
| `acc build` | items.yaml → items.json + 02/03 md + board.html；校验不过就报错退出 |
| `acc publish` | 打印发布/更新 Artifact 的步骤（Claude 用 Artifact 工具执行），成功后写 board.json |
| `acc selftest <id> --status dev_pass\|dev_fail\|in_progress --build <sha> --note … --evidence "text" [--url …] [--path …]` | 写 selftests + outbox；`--build` 缺省取 `git rev-parse --short HEAD` |
| `acc status [--milestone X]` | 四列进度 + 每条状态；`--json` 给 Foreman/脚本 |
| `acc failing` | 列出 verdict=fail/block 的条目 → 修复任务清单 |
| `acc gate <milestone>` | 检查 P0 全 pass + 已签字 + 前置里程碑已签；不过返回非零并说明缺哪条 |
| `acc push` / `acc pull` | 见 §4 |
| `acc extract` | 没 PRD 时：从 Foreman 现有 ledger（原话抽取条目）导出草稿条目到 items.yaml 的 `drafts:` 段，补齐后手动挪进 `items:` |

## 6. Foreman（Swift）侧改动，分三期

### 第一期（不改 Swift）：skill + 模板 + 生成器 + 同步约定
- 把 artux 的 gen_items.py 里 136 条翻成 `items.yaml`（第一个真实用例，顺带验证 schema 够不够）；`acc build` 产出的 02/03/json/html 与现有文件逐字节对照，差异只允许是模板化的项目名。
- 验收台模板加「证据不足」列和 audits 集合的读取（audits 第一期为空，不影响使用）。
- SKILL.md 写死开发方纪律：任务说明必须带条目编号；汇报按条目写证据；UI 条目必须 Chrome 实测并有截图路径；`dev_pass` 的定义是目标环境实测，不是单测绿。

### 第二期：Foreman 读 spec 与 state，按条目核对
- `AcceptanceStore` 发现项目有 `items.json` 时进入 **spec 模式**：条目以 `A2-01` 这类稳定 id 入账（`AcceptanceItem` 加 `specId`、`milestone`、`priority`、`files`），origin 新增 `.spec`。原话抽取继续跑，但抽出来的进「草稿」lane，不参与四列统计。
- 读 `state/selftests.json`：`dev_pass` → `.claimed`，证据加新 case `Evidence.selftest(build:, note:, refs:)`（仍然 `isProof == false`，自述不是证明——这条原则不动）。
- **按条目核对**（新 `SpecAuditor`，先确定性检查，再模型）：
  1. `build` 是否是 HEAD 祖先；build 之后 `files` 匹配的文件有没有再改过 → 「证据过期」；
  2. `evidence[].path` 文件是否存在且非空 → 「证据缺失」；
  3. 从里程碑开工基线到 HEAD 的 diff 是否触及 `files` → 「diff 未触及」（`files` 为空则跳过）；
  4. verify 含 UI 类（词表来自 env.ui）而证据无图片/GIF 路径 → 「UI 无截图」；
  5. 以上都过再走现有 `AcceptanceAuditor`，提示词里带上 steps/expect。
  结果写 `state/audits.json`（Foreman 是唯一写者），`ok=false` 的条目进「证据不足」列。nil（没跑成）不写，沿用「失败不改状态」原则。
- 汇报条从「存疑 / 未验收 / 待复核 / 已证」改为四列：**开发自测 n / 通过 n / 不通过 n / 证据不足 n**；列表按里程碑分组，里程碑头显示 P0 进度与签字状态。
- 盯梢追问新增一类问题，从 audits 的 reasons 生成。

### 第三期：跨项目总览 + 闸门提示
- 主窗口新增「验收总览」：遍历 projects.yaml，有 `items.json` 的项目各一行：当前里程碑、四列数字、outbox 未推送数、验收台链接（board.json）。
- 里程碑闸门：检测到项目有新一轮 prompt 而当前里程碑未签字且下一里程碑条目已有 selftests → 时间轴节点标「越闸」。只提示，不拦。
- `acc extract` 对接：Foreman 原话抽取的条目可一键导出草稿。

## 7. 不做的事（YAGNI）
- 不做 Foreman 直接读写 Artifact db（Swift 没有通道；也不该让 app 带 claude.ai 凭据）。
- 不做多维护者协同、评论线程；verdicts 一人一字段够用。
- 不替换 Foreman 现有的 prompt 抽取与 Stop 拦截逻辑，只是在有 spec 时降为草稿通道。
- 不给 `acc` 做交互式 TUI；它是给 Claude 和脚本用的。

## 8. 需要维护者拍板的点

1. **真相源**：本地 `state/` 为真相、Artifact 为同步目标（推荐）；还是反过来？
2. **条目位置**：进项目仓库 `docs/acceptance/`（推荐，含 state/）；还是像 artux 现在放仓库外、projects.yaml 登记路径？两者都支持，问的是默认值。
3. **第二期 Swift 改动现在做，还是等第一期在 artux 上跑一个里程碑再做？**（推荐：第一期先上，artux A-M1 用上后再动 Swift，schema 可能还要调。）
4. **原话抽取条目**在有 spec 的项目里：保留为草稿通道（推荐），还是直接关掉？
5. **Artifact 每项目一个**（推荐，权限与数据隔离简单），还是一个总台切项目？

确认后的实现顺序：第一期（含 artux 条目迁移）→ 写 writing-plans 计划 → 第二期。

## 9. 实施修正（第一期计划时确定）

- **手写源改为 `items.json`**，不再有 items.yaml → items.json 两步。系统 Python 3.14 与 hub `.venv` 都没有 PyYAML，零依赖优先；Claude 用 Edit 改 JSON 没有障碍，artux 现有文件本来就是 JSON。`acc build` 只校验并生成 md / html，不再生成 json。
- **artux 136 条不进 hub 仓库**：claude-hub 是公开仓库，artux 条目含租户 id、实例 id、内部架构。单元测试用合成小样本；与 artux 现有 02/03 文档的逐字节对照作为本机一次性验证步骤，不提交 fixture。
- **`acc build --with-state`**：把本地 `state/*.json` 一并注入 board.html，离线打开的板子显示本地真相（也是本机 Chrome 自测「证据不足」渲染的途径）。
- **`acc extract`** 读 Foreman 现有 ledger（`~/Library/Application Support/claude-hub/acceptance/<path>.json`）里的原话抽取条目，导出到 items.json 的 `drafts` 段。
- 第一期不改 `projects.yaml`；`acceptance_dir` 登记随第二期 Foreman 读取一起做。目录定位：`--dir` / 环境变量 `ACC_DIR` / 默认 `<git 根>/docs/acceptance`。
