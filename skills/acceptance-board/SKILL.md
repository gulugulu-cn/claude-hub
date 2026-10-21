---
name: acceptance-board
description: Use when starting development on any project with a PRD/prototype, when asked to 生成验收标准 / 验收台 / 自测回写 / 看判定 / 里程碑签字, or before claiming a feature is done. Derives structured acceptance items from the PRD, builds docs + an online board, records dev self-tests with evidence, pulls maintainer verdicts, and gates milestones.
---

# 验收台(acceptance-board)

条目是合同,证据是事实,判定是维护者的。入口:`~/Documents/code/claude-hub/scripts/acceptance/acc`(下文简写 `acc`;建议 `alias acc=…` 或用绝对路径)。目录默认 `<git 根>/docs/acceptance`,可用 `--dir` 或 `ACC_DIR` 指到别处。

## 1. 开工:标准先行,先于代码

1. `acc init --project <名>` 铺目录。
2. **从 PRD / 原型推导条目**写进 `items.json`(不要从聊天里抽需求)。每条必须有:编号(模块前缀,如 `A2-01`)、模块、里程碑、优先级 P0–P2、说明、前置(含需维护者提供的配置,写成「配置待办 C-xx」)、**操作步骤**、**预期结果**(可观测,禁止「体验良好 / 正常 / 流畅」)、**验证方式**(来自 `env` 的真实环境词表 + 单测 / 接口 / 指标 / 审计)、证据要求 `evidence`、涉及文件 `files`(glob,供 Foreman 核对 diff)、可执行命令 `check`(有就写)。UI 页面每页一条 `U-Wxx`,`expect` 末尾固定加「满足通用标准 UG-01 ~ UG-20」。
3. 填 `01-开发规范.md` 的项目段占位符(从仓库 CLAUDE.md、技术规范文档推导),填 `02-head.md` 的设计基准 / 信息架构 / 验证环境三行。
4. `acc build` → 生成 02 / 03 / board.html;`acc publish` 按提示用 Artifact 工具发布(capabilities 见提示),`acc publish --url <URL>` 回填。
5. 把 `docs/acceptance/` 提交进 git。维护者批准条目后才开工写代码。

没有 PRD 的项目:`acc extract` 把 Foreman 原话抽取的清单导成 `drafts`,补齐步骤 / 预期 / 验证方式后挪进 `items`,否则不算正式条目。

## 2. 开发中:条目绑定

- 蜂群 / 子 agent 任务说明必须写「对应验收条目:A2-01、A2-03」。
- 汇报按条目写证据,不写「已完成」。
- 需要维护者提供的东西先加进 `items.json` 的 `config`,`acc build && acc push`,等维护者在验收台勾「已提供」(`acc pull` 看得到)再用。

## 3. 自测回写:证据必须来自真实环境

`dev_pass` 的定义是**在目标环境实测**(云机 / 真机 / 真实接口),不是单测绿。UI 改动必须 Chrome 实测点击并截图(`/browser-auto`),截图放 `docs/acceptance/evidence/<id>-<light|dark>.png`。

```bash
acc selftest A2-01 --status dev_pass \
  --note "云机 i-xxx 实测,api 未重启" \
  --evidence "30 秒内状态 connected" --path docs/acceptance/evidence/A2-01-light.png \
  --evidence "接口回包不含明文" --url https://… \
  --evidence "单测 channel-apps 12 passed"
# --url / --path 挂到紧挨在前的那个 --evidence(每条各最多一个);写在任何 --evidence 之前会报错
# --build 缺省取当前 HEAD 短 sha;做不到就 --status dev_fail / in_progress 并写原因
acc push            # 打印 ArtifactData batch 清单 → 照单调用 → 把结果里每个 doc 的 version 记下:
acc push --done --version selftests/A2-01=1 --version selftests/A2-03=1
```

