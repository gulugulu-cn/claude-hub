# .hubagents 项目规范配置（草案 v0.1）

> 状态：草案 v0.6。经 artux-v2 逐条对照（437 个路径、125 项体量逐项相等）与 5 个不同框架项目的只读验证后修订；
> 联调定下的条文集中在「v0.4 联调结论」一节，优先于前文同主题的旧描述。

## 为什么有它

Claude Code 读 `.claude/`，JetBrains 读 `.idea/`。**Hub 读 `.hubagents/`。**

任何框架的项目，只要在根目录放一份 `.hubagents/`，就能被 Hub 用同一套能力管起来：
目录结构检查、命名、体量、重复与复用提示、给 AI 的目录树。项目不需要自己写检查器。

现在大部分代码是 AI 写的。AI 最常见的跑偏是：东西放错位置、起杂物筐名（utils、helpers）、
复制一份改改而不是复用、文件和目录无限变胖。这些都能用**声明**描述、用**通用检查器**判定，
不必每个项目重造一遍。

## 核心原则：Hub 不自说自话（规范条文）

Hub 是调用者和展示者，不是规则的作者。**Hub 界面、通知、拦截提示里出现的每一段文字，必须属于下面三类之一**：

| 类别 | 内容 | 例 | 标注 |
|---|---|---|---|
| ① 事实 | 检查器算出的数字、路径、时间、状态；以及对它们的**纯换算** | 「这个模块对外导出了 23 项（上限 25），再加 2 就违规」 | 无需标注 |
| ② 项目原文 | 项目在 `.hubagents/` 里写的 `title` / `doc` / `hint` / `why` / `reason`，或 `nodeDoc` 指向的 AGENTS.md 章节 | 「契约包是唯一对外出口，导出多是设计如此」 | 显示出处（哪个文件） |
| ③ 结合项目上下文的评估 | 在项目根目录运行的 AI 读取项目约定后给出的判断（见下文「评估」） | 「按 docs/architecture/04 §2，这里应豁免」 | 必须标「AI 评估 · 非规则」，并列出引用依据 |

**禁止：** Hub 内置任何「按种类一刀切」的建议文案。例如「导出变多说明该拆模块了」「一个目录堆太多文件说明职责变杂」——
这类话放在 artux-v2 的 contract 包上就是错的（那里导出多是设计如此），而 Hub 没有能力知道这一点。

**项目没写说明时：** 只显示事实，加一句「项目未提供说明」，并提供「复制给 AI 评估」。不拿通用文案填空。

**评估不是规则：** ③ 类结果只提醒、不拦截、不改变状态灯，也不自动改项目文件。
它若建议改规则（例如登记豁免），以「建议改动」的形式交给人或项目里的 AI 去改 `.hubagents/`，走正常评审。

## 边界：声明式检查 vs 项目自带规则

| | 声明式（`.hubagents/` + 通用检查器） | 项目自带规则（扩展口） |
|---|---|---|
| 管什么 | 位置、命名、体量、重复、受保护路径 | 必须读懂代码内容的：引用方向、环境变量、身份、引擎名…… |
| 谁实现 | `hubagents` 命令行，所有项目共用 | 项目自己（artux-v2 的 `tools/guard/`） |
| 规则编号 | `HA-` 前缀：`HA-LAYOUT`、`HA-NAMING`、`HA-BUDGET-DIR`、`HA-DUP`…… | 项目自定，不得以 `HA-` 开头 |
| 输出 | 规范检查协议 v1 的 report / events | 同一协议，经 `project.yaml` 的 `extensions` 声明 |

Hub 把两类违规合并显示。

## 目录结构

```
.hubagents/
├── project.yaml      项目档案：框架、语言、源码根、命令、扩展规则
├── structure.yaml    目录结构标准：槽位、命名、受保护路径、体量上限
└── rules.yaml        开发规范：重复检测、复用提示、单一职责信号、收工评审
```

三份都可选，缺哪份就不做哪类检查。只有一个源头：项目里的其他检查（比如 artux-v2 的
`layout.mjs`）应改成读这份声明，而不是另留一份白名单。

## project.yaml

```yaml
version: 1
name: artux-v2
framework: node-monorepo        # 用于 hubagents init 选模板；Hub 只用来显示
languages: [typescript]
commands:                        # 可选，Hub 的「跑构建/测试」直接用
  test: npm test
  build: npm run build
extensions:                      # 项目自带规则，走规范检查协议 v1
  - report: node tools/guard/cli.mjs --report
    events: runtime/guard/events.jsonl
```

## structure.yaml

### 路径模式

一行模式描述一类位置。段与段之间用 `/`。每段由**字面量和占位符拼接**而成，例如
`{kebab}.test.ts`、`{n4}-{kebab}.sql`、`{kebab}.{kebab}.ts`。

| 占位符 | 精确定义 | 例 |
|---|---|---|
| `{kebab}` | `[a-z0-9]+(-[a-z0-9]+)*`，**不含点** | `domains/{kebab}`、`{kebab}.test.ts` |
| `{a\|b\|c}` | 几个字面值之一，可混 `{kebab\|a}` | `{kernel\|domains}` |
| `{n2}` `{n4}` | 恰好 2 / 4 位数字 | `{n2}-{kebab}.md` |
| `{ext:a\|b}` | 扩展名之一（不含点） | `{kebab}.{ext:ts\|tsx}` |
| `{any}` | 段内任意字符（不含 `/`），**含点开头的名字** | `{any}.{ext:md\|yaml}`、`{any}` |
| `**` | 任意多层；只能单独成段 | `tests/fixtures/**` |

- 文件名没有扩展名也照样写字面量：`scripts/git-hooks/{kebab}`。
- `{kebab}` 不匹配点，所以源码目录只写 `{kebab}.ts` 时，`x.test.ts` 落不进去——这条同时承担「测试文件不许放进源码目录」。
- 符号链接当作一个条目判，**不跟进去**（例如 `.agents/skills` 指向目录，只判这一个路径）。

**槽位选择（规范条文）：** 对一个路径，取所有「路径前缀能匹配」的槽位中**字面前缀最长**的那一个，
**只按它的规则判定，不回落**到更宽的槽位。它不允许，就是违规。
例：`apps/api/src/foo.ts` 命中 `api-src` 槽位并被拒绝后，不会再被更宽的 `apps/{kebab}/` 放行。

### 槽位（slots）

```yaml
version: 1

ignore:                          # 不检查也不该进仓库的东西
  runtimeDirs: [agents, runtime, data, logs, capability-packs]   # 仓库根下
  buildDirs: [node_modules, dist, build, out, coverage]          # 任意层级
  junkFiles: ["*.log", "*.bak", "*.orig", "*.tmp", "*.swp", "*.swo", "*~", "*.tsbuildinfo", ".DS_Store", Thumbs.db, "npm-debug.log*"]

protected:                       # 改动需人确认（写入时 asked 而不是 blocked）
  - tools/guard/
  - .github/
  - AGENTS.md

naming:
  appliesTo: ["apps/**", "packages/**", "tools/**", "tests/**", "scripts/**"]
  codeExtensions: [ts, tsx, mjs, vue]          # 只对这些扩展名生效
  stripBeforeCheck: [".test"]                  # 判断前先去掉，recall.test.ts 按 recall 判
  bannedStems: [utils, util, helpers, helper, common, misc, lib, stuff, temp, tmp, shared, base, core, manager, handler]
  bannedSuffixes: ["v{n}", new, old, copy, backup, bak, final, tmp, temp, draft, wip, "{n}"]
  suffixSeparators: ["-", "_", "."]            # recall-copy / recall_copy / recall.2 都拦
  hints:
    bannedStem: 按它做的那一件事命名，例如 resolve-initiator.ts；一个文件一件事
    bannedSuffix: 直接改原文件；历史由 git 保存，不留第二份

links:                           # 必须是符号链接，指向同目录的另一个文件
  CLAUDE.md: AGENTS.md

slots:
  - id: root
    pattern: ""                  # 仓库根
    title: 仓库根
    files: [.gitignore, .editorconfig, .nvmrc, AGENTS.md, CLAUDE.md, README.md, package.json, tsconfig.json]
    hint: 仓库根是固定清单。脚本放 scripts/，文档放 docs/，源码放 apps/ 或 packages/

  - id: api-src
    pattern: apps/api/src/
    title: api 装配层
    files: [app.ts, module.ts, modules.ts, server.ts]
    hint: api/src 根下只有这四个文件；业务代码放进 kernel/<模块>/ 或 domains/<领域>/

  - id: api-module
    pattern: apps/api/src/{kernel|domains}/{kebab}/
    title: 业务模块
    doc: 一个模块一个职责。对外只经 index.ts 暴露。
    requires: [AGENTS.md]        # 目录里必须先有它，才能放别的 → 新模块只能由脚手架建
    files: [AGENTS.md, CLAUDE.md, index.ts]
    dirs:
      - pattern: "{routes|services|tools|jobs|events|repo}/"
        depth: 1                 # 下面还能再分 1 层
        files: ["{kebab}.ts", .gitkeep]
      - pattern: migrations/
        files: ["{n4}-{kebab}.sql"]
    create: npm run new:domain -- <名字> --desc "<一句话职责>"
    source: docs/architecture/04-module-contract.md
    nodeDoc: AGENTS.md#职责       # 凡匹配本槽位的目录，说明取自它自己目录下这个文件的这一节
    hint: 模块里只允许 index.ts、AGENTS.md 和固定子目录（可再分一层，kebab-case）

  - id: docs-architecture
    pattern: docs/architecture/
    title: 架构文档
    files: [README.md, "{n2}-{kebab}.md"]
    hint: 计划、报告、总结这类过程文档不进仓库

nodes:                           # 可选：个别目录的覆盖。常规情况靠槽位的 nodeDoc 自动取，不逐个手写
  - path: apps/api/src/domains/memory
    title: 记忆：会话记忆的写入、召回与遗忘
    docFrom: apps/api/src/domains/memory/AGENTS.md#职责   # 从文件的某一节取，不复制一份
```