**version 必须由你手抄**:ArtifactData 落盘的文件不带 version,只有 get / list / batch 的结果文本里有。线上已存在的 doc 再推一次必须带 `if_version`,否则整批被拒。所以:
- 首次发布后第一次推送前,先对五个集合各执行 ArtifactData list(见 §4),`acc pull`,再 `acc push`;
- 每次 batch 成功后立刻 `acc push --done --version <集合>/<id>=<N>…`;
- 推送被拒(version_mismatch,错误里给出当前 version)或 `acc push` 提示「线上已存在但本地不知道 version」→ `acc versions <集合>/<id>=<N>` 记下(必要时先 ArtifactData get 看 version),再 `acc push`;`acc versions` 不带参数可查看已知版本。

禁止:把凭据写进 note / evidence(脚本会拒绝,但别依赖它);没实测就标 dev_pass;用上一轮的截图充数。

## 4. 读判定:不通过回流成修复任务

每次会话开始、每个里程碑开工前、维护者说「判完了」时:
1. 对 selftests / verdicts / signoffs / config / audits 五个集合各调 ArtifactData `list`,`query={"limit":1000}`,`out_dir=<acc_dir>/state/_pull`;结果带 `next_cursor` 时用 `query.cursor` 继续拉直到为空;
2. `acc pull`;
3. `acc failing` → 每条不通过 / 阻塞都是一个修复任务,修好后重新 `acc selftest … --status dev_pass`(状态会回到「开发自测通过」等复验);
4. `acc status` 看四列:开发自测 / 通过 / 不通过 / 证据不足。「证据不足」是 Foreman 核对出的,先看核对原因再补证据。

## 4b. 本地验收台:不经 claude.ai,在项目里直接判

维护者说「打开验收台」「本地验收」或没有 Artifact 地址时:
```bash
acc serve --open            # 127.0.0.1:8765,用默认浏览器打开;Claude 自己看就不加 --open,用 Chrome 打 http://127.0.0.1:8765/
acc serve --by 张三 --port 8800
```
- 页面右上角显示「本地保存」:判定 / 签字 / 配置勾选直接写进 `docs/acceptance/state/*.json` 并进 outbox,`acc status` / `acc gate` 立刻生效,`acc push` 顺手同步到线上验收台。
- 每次刷新都按当前 items.json + state 重新渲染,改条目不用重新 build。
- 本地只能写 verdicts / signoffs / config(维护者三类);selftests 仍走 `acc selftest`。只监听本机,不接受跨站写入。
- 直接双击 board.html 或用普通静态服务打开,右上角是「离线查看」,只能看不能判;要判就起 `acc serve`。
- 本地和线上两边都判过时,`acc pull` 按 `at` 新者胜。

## 5. 里程碑闸门

`acc gate <里程碑>` 为空才能开下一个里程碑。缺口是 P0 未通过或未签字时,**停下来等维护者**,不要自己把条目标通过、不要改 verdicts / signoffs / config(这三个集合只有维护者写)。

## 6. 维护 items.json

- PRD 改了:先改 PRD,再改条目,`acc build && acc publish`(带 url 原地更新)。
- 条目 id 一旦发布过就不改、不复用;作废的条目加 `"priority": "P2"` 并在 desc 开头写「[作废] 原因」。
- `acc validate` 不过不要绕过。迁移旧数据里含「符合预期」等黑名单词时,`acc validate|build --allow-vague` 可放行(只给迁移用,新条目改成可观测措辞);selftest / status / gate 等不受黑名单影响。

## 已知坑

- Chrome 扩展点不进 claude.ai 的 artifact iframe:交互逻辑用 `acc serve` 起的本地验收台验(能真写 state);db 规则用 ArtifactData 的 `as_level` 验。
- board.html 自带 `<meta charset>`,本地直接打开不乱码。
- `acc serve` 刚打开的一瞬间判定按钮是灰的(在探测本地服务),变成「本地保存」后再点;点了没反应就看右上角状态。
- 本地 `state/` 是真相源,Artifact 是同步目标;同一 doc 以 `at` 新者为准。推送前先 pull,避免 if_version 冲突。
- `acc pull` 吸收的是裸文档,只能把 doc 标成「线上已存在、version 未知」;真实 version 要靠 `acc push --done --version` / `acc versions` 从 ArtifactData 结果里抄进来,否则第二次推送必被拒。