槽位字段：

| 字段 | 必填 | 含义 |
|---|---|---|
| `id` | 是 | 唯一标识，违规里会带上 |
| `pattern` | 是 | 这类位置的路径模式 |
| `title` | 是 | 一句话职责，进目录树 |
| `doc` | | 放什么、不放什么 |
| `files` | | 允许直接放在这一层的文件（文件名模式） |
| `dirs` | | 允许的子目录：`pattern`、`depth`（还能再分几层，默认 0）、`files` |
| `requires` | | 必须先存在的文件。**全仓检查**：目录里没有它就违规。**写入时**：它还不存在时，往这个目录写任何文件（包括手写它本身）都被拦——新目录只能由脚手架建（脚手架直接写盘、不经钩子） |
| `create` | | 新建这类位置的命令；拦截提示里会带上它 |
| `source` | | 权威文档（仓库相对路径），Hub 里可点开 |
| `hint` | | 被拦时告诉 AI 正确做法；没有就用 `doc` + `create` 拼 |
| `nodeDoc` | | `文件#章节`：匹配本槽位的每个目录，说明取自它自己目录下这个文件的这一节 |

默认拒绝：一个文件不落在任何槽位允许的范围内，就是 `HA-LAYOUT` 违规。

### 体量上限（limits）

```yaml
limits:
  - kind: dir-files              # 一个目录里的直接文件数
    limit: 15
    severity: error              # error = 违规（写入拦截）；warn = 提醒。默认 error
    appliesTo: ["apps/**", "packages/**", "tools/**", "tests/unit/**"]
    exclude: [.gitkeep, AGENTS.md, CLAUDE.md]
    title: 目录文件数
  - kind: file-lines
    limit: 800
    warnAt: 400                  # 超过 warnAt 是提醒，超过 limit 按 severity
    title: 单个源文件行数
  - kind: function-lines
    limit: 80
    severity: error              # artux-v2 现在是硬上限
    title: 单个函数行数
  - kind: index-exports          # 仅 TS/JS：export * 展开到被转出的文件后计数
    limit: 25
    appliesTo: ["**/index.ts"]
    why: 出口越宽，别人依赖它的面越大、越难改         # 为什么有这个上限（项目原文，Hub 原样显示）
    advice: 只导出真正给外部用的；持续变多先看是否该拆   # 超了怎么办（项目原文）
  - kind: module-lines
    limit: 3000
    appliesTo: [api-module]      # 可以写槽位 id
exempt:                          # 豁免清单，每条要写理由
  - path: packages/contract/src/index.ts
    kinds: [index-exports]
    reason: 契约包是唯一对外出口，导出多是设计如此
```

每条上限可带 `why`（为什么有这条）和 `advice`（超了怎么办），都是项目原文；没写就不显示，Hub 不代写。
豁免的 `reason` 必填——「设计如此」要写出为什么是设计如此，Hub 会在该项旁边原样显示。

不适用的语言：`index-exports` 只对 TS/JS 生效；`function-lines` 依赖语法解析（tree-sitter），
不支持的语言跳过并在报告里注明「未检查」，不当作通过。

## rules.yaml（第二期起生效）

```yaml
version: 1
duplication:                     # 代码克隆检测（按 token 比对，和语言无关）
  minTokens: 60
  block: 0.85                    # 相似度 ≥85%：写入时拦，告诉它复用哪个
  hint: 0.60                     # 60%–85%：只提示
  ignore: ["tests/**", "**/migrations/**"]
reuse:
  catalog: true                  # 生成可复用组件清单（导出符号 + 一句话），进 map
srp:                             # 单一职责的可计算信号
  maxExportsPerFile: { limit: 5, severity: warn }
review:                          # 收工时让 Claude 评审本轮改动（职责、复用），只提醒
  enabled: false
commands:                        # hubagents hook bash 拦什么
  blocked:
    - pattern: "git commit .*--no-verify"
      why: 不许跳过提交钩子
    - pattern: "git push .*(--force|-f)( |$)"
      why: 不许强制推送
    - pattern: "git push .* main( |$)"
      why: 不许直接推 main
    - pattern: "git config .*core.hooksPath"
      why: 不许改钩子路径
dependencies:                    # 新增第三方依赖必须先进名单
  allow:
    - name: zod
      why: 运行时校验
```

**性能与一致性（规范条文）：**
- 写入钩子整体预算 100 毫秒量级。重复检测在钩子里只比对「新写入内容 vs 预先建好的指纹索引」，索引由 `check` 或后台增量维护；超预算时降级为只提示，并在报告里注明。
- `check`（CI）与钩子对同一份代码必须得出**相同结论**：两者共用同一份指纹算法与阈值，不允许本地拦、CI 放，或反过来。

## hubagents 命令行

npm 包，项目里固定版本（`devDependencies`），CI 里 `npx hubagents check` 即可，**不依赖 Hub**。

| 命令 | 作用 | 输出 |
|---|---|---|
| `hubagents check [--staged] [路径…]` | 声明式检查 + 合并扩展规则 | 规范检查协议 v1 的 report JSON；退出码 0/1/其他 |
| `hubagents explain <路径>` | 这个路径能不能放、该放哪、怎么建 | JSON；退出码 0 允许 / 1 不允许 |
| `hubagents map [路径]` | 给 AI 的目录树（每节点一行职责、允许放什么、命名与上限） | Markdown |
| `hubagents hook <write\|bash\|stop\|commit>` | 给 Claude Code 钩子和 git 钩子用 | 拦截时写 events，返回钩子要求的格式 |
| `hubagents init [--write]` | 按仓库**现状**生成 `.hubagents/` 初稿（默认只预览） | JSON（框架、语言、两份文件原文、事实）；`--write` 才写盘，已有 `.hubagents/` 时退出码 2、不覆盖 |

拦截提示固定带三样：**为什么不行、应该放哪、用什么命令建**（取自槽位的 `hint` / `create`）。

**依赖没装时（规范条文）：** 钩子找不到 `hubagents`（例如刚克隆、还没 `npm ci`）时，
一律**拒绝并提示先装依赖**，不得静默放行。Hub 写入的钩子入口负责这一判断。

**发布：** 包名带作用域（例如 `@<scope>/hubagents`），具体发布位置（公开 npm / GitHub Packages /
单文件产物提交进项目）待维护者决定——它决定私有仓库的 CI 要不要配令牌。

## 结合项目上下文的评估

有些问题只有读懂项目才能判断：一个接近上限的出口是设计如此还是该拆？一段相似代码是该复用还是恰好长得像？
这类判断**由在项目根目录运行的 AI 来做**，它能读到 AGENTS.md、docs/architecture、`.hubagents/` 和代码本身。Hub 只负责发起和展示。

两种发起方式：

1. **复制给 AI 评估（已实现）**：Hub 把**事实**整理成一段话复制到剪贴板（位置、数量、上限出自项目规则），
   人粘进这个项目的 Claude 会话，由它结合项目约定回答。这段话不带任何结论。
2. **让 Hub 发起评估（第三期）**：Hub 在项目根目录以只读方式调用 AI（`claude -p`，禁止写文件），输入同样的事实，
   要求输出固定结构：

```json
{
  "verdict": "by-design | needs-change | unsure",
  "reasons": ["…"],
  "citations": [{ "file": "docs/architecture/04-module-contract.md", "section": "§2 出口" }],
  "proposal": "可选：建议对 .hubagents/ 或代码的改动，仅作建议"
}
```

**规范条文：**
- 没有 `citations` 的评估一律显示为「unsure」——不允许无依据的结论。
- 结果按「事实 + 项目声明」的哈希缓存；两者都没变就不重复评估。
- 结果显示时标「AI 评估 · 非规则」，可展开看引用的原文。
- 评估永远不拦截、不改状态灯、不自动改文件。

## Hub 侧

- 发现：项目根有 `.hubagents/structure.yaml` 才算接入。只有旧的 `.claude/guard.json` 不算接入（列在未接入里并注明），因为它的规则在项目自己的脚本里，没有声明可看。
- 检查：调用项目里固定版本的 `hubagents check`；没装就用 Hub 自带的版本。
- 展示：目录链路图节点点开显示槽位说明；顶部「目录结构标准」卡片；「复制给 AI」直接用 `map` 的输出。
- 文字来源：一律遵守「核心原则：Hub 不自说自话」。体量项只显示事实 + 项目的 `why` / `advice` / 豁免 `reason`；
  其余判断走「复制给 AI 评估」或 Hub 发起的评估。
- 接入（v0.6，取代「按框架给模板」）：未接入项目点开是「接入」卡片，两步走。
  1. **事实初稿**：`hubagents init` 按现状生成——根目录列出现有文件，每个顶层目录一个照现状放行的槽位（`{any}`、任意深度），被忽略的只声明公认构建产物和系统杂物；不写命名、上限、扩展命令。接上即 0 违规，其余被忽略的东西作为 HA-UNDECLARED-IGNORED 提醒出现。人点「写入」才落盘；初稿只用 Hub 自带检查器时写入后自动信任（项目自带 `node_modules/.bin/hubagents` 时照旧要人确认）。
  2. **规范化交给项目 AI**：「复制给 AI 接入」把初稿和事实交给项目里的 AI，要求只把项目已写明的约定写成规则并注明出处、不为 0 违规放宽、逐个说明被忽略条目的来源、不自动提交。
  - 不按框架出模板：模板等于 Hub 替项目定规范，违反「不自说自话」。
- 规范配置（已接入项目）：列出 `.hubagents/` 文件（行数、修改时间、用系统编辑器打开）、配置是否能被读懂、「复制给 AI 修改规范」。不内嵌 YAML 编辑器——规则跟着 git 评审。

## v0.4 联调结论（规范条文，优先于前文）

### 路径模式
| 占位符 | 定义 |
|---|---|
| `{kebab}` | `[a-z0-9]+(-[a-z0-9]+)*`，不含点 |
| `{snake}` | `[a-z0-9]+(_[a-z0-9]+)*`（Go、Python） |
| `{pascal}` | `[A-Z][A-Za-z0-9]*`（React/Vue 组件、Swift 类型） |
| `{camel}` | `[a-z][A-Za-z0-9]*`（Next.js 动态路由参数等） |
| `{name}` | 任何语言的文字和数字，加 `_ . -`；不含空格和其他符号；匹配点开头的名字（`.gitkeep`）、中文名（`01-开发规范.md`） |
| `{any}` | 段内任意字符 |
| `{n2}` `{n4}` `{n}` | 2 位 / 4 位 / 任意位数字 |

- 段内可拼接字面量：`[{camel}]`、`[...{camel}]`、`({kebab})`、`{n4}-{n2}-{n2}-{kebab}.md`。
- **列表**：`pattern` / `subdirs` / `files` 里的单段可以写成列表，命中任意一项即可——用于「几种复合形态任选其一」，如 Next.js 路由目录 `["{kebab}", "[{camel}]", "({kebab})"]`。`{a|b}` 只能列简单名字。
- 没有「重复」语法（三段点 `a.b.c.ts` 要逐个列出）。artux-v2 确认不需要。

### 槽位选择
先比**段数**，多者胜；段数相同比**字面段数**（不含占位符的段），多者胜。只按选中的槽位判，**不回落**。
例：`apps/api/src/kernel/identity/x.ts` 选 `apps/api/src/kernel/{kebab}/`（5 段）而不是 `apps/api/src/`（3 段）。

### 子目录（dirs）
- `pattern` 可多段（`unit/{kebab}/`）；`""` 或 `**` 表示本目录任意深度、**含本层**。
- `subdirs`：再分出的那几层目录名的模式。默认：数字 `depth` 为 `{kebab}`，`depth: any` 为 `{any}`。
- 多条规则同时匹配取**并集**。
- 多段规则的中间层（`tests/unit`）本身是合理目录，不算未登记。

### 不该进仓库的 / 只在本地的（ignore）
- `runtimeDirs`（仓库根）、`buildDirs`（单段=任意层级按名字；多段如 `build/bin`=按路径前缀）、`junkFiles`：**未被 .gitignore 忽略而出现就违规（HA-JUNK），写入时拦截**。被忽略的不查位置。
- `localOnly`：允许存在于本地、不进仓库的文件和目录（`.env`、`.env.*`、`.claude/settings.local.json`）。
- `hints`：`runtimeDirs` / `buildDirs` / `junkFiles` / `undeclared` 四类的提示原文（项目写，检查器不代写）。
- `undeclaredSeverity`：`warn`（默认）或 `error`，决定 HA-UNDECLARED-IGNORED 是提醒还是违规。设成 `error` 后 check 退出码为 1，收工检查当违规报。其他值是配置错误。

**程序运行时写出来的东西（日志、缓存、导出文件）**：写入钩子只管 AI 的写文件工具，程序自己写盘拦不住，只能事后尽早发现。做法是把合法位置声明出来，让「别处出现」变成可判定的事实：

```yaml
ignore:
  localOnly: [server/log/]            # 日志只该在这里
  undeclaredSeverity: error           # 出现在别处就是违规
  hints:
    undeclared: 日志只能写到 server/log/；出现在别处说明某个程序的日志目录配置成了相对路径或空值
```

真实案例（hj-admin）：`zap.director: log` 是相对路径，相对的是程序启动时的工作目录。`server/` 根下攒了 16 个按日期命名的目录才被注意到，而 `.gitignore` 只写了 `/server/log/`。根治在项目里，比如改成相对于程序本身的路径，或者启动时校验目录。hubagents 负责第一次出现就报出来。

### 看得见的真实目录（维护者要求）
AI 常在开发目录里建无关目录、留日志和编译产物、留未提交文件，再顺手加进 .gitignore。只看声明过的模块时这些全部看不见。
- **HA-UNDECLARED-IGNORED（提醒级）**：磁盘上**实际存在**、被 .gitignore 忽略、但不属于上面任何一类声明的条目。只针对存在的条目，不针对 .gitignore 里预防性写的模式。父目录报过的不再逐个报子项。
- report 新增 `directories`：磁盘上每个目录（含未提交、被忽略的）的 `path`、`status`（`ok` / `stray` 未登记 / `ignored` 已声明的忽略 / `ignored-undeclared`）、`files`、`untracked`（未提交文件数）、`errors`、`warnings`、`slot`。
- 检查器没有 `directories` 时（旧引擎），Hub 用 git 读事实补上，**只陈述事实**（未提交、被忽略），不判断目录该不该存在，并在界面上注明。
- **未登记目录只在最上层报一条**（HA-LAYOUT，消息写明「里面 N 个文件」），不逐个文件报——一整棵未登记目录（如未提交的原型目录 159 个文件）逐个报会淹没真正的问题。写入钩子仍按单个文件判。
- **被忽略但未声明的条目带大小**：消息只含路径与「N 个文件，X MB」（只统计，不读内容、不列文件名）；规则含义写在规则标题里一次，不在每条重复。`directories` 里对应条目带 `files` 与 `bytes`。
- 实测发现的样例：Go 编译产物直接输出在仓库根、`.env.bak.*` 环境变量备份、服务账号密钥 JSON、数据库备份、AI 截图目录、过程交接文档目录。

### 报告字段
- `tree`：`kind` 取槽位的 `kind`（默认 `module`），`layer` 取槽位的 `label`（没声明为空串，Hub 不显示标签），新增 `slot`；`files` 与 `lines` **同一种归属**：每个文件只算给包含它的最深模块。
- 体量：`file-lines`、`module-lines` 可用 `extensions` 限定扩展名。**行数 = 换行符个数，末行无换行 +1，空文件 0**（与 `wc -l` 一致；800 行不违规，801 行违规）。`export default <任意表达式>` 计 1 个导出。
- `unchecked`：检查器不支持的上限（如没有语法解析时的 `function-lines`）如实列出，**不当作通过**。
- 输出确定：除 `generatedAt` 外逐字节稳定（违规、体量、目录都有固定排序）。

### 检查器行为
- 不认识的字段、重复槽位 id、`appliesTo` 引用不存在的槽位、模式写错：退出码 2，指出文件、行号或槽位；写入钩子在配置坏掉时拒绝写入。
- `.hubagents/{project,structure,rules}.yaml` 自身的位置由格式规定，不要求项目再声明。
- `explain` 与写入钩子的路径判定**完全一致**（含 `requires` 的写入时语义）。
- **不得在写完标准输出后立即 `process.exit()`**：接管道时会在 64KB 处截断（实测）。用同步写或 `process.exitCode`。
- 写入钩子耗时预算：**不慢于项目现有钩子的 1.2 倍**（实测两者瓶颈都在 node 进程启动约 80ms；hubagents p50 132–146ms，现有钩子 134ms）。为此配置按内容哈希缓存在系统临时目录、YAML 库按需加载。
- 事件流默认写 `runtime/hubagents/events.jsonl`（`project.yaml` 的 `events` 可改）。迁移并行期与旧的 `runtime/guard/events.jsonl` 共存，Hub 两处都盯。

### 边界情况（D 轮）
- 花括号里只有一个名字且不是已知占位符（如把 `{kebab}` 写成 `{kebap}`）：配置错误，退出码 2。字面值直接写，不需要花括号。
- `.hubagents/` 目录本身在 `directories` 里是 `ok`。
- `directories[].untracked` 是新文件数，`modified` 是改了没提交的已跟踪文件数（工作区或暂存区相对 HEAD 有变化）；「留下没提交的东西」两者都算，Hub 合计显示为「N 个未提交」。
- 读不了的文件（权限、被占用）列进 `unchecked`（`kind: unreadable`），不当作 0 行通过。悬空符号链接不算读不了。
- **不是 git 仓库时**：读不了 .gitignore，也没有「进不进仓库」。`runtimeDirs`、`buildDirs`、`localOnly` 三类一视同仁地跳过（本地存在属正常），不自己解析 .gitignore；`unchecked` 首项注明「不是 git 仓库，.gitignore 规则未生效」。
- 报告体积：大仓库（4842 文件）约 2MB，现阶段可接受；以后可加精简输出选项（只输出占用比超过阈值的体量）。

### 扩展合并
- 扩展只贡献 `violations` 和 `rules`；`budgets`、`tree`、`directories` 只取 hubagents 自己算的（并行期旧引擎也输出体量，并进来会重复）。
- 扩展的违规按 `file` 计入：`tree` 归到包含它的最深模块，`directories` 逐级计入——否则内容类违规在目录图上看不见。
- 并行期同一文件可能同时有 HA-NAMING 和旧引擎的 LAYOUT 两条，`summary` 记 2，属预期；Hub 在两者都有时只用 guard.json，界面上不会重复。
- 任何扩展出错（退出码非 0/1、输出不是 JSON、协议版本不对、占用 HA- 前缀）→ 整体退出码 2、标准输出为空。

### 仓库外、自保、缓存、依赖没装
- `outside`（写入钩子专用，全仓检查管不到仓库外）：
  ```yaml
  outside:
    blocked:
      - pattern: "~/.claude/projects/*/memory/**"
      - pattern: "~/.claude/skills/**"
    hint: 项目的记忆、技能、员工定义不得写进 ~/.claude，放到本仓库里
  ```
  `~` 展开为当前用户主目录；没声明就全部放行；命中时拒绝，规则编号 HA-OUTSIDE。
- `.hubagents/` 默认是受保护路径（改规则要人确认），项目不必再写进 protected。
- 配置缓存损坏或读不了时一律重新解析，不报错、不放行。
- 提交闸：`hubagents check --staged`，位置、命名、requires 只判暂存区里新增或修改的文件；体量是全仓性质的，照样全仓算。
- 依赖没装（新克隆还没 `npm ci`）时钩子必须拒绝。项目钩子配置用外壳命令，不能直接写 `npx hubagents`（找不到时退出码不是 2，Claude Code 会当作放行）：
  ```sh
  sh -c 'if [ -x node_modules/.bin/hubagents ]; then exec node_modules/.bin/hubagents hook write; else echo "先 npm ci 安装 hubagents，再写文件" >&2; exit 2; fi'
  ```

### Hub 接入
- 已接入的项目（有 `.hubagents/structure.yaml`）默认用 hubagents（优先项目 `node_modules/.bin/hubagents`）；同时有 `.claude/guard.json` 时用它指定的命令（迁移并行期）——并行比对放在 CI 里，不同时接进 Hub，避免同一问题报两遍。
- **信任**：`extensions.report` 和 hubagents 都会执行项目仓库里的东西。Hub 对新接入项目**第一次执行前需要人确认**（状态显示「待确认」，一次都不执行）；确认记录按「report 命令 + `.claude/guard.json` 原文 + `.hubagents/project.yaml` 原文」的指纹保存，任何一个变了都要重新确认。
- 事件流：同时盯声明里的那个和（有 `.hubagents/` 时）`runtime/hubagents/events.jsonl`，合并后按时间倒序显示。
- **新出现的错位目录要报警**：比较前后两份报告的 `directories`，取最上层的 `stray` / `ignored-undeclared` 目录，只要有上一次没有的就发通知，不管违规数原来是不是零。启动后第一次检查不报；上一份报告没有 `directories` 时没有比较基准，也不报。
- **同形折叠**：同一父目录、同一状态、名字形状相同（数字换成 `#`）的错位目录，至少 3 个时在目录树、违规区和通知里合成一行，例如「server/ 下 16 个同形目录（####-##-##，2026-03-18 … 2026-11-17），共 532 KB」。只陈述形状，不推断它们是日期或日志。
- **复制给 AI 评估（错位目录）**：内容只有事实，包括位置、数量、形状、大小、里面出现过的文件名、项目已声明的忽略位置，以及检查器转述的项目 hint 原话。文件名只读目录项、不读内容，点击时才读。然后请项目的 AI 查明是哪个程序、哪份配置写的，应该放在哪，以及从源头怎么修。

## 迁移（以 artux-v2 为例）

1. 检查器可用后，artux-v2 加 `.hubagents/`，新旧两套在 CI 里并行跑。
2. 以一张共用的路径用例表（应拒绝 / 应放行 / 各规则违规样本）为准，直到两边结论完全一致。并行期以旧的为准，不留空窗。
3. 删掉 `layout.mjs`、`budgets.mjs`，只保留必须读代码的规则（R1–R7、R11 等）作为 `extensions`。

## 待定

- [ ] `{kebab}` 之外是否需要 `{camel}`、`{pascal}`（前端组件常用）
- [ ] 包的作用域与发布位置（维护者定）

## 修订记录

- v0.6（2026-11-20）：实现 `hubagents init`（按现状生成初稿、默认预览、不覆盖）；Hub 增加未接入项目的接入卡片与已接入项目的「规范配置」一节；取消「按框架给模板」。
- v0.5（2026-11-20）：ignore 新增 `undeclaredSeverity`；Hub 新增两项：新出现的错位目录报警、同形目录折叠（目录树 / 违规区 / 通知），错位目录也能复制给 AI 评估。起因：hj-admin 的日志目录配置成相对路径后，`server/` 下攒了 16 个日期目录才被发现。
- v0.4（2026-11-20）：与 artux-v2 联调 + 5 个框架只读验证（Go+Wails+React、Python+Node、Next.js、SwiftPM、Node）。新增占位符 {snake}/{pascal}/{camel}/{name}（Unicode）与列表模式；槽位选择改为「段数优先」；dirs 支持多段、本层、并集、subdirs；ignore 增加 localOnly、hints、多段 buildDirs；新增真实目录清单 directories 与 HA-UNDECLARED-IGNORED；tree 字段口径（files 归属、label、slot）；行数口径；配置严格校验；管道输出不截断；钩子耗时预算；Hub 接入优先级与信任确认。
- v0.3（2026-11-20）：新增「核心原则：Hub 不自说自话」——界面文字只能是事实、项目原文、或标注来源的项目上下文评估，禁止 Hub 内置一刀切的建议；limits 增加 `why` / `advice`，豁免 `reason` 必填；新增「结合项目上下文的评估」（复制给 AI 已实现，Hub 发起只读评估列入第三期，无引用即 unsure）。起因：Hub 在 artux-v2 的 contract 包上显示了「导出变多说明该拆模块了」，而那里导出多是设计如此。
- v0.2（2026-11-20）：采纳 artux-v2 对照意见——槽位独占不回落；`{kebab}` 精确定义且不含点、可多段拼接；`{any}` 段内通配含点开头名字；无扩展名文件与符号链接；`links`；`nodeDoc`；`requires` 两种场景；命名的三种后缀分隔符、去 `.test`、仅代码扩展名；`dir-files` 的 `appliesTo`/`exclude`；`index-exports` 口径；上限可配 `severity`、新增 `function-lines`；依赖没装时拒绝；`commands.blocked` 与依赖名单；重复检测的时间预算与钩子/CI 一致性；`junkFiles` 补全。
