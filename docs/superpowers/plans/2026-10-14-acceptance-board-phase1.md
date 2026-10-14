# acceptance-board 第一期实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 claude-hub 里落地 `acceptance-board` skill：零依赖 Python 生成器 + `acc` 子命令 + 模板 + 通用验收台（含「证据不足」列），任何项目一条命令铺出验收三件套、按条目回写自测、与 Artifact db 同步。不改 Swift。

**Architecture:** 项目里 `docs/acceptance/items.json` 是唯一手写源；`scripts/acceptance/` 下的纯 Python（3.11+ 标准库）模块负责校验（schema）、渲染 md / html（render、board）、本地状态与四列统计（state）、与 Artifact db 的推送包 / 拉取吸收（sync）；`acc` 是 bash 入口转 `cli.py`。SKILL.md 规定 Claude 何时调哪条命令。

**Tech Stack:** Python 3.11+ 标准库（json、argparse、subprocess、unittest、tempfile、datetime、fnmatch），bash，HTML/JS（验收台单文件）。

**Spec:** `docs/superpowers/specs/2026-10-14-acceptance-board-design.md`（含 §9 实施修正）

## Global Constraints

- 只用 Python 标准库；入口 `python3`，要求 ≥ 3.11（`tomllib` 不用，但 `datetime.fromisoformat` 带时区需要 3.11）。
- 条目 id 全局唯一；`milestone` / `module` 必须在登记表里；`steps`、`expect`、`verify` 非空；`expect` 不得含不可观测词（报错黑名单：体验良好、流畅、符合预期、没问题；「正常」只警告不阻断，因为「收发正常」这类在上下文里可观测）。
- 03 / 02 渲染输出与 artux `gen_items.py` 的格式逐字节兼容（标题、legend、顺序句由 `doc` 字段提供）。
- 验收台 html 顶部必须有 `<meta charset="utf-8">`；模板占位符 `{{...}}` 构建后不得残留；注入 JSON 的 `</` 必须转义为 `<\/`。
- 状态文件 `state/*.json` 进 git；`state/_push/`、`state/_pull/` 不进 git（init 写 `.gitignore`）。
- 凭据永不写入 state / items / 证据文本（SKILL.md 明示；`acc selftest` 对 `--note`/`--evidence` 做 `AKIA|sk-|secret=|password=` 粗筛并拒绝）。
- 所有用户可见文案中文；Python 文件 `# -*- coding: utf-8 -*-` 不需要（3.x 默认），但写文件一律 `encoding='utf-8'`。
- 测试命令：`cd ~/Documents/code/claude-hub && python3 -m unittest discover -s scripts/acceptance/tests -v`。

## Review Focus

1. `items.json` 里 `page` 为 `null` 或缺失、`verify` 为字符串而非列表 → 校验要给出条目 id 与字段名，不是 Python 栈。（Task 1 测试覆盖）
2. `acc selftest` 对不存在的条目 id → 拒绝并列出相近 id，不静默创建孤儿 doc。（Task 4 测试覆盖）
3. `acc pull` 吸收的文件两种形状（`{"id","data","version"}` 包装 / 裸 data），且本地 `at` 更新者不被旧的远端覆盖。（Task 5 测试覆盖）
4. 板子状态优先级：verdict > 证据不足 > 开发自测通过 > 开发中 > 未开始；`audits[id].ok === false` 但 selftest 不是 dev_pass 时**不**算证据不足。（Task 3 测试覆盖 JS 逻辑的 Python 镜像 `state.status_of`，并手工 Chrome 验证）
5. `acc gate` 在 `milestones[].after` 缺失时只检查本里程碑；存在时前置未签字要点名。（Task 4 测试覆盖）

## 文件结构

```
scripts/acceptance/
├── acc                      # bash 入口：exec python3 "$(dirname "$0")/cli.py" "$@"
├── cli.py                   # argparse 子命令分发，只做参数解析与打印
├── locate.py                # 找 acceptance 目录：--dir / ACC_DIR / <git root>/docs/acceptance
├── schema.py                # load_items / validate / FORBIDDEN_WORDS / DEFAULT_DOC
├── render.py                # render_03(data) / render_02(data, head)
├── board.py                 # render_board(data, template, state=None)
├── state.py                 # 读写 state/*.json、selftest、counts、failing、gate、status_of
├── sync.py                  # push_manifest / mark_pushed / absorb_pull
├── extract.py               # 读 Foreman ledger → drafts
└── tests/
    ├── fixtures/mini/items.json、02-head.md、expected-03.md、expected-02.md
    ├── test_schema.py  test_render.py  test_board.py  test_state.py  test_sync.py  test_cli.py  test_extract.py
skills/acceptance-board/
├── SKILL.md
└── templates/
    ├── 01-开发规范.template.md
    ├── 02-head.template.md
    ├── items.example.json
    └── board.template.html
```

---

### Task 1: 脚手架 + schema 校验

**Files:**
- Create: `scripts/acceptance/acc`、`scripts/acceptance/cli.py`、`scripts/acceptance/locate.py`、`scripts/acceptance/schema.py`
- Create: `scripts/acceptance/tests/__init__.py`、`scripts/acceptance/tests/fixtures/mini/items.json`、`scripts/acceptance/tests/test_schema.py`

**Interfaces:**
- Produces: `schema.load_items(path: Path) -> dict`（读 JSON，补默认 `doc`、每条 item 补默认 `page=None, evidence=[], files=[], check=None, origin="prd"`）；`schema.validate(data: dict) -> list[str]`（空列表 = 合法；每条错误形如 `A2-01: expect 含不可观测词「正常」`）；`schema.FORBIDDEN_WORDS: list[str]`、`schema.WARN_WORDS = ["正常"]`、`schema.warnings(data) -> list[str]`（只警告）；`validate(data, allow_vague=False)`：`allow_vague=True` 时黑名单命中降为警告（旧数据迁移用）；`locate.acceptance_dir(explicit: str|None) -> Path`。

- [ ] **Step 1: 写 mini fixture**

`scripts/acceptance/tests/fixtures/mini/items.json`：

```json
{
 "version": "1.0",
 "generated_at": "2026-10-14",
 "project": "demo",
 "doc": {
  "title_03": "demo 功能点与验收标准",
  "verify_legend": "**验证方式**:UI = Chrome 打开本地页面实测;接口 = curl 调用;单测 = 仓库测试。",
  "order_note": "开发顺序:M0 → M1;每个里程碑签字后才开下一个。"
 },
 "env": {"ui": "本地 dev server(Chrome 1280 宽)"},
 "modules": [
  {"id": "G", "name": "基座", "desc": "分支与门禁"},
  {"id": "U", "name": "页面 UI", "desc": "逐页 UI 验收(通用标准见 02-UI验收标准.md §1)"}
 ],
 "milestones": [
  {"id": "M0", "name": "地基", "desc": "分支、门禁"},
  {"id": "M1", "name": "首页", "desc": "", "after": ["M0"]}
 ],
 "items": [
  {"id": "G-01", "module": "G", "milestone": "M0", "priority": "P0", "title": "集成分支基于最新 main",
   "desc": "dev 分支 rebase 到 origin/main。", "pre": "无",
   "steps": ["git log 查看分叉点", "跑 npm test"],
   "expect": ["dev 包含 origin/main 最新提交", "npm test 全绿"],
   "verify": ["单测", "接口"], "prd": "开发规范 §1", "page": null,
   "files": ["package.json"], "check": "npm test"},
  {"id": "H-01", "module": "G", "milestone": "M1", "priority": "P1", "title": "首页接口返回列表",
   "desc": "GET /api/home 返回 items 数组。", "pre": "G-01 完成",
   "steps": ["curl /api/home"], "expect": ["HTTP 200", "body.items 为数组"],
   "verify": ["接口"], "prd": "PRD §2", "page": "W01"},
  {"id": "U-W01", "module": "U", "milestone": "M1", "priority": "P0", "title": "W01 首页(新)",
   "desc": "列表、空态、错误态", "pre": "对应功能条目开发完成",
   "steps": ["在本地页面按 02-UI验收标准 §1 逐条检查", "亮 / 暗各过一遍", "按下方预期逐条操作"],
   "expect": ["空态有下一步提示", "出错显示原因并可重试", "满足通用标准 UG-01 ~ UG-20"],
   "verify": ["UI"], "prd": "PRD §4、原型 W01", "page": "W01"}
 ],
 "config": [
  {"id": "C-01", "milestone": "M1", "title": "测试账号 1 个", "desc": "普通用户。"}
 ]
}
```

- [ ] **Step 2: 写失败测试** `scripts/acceptance/tests/test_schema.py`

```python
import json, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema

FIX = Path(__file__).parent / "fixtures" / "mini" / "items.json"

class LoadTests(unittest.TestCase):
    def test_load_fills_defaults(self):
        d = schema.load_items(FIX)
        h = next(i for i in d["items"] if i["id"] == "H-01")
        self.assertEqual(h["files"], [])
        self.assertIsNone(h["check"])
        self.assertEqual(h["origin"], "prd")
        self.assertEqual(h["evidence"], [])
        self.assertEqual(d["doc"]["title_03"], "demo 功能点与验收标准")

    def test_load_default_doc_when_missing(self):
        d = schema.load_items(FIX)
        d.pop("doc")
        d = schema.apply_defaults(d)
        self.assertEqual(d["doc"]["title_03"], "demo 功能点与验收标准")
        self.assertIn("验证方式", d["doc"]["verify_legend"])

class ValidateTests(unittest.TestCase):
    def setUp(self):
        self.d = schema.load_items(FIX)

    def test_fixture_is_valid(self):
        self.assertEqual(schema.validate(self.d), [])

    def test_duplicate_id(self):
        self.d["items"].append(dict(self.d["items"][0]))
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "重复" in e for e in errs), errs)

    def test_unknown_milestone_and_module(self):
        self.d["items"][0]["milestone"] = "M9"
        self.d["items"][1]["module"] = "ZZ"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "milestone" in e and "M9" in e for e in errs), errs)
        self.assertTrue(any("H-01" in e and "module" in e and "ZZ" in e for e in errs), errs)

    def test_empty_steps_expect_verify(self):
        self.d["items"][0]["steps"] = []
        self.d["items"][1]["expect"] = []
        self.d["items"][2]["verify"] = []
        errs = schema.validate(self.d)
        for key, iid in (("steps", "G-01"), ("expect", "H-01"), ("verify", "U-W01")):
            self.assertTrue(any(iid in e and key in e for e in errs), (key, errs))

    def test_forbidden_words_in_expect(self):
        self.d["items"][0]["expect"].append("两类回复都符合预期")
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "不可观测词" in e and "符合预期" in e for e in errs), errs)
        self.assertEqual(schema.validate(self.d, allow_vague=True), [])
        self.assertTrue(any("符合预期" in w for w in schema.warnings(self.d, allow_vague=True)))

    def test_zhengchang_is_warning_not_error(self):
        self.d["items"][0]["expect"].append("bot 收发正常")
        self.assertEqual(schema.validate(self.d), [])
        ws = schema.warnings(self.d)
        self.assertTrue(any("G-01" in w and "正常" in w for w in ws), ws)

    def test_verify_must_be_list(self):
        self.d["items"][0]["verify"] = "单测"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "verify" in e and "列表" in e for e in errs), errs)

    def test_bad_priority(self):
        self.d["items"][0]["priority"] = "P5"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "priority" in e for e in errs), errs)

    def test_config_duplicate_id(self):
        self.d["config"].append(dict(self.d["config"][0]))
        errs = schema.validate(self.d)
        self.assertTrue(any("C-01" in e and "重复" in e for e in errs), errs)

if __name__ == "__main__":
    unittest.main()
```

- [ ] **Step 3: 跑测试确认失败**

Run: `python3 -m unittest discover -s scripts/acceptance/tests -v`
Expected: FAIL / ERROR，`ModuleNotFoundError: No module named 'schema'`

- [ ] **Step 4: 实现 `schema.py`**

```python
"""items.json 的读取、默认值与校验。零依赖。"""
import json, re
from pathlib import Path

PRIORITIES = ("P0", "P1", "P2")
ORIGINS = ("prd", "prototype", "prompt", "plan", "manual", "inferred")
FORBIDDEN_WORDS = ["体验良好", "流畅", "符合预期", "没问题"]
WARN_WORDS = ["正常"]
ITEM_LIST_FIELDS = ("steps", "expect", "verify")

def default_doc(project: str) -> dict:
    return {
        "title_03": f"{project} 功能点与验收标准",
        "verify_legend": "**验证方式**:UI = Chrome 打开目标环境页面实测;接口 = 调用真实接口;"
                         "单测 = 仓库测试;指标 = 评测 / 压测报告;审计 = 审计记录核对。",
        "order_note": "开发顺序:按里程碑依次进行;每个里程碑签字后才开下一个。",
    }

def apply_defaults(data: dict) -> dict:
    data.setdefault("version", "1.0")
    data.setdefault("project", "project")
    doc = default_doc(data["project"]); doc.update(data.get("doc") or {}); data["doc"] = doc
    data.setdefault("env", {}); data.setdefault("modules", []); data.setdefault("milestones", [])
    data.setdefault("items", []); data.setdefault("config", []); data.setdefault("drafts", [])
    for ms in data["milestones"]:
        ms.setdefault("desc", ""); ms.setdefault("after", [])
    for it in data["items"]:
        it.setdefault("page", None); it.setdefault("evidence", []); it.setdefault("files", [])
        it.setdefault("check", None); it.setdefault("origin", "prd"); it.setdefault("pre", "无")
        it.setdefault("prd", "")
    return data

def load_items(path: Path) -> dict:
    with open(path, encoding="utf-8") as f:
        return apply_defaults(json.load(f))

def _vague(data, words):
    out = []
    for it in data["items"]:
        exp = it.get("expect")
        if not isinstance(exp, list): continue
        for e in exp:
            for w in words:
                if re.search(w, e): out.append(f'{it.get("id")}: expect 含不可观测词「{w}」:{e}')
    return out

def warnings(data: dict, allow_vague: bool = False) -> list[str]:
    return _vague(data, WARN_WORDS) + (_vague(data, FORBIDDEN_WORDS) if allow_vague else [])

def validate(data: dict, allow_vague: bool = False) -> list[str]:
    errs: list[str] = []
    mods = {m["id"] for m in data["modules"]}
    mss = {m["id"] for m in data["milestones"]}
    seen: set[str] = set()
    for it in data["items"]:
        iid = it.get("id") or "<无 id>"
        if iid in seen: errs.append(f"{iid}: id 重复")
        seen.add(iid)
        for key in ("title", "desc"):
            if not it.get(key): errs.append(f"{iid}: {key} 为空")
        if it.get("module") not in mods: errs.append(f"{iid}: module「{it.get('module')}」未在 modules 登记")
        if it.get("milestone") not in mss: errs.append(f"{iid}: milestone「{it.get('milestone')}」未在 milestones 登记")
        if it.get("priority") not in PRIORITIES: errs.append(f"{iid}: priority 必须是 P0/P1/P2")
        if it.get("origin") not in ORIGINS: errs.append(f"{iid}: origin 必须是 {'/'.join(ORIGINS)}")
        for key in ITEM_LIST_FIELDS:
            v = it.get(key)
            if not isinstance(v, list): errs.append(f"{iid}: {key} 必须是列表"); continue
            if not v: errs.append(f"{iid}: {key} 为空")
        for key in ("files",):
            if not isinstance(it.get(key), list): errs.append(f"{iid}: {key} 必须是列表")
    cseen: set[str] = set()
    for c in data["config"]:
        cid = c.get("id") or "<无 id>"
        if cid in cseen: errs.append(f"{cid}: 配置待办 id 重复")
        cseen.add(cid)
        if c.get("milestone") not in mss: errs.append(f"{cid}: milestone「{c.get('milestone')}」未在 milestones 登记")
    for ms in data["milestones"]:
        for a in ms.get("after", []):
            if a not in mss: errs.append(f"里程碑 {ms['id']}: after 引用了未登记的 {a}")
    if not allow_vague: errs += _vague(data, FORBIDDEN_WORDS)
    return errs
```

- [ ] **Step 5: 实现 `locate.py`**

```python
"""找到项目的 acceptance 目录。优先级:显式参数 > ACC_DIR > <git 根>/docs/acceptance > ./docs/acceptance。"""
import os, subprocess
from pathlib import Path

def git_root(cwd: Path) -> Path | None:
    try:
        out = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=cwd,
                             capture_output=True, text=True, check=True).stdout.strip()
        return Path(out) if out else None
    except Exception:
        return None

def acceptance_dir(explicit: str | None = None, cwd: Path | None = None) -> Path:
    cwd = cwd or Path.cwd()
    if explicit: return Path(explicit).expanduser().resolve()
    env = os.environ.get("ACC_DIR")
    if env: return Path(env).expanduser().resolve()
    root = git_root(cwd) or cwd
    return (root / "docs" / "acceptance").resolve()
```

- [ ] **Step 6: 写 `acc` 与最小 `cli.py`**

`scripts/acceptance/acc`：
```bash
#!/bin/bash
# acceptance-board 入口。零依赖:只要 python3 ≥ 3.11。
exec python3 "$(cd "$(dirname "$0")" && pwd)/cli.py" "$@"
```
`chmod +x scripts/acceptance/acc`

`scripts/acceptance/cli.py`（本任务只接 `validate`，后续任务逐个加子命令）：
```python
"""acc —— acceptance-board 命令行。只做参数解析与打印,逻辑在各模块。"""
import argparse, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import locate, schema

def cmd_validate(args):
    d = locate.acceptance_dir(args.dir)
    data = schema.load_items(d / "items.json")
    errs = schema.validate(data)
    for e in errs: print("✗", e)
    for w in schema.warnings(data): print("△", w)
    print(f"{'通过' if not errs else '失败'}:{len(data['items'])} 条,{len(errs)} 个问题")
    return 1 if errs else 0

def build_parser():
    p = argparse.ArgumentParser(prog="acc", description="验收台:条目生成、自测回写、同步与闸门")
    p.add_argument("--dir", help="acceptance 目录(默认 <git 根>/docs/acceptance,或 ACC_DIR)")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("validate", help="校验 items.json").set_defaults(fn=cmd_validate)
    return p

def main(argv=None):
    args = build_parser().parse_args(argv)
    return args.fn(args)

if __name__ == "__main__":
    sys.exit(main())
```

- [ ] **Step 7: 跑测试确认通过；手工跑 validate**

Run: `python3 -m unittest discover -s scripts/acceptance/tests -v` → 全部 PASS
Run: `scripts/acceptance/acc --dir scripts/acceptance/tests/fixtures/mini validate` → `通过:3 条,0 个问题`

- [ ] **Step 8: 提交**

```bash
git add scripts/acceptance
git commit -m "feat(acceptance): acc 脚手架 + items.json 校验"
```

---

### Task 2: 渲染 03 / 02 文档（与 gen_items.py 逐字节兼容）

**Files:**
- Create: `scripts/acceptance/render.py`
- Create: `scripts/acceptance/tests/fixtures/mini/02-head.md`、`expected-03.md`、`expected-02.md`、`scripts/acceptance/tests/test_render.py`

**Interfaces:**
- Consumes: `schema.load_items`
- Produces: `render.render_03(data: dict) -> str`、`render.render_02(data: dict, head: str) -> str`。`doc` 可选字段：`json_name`（默认 `items.json`，artux 对照时设 `acceptance-items.json`）、`ui_module`（默认 `U`，逐页标准取该模块的条目）。

- [ ] **Step 1: 写 fixture 文件**

`scripts/acceptance/tests/fixtures/mini/02-head.md`（**文件末尾恰好两个换行**，即 `## 2. 逐页标准` 后一个空行）：

```markdown
# demo UI 输出验收标准

| 项 | 值 |
|---|---|
| 版本 | v1.0(2026-10-14) |
| 验证环境 | 本地 dev server(Chrome 1280 宽) |

---

## 1. 通用标准

| 编号 | 类别 | 标准 | 检查方法 |
|---|---|---|---|
| UG-01 | 状态 | 每个数据区都有 载入中 / 空态 / 出错 三态 | 构造 |

## 2. 逐页标准

```

`scripts/acceptance/tests/fixtures/mini/expected-03.md`（末尾一个换行）：

```markdown
# demo 功能点与验收标准

| 项 | 值 |
|---|---|
| 版本 | v1.0(2026-10-14) |
| 条目数 | 3(P0 2 / P1 1 / P2 0) |
| 机器可读版 | `items.json`(验收台读同一份) |
| 判定方式 | 在线验收台逐条判定:通过 / 不通过 / 阻塞 + 备注;里程碑签字 |

**优先级**:P0 = 里程碑签字前必须通过;P1 = 应通过,不通过需写明理由与补做时间;P2 = 可延后到下一里程碑。
**验证方式**:UI = Chrome 打开本地页面实测;接口 = curl 调用;单测 = 仓库测试。

## 里程碑总览

| 里程碑 | 名称 | 条目数 | P0 |
|---|---|---|---|
| M0 | 地基 | 1 | 1 |
| M1 | 首页 | 2 | 1 |

开发顺序:M0 → M1;每个里程碑签字后才开下一个。

## G 基座

分支与门禁

### G-01 集成分支基于最新 main

`M0` · `P0` · 单测 / 接口 · 依据:开发规范 §1

dev 分支 rebase 到 origin/main。

- **前置**:无
- **步骤**:
  1. git log 查看分叉点
  2. 跑 npm test
- **预期**:
  - dev 包含 origin/main 最新提交
  - npm test 全绿

### H-01 首页接口返回列表

`M1` · `P1` · 接口 · 依据:PRD §2 · 页面 W01

GET /api/home 返回 items 数组。

- **前置**:G-01 完成
- **步骤**:
  1. curl /api/home
- **预期**:
  - HTTP 200
  - body.items 为数组

## U 页面 UI

逐页 UI 验收(通用标准见 02-UI验收标准.md §1)

### U-W01 W01 首页(新)

`M1` · `P0` · UI · 依据:PRD §4、原型 W01 · 页面 W01

列表、空态、错误态

- **前置**:对应功能条目开发完成
- **步骤**:
  1. 在本地页面按 02-UI验收标准 §1 逐条检查
  2. 亮 / 暗各过一遍
  3. 按下方预期逐条操作
- **预期**:
  - 空态有下一步提示
  - 出错显示原因并可重试
  - 满足通用标准 UG-01 ~ UG-20

## 配置待办(需维护者提供)

| 编号 | 需要时点 | 事项 | 说明 |
|---|---|---|---|
| C-01 | M1 | 测试账号 1 个 | 普通用户。 |
```

`scripts/acceptance/tests/fixtures/mini/expected-02.md` = 上面 02-head.md 全文 + 下面这段（末尾一个换行）：

```markdown
### W01 首页(新)(`U-W01`,M1)

**内容**:列表、空态、错误态

**页面专项标准**:
- 空态有下一步提示
- 出错显示原因并可重试

**关联功能条目**:H-01
```

- [ ] **Step 2: 写失败测试** `scripts/acceptance/tests/test_render.py`

```python
import sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, render

FIX = Path(__file__).parent / "fixtures" / "mini"

def read(name): return (FIX / name).read_text(encoding="utf-8")

class RenderTests(unittest.TestCase):
    def setUp(self): self.d = schema.load_items(FIX / "items.json")

    def test_03_matches_expected_bytewise(self):
        self.assertEqual(render.render_03(self.d), read("expected-03.md"))

    def test_02_matches_expected_bytewise(self):
        self.assertEqual(render.render_02(self.d, read("02-head.md")), read("expected-02.md"))

    def test_03_uses_json_name_override(self):
        self.d["doc"]["json_name"] = "acceptance-items.json"
        self.assertIn("| 机器可读版 | `acceptance-items.json`(验收台读同一份) |", render.render_03(self.d))

    def test_02_drops_generic_standard_line_only(self):
        out = render.render_02(self.d, "")
        self.assertNotIn("满足通用标准", out)
        self.assertIn("- 出错显示原因并可重试", out)

    def test_02_without_page_items_is_just_head(self):
        self.d["items"] = [i for i in self.d["items"] if i["module"] != "U"]
        self.assertEqual(render.render_02(self.d, "HEAD\n\n"), "HEAD\n\n")

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 3: 跑测试确认失败**

Run: `python3 -m unittest scripts.acceptance.tests.test_render 2>&1 | tail -3` 或 discover
Expected: `ModuleNotFoundError: No module named 'render'`

- [ ] **Step 4: 实现 `render.py`**

```python
"""把 items.json 渲染成 03-功能点与验收标准.md 和 02-UI验收标准.md 的逐页部分。
格式刻意与 artux gen_items.py 逐字节一致(第一个真实用例要能对照)。"""

def _p(items, pri): return sum(i["priority"] == pri for i in items)

def render_03(data: dict) -> str:
    items, doc = data["items"], data["doc"]
    L = [f'# {doc["title_03"]}', '',
         '| 项 | 值 |', '|---|---|', f'| 版本 | v{data["version"]}({data["generated_at"]}) |',
         f'| 条目数 | {len(items)}(P0 {_p(items,"P0")} / P1 {_p(items,"P1")} / P2 {_p(items,"P2")}) |',
         f'| 机器可读版 | `{doc.get("json_name", "items.json")}`(验收台读同一份) |',
         '| 判定方式 | 在线验收台逐条判定:通过 / 不通过 / 阻塞 + 备注;里程碑签字 |', '',
         '**优先级**:P0 = 里程碑签字前必须通过;P1 = 应通过,不通过需写明理由与补做时间;P2 = 可延后到下一里程碑。',
         doc["verify_legend"], '',
         '## 里程碑总览', '', '| 里程碑 | 名称 | 条目数 | P0 |', '|---|---|---|---|']
    for ms in data["milestones"]:
        its = [i for i in items if i["milestone"] == ms["id"]]
        L.append(f'| {ms["id"]} | {ms["name"]} | {len(its)} | {_p(its,"P0")} |')
    L += ['', doc["order_note"], '']
    for m in data["modules"]:
        its = [i for i in items if i["module"] == m["id"]]
        L += [f'## {m["id"]} {m["name"]}', '', m.get("desc", ""), '']
        for i in its:
            head = f'`{i["milestone"]}` · `{i["priority"]}` · {" / ".join(i["verify"])} · 依据:{i["prd"]}'
            if i.get("page"): head += f' · 页面 {i["page"]}'
            L += [f'### {i["id"]} {i["title"]}', '', head, '', i["desc"], '',
                  f'- **前置**:{i["pre"]}', '- **步骤**:']
            L += [f'  {n}. {s}' for n, s in enumerate(i["steps"], 1)]
            L += ['- **预期**:'] + [f'  - {e}' for e in i["expect"]] + ['']
    L += ['## 配置待办(需维护者提供)', '', '| 编号 | 需要时点 | 事项 | 说明 |', '|---|---|---|---|']
    for c in data["config"]:
        L.append(f'| {c["id"]} | {c["milestone"]} | {c["title"]} | {c["desc"]} |')
    return '\n'.join(L) + '\n'

def render_02(data: dict, head: str) -> str:
    ui = data["doc"].get("ui_module", "U")
    items = data["items"]
    P = []
    for i in [x for x in items if x["module"] == ui and x.get("page")]:
        title = i["title"].split(" ", 1)[1] if " " in i["title"] else i["title"]
        P += [f'### {i["page"]} {title}(`{i["id"]}`,{i["milestone"]})', '',
              f'**内容**:{i["desc"]}', '', '**页面专项标准**:']
        P += [f'- {e}' for e in i["expect"] if not e.startswith('满足通用标准')]
        rel = [x["id"] for x in items if x.get("page") == i["page"] and x["module"] != ui]
        if rel: P += ['', f'**关联功能条目**:{"、".join(rel)}']
        P += ['']
    return head + '\n'.join(P)
```

- [ ] **Step 5: 跑测试确认通过**

Run: `python3 -m unittest discover -s scripts/acceptance/tests -v` → 全部 PASS。失败时先 `diff <(python3 -c ...) expected-03.md` 看是 fixture 还是渲染的问题；fixture 里的全角标点必须与上面一致（`(`、`)`、`:`、`;` 均为全角，`·` 为 U+00B7）。

- [ ] **Step 6: 提交**

```bash
git add scripts/acceptance/render.py scripts/acceptance/tests
git commit -m "feat(acceptance): 渲染 03/02 文档,格式与 artux 生成器逐字节兼容"
```

---

### Task 3: 通用验收台模板 + `board.py`

**Files:**
- Create: `skills/acceptance-board/templates/board.template.html`（从 `/Users/lizi/Documents/方案/artux升级/开发验收计划/_build/board-template.html` 复制后按下面清单改）
- Create: `scripts/acceptance/board.py`、`scripts/acceptance/tests/test_board.py`

**Interfaces:**
- Consumes: `schema.load_items`
- Produces: `board.render_board(data: dict, template: str, state: dict | None = None) -> str`；`board.TEMPLATE_PATH: Path`（指向 skills 下模板）；`board.placeholders(data) -> dict[str,str]`。`state` 形状 `{"verdicts":{}, "selftests":{}, "signoffs":{}, "config":{}, "audits":{}}`。

- [ ] **Step 1: 复制模板并做以下精确替换**（用 Edit 工具逐条做，替换后 `grep -c 'artux\|v3tab\|云验证机\|云机' board.template.html` 必须为 0）

1. 文件最前面插入一行：`<meta charset="utf-8">`
2. `<title>artux v3 验收台</title>` → `<title>{{TITLE}}</title>`
3. `<h1>artux v3 验收台</h1>` → `<h1>{{TITLE}}</h1>`
4. `<div class="sub">组织化 · 独立通道 · 协作 · 企业知识库 · 记忆联动 —— 逐条判定、按里程碑签字</div>` → `<div class="sub">{{SUBTITLE}}</div>`
5. 两处 `'v3tab'` → `'{{STORAGE_KEY}}tab'`
6. 「怎么验收」页签四行改为（整块替换 `<ul>…</ul>`）：
```html
      <ul>
        <li><b>开发自测通过</b>(紫色)的条目表示开发方已在 {{ENV_UI}} 上按步骤自测、证据已贴在详情里,等你判定。</li>
        <li><b>证据不足</b>(品红)表示开发方标了自测通过,但 Vibe Foreman 核对发现证据对不上:文件不存在、diff 没碰到相关文件、或自测的 build 之后代码又改了。先看核对原因再判定。</li>
        <li>点开条目,按「步骤」在 {{ENV_UI}} 里操作,对照「预期」逐条看;然后点 <b>通过 / 不通过 / 阻塞</b>,不通过请在备注里写看到了什么。</li>
        <li>你的判定实时保存,开发方会拉取;不通过的条目会成为下一轮修复任务,修好后自测记录更新,状态回到「开发自测通过」等你复验。</li>
        <li>一个里程碑的 P0 条目全部通过后,在「里程碑签字」页签字,下一个里程碑才开工。</li>
        <li>需要你提供的账号、凭据、文档、设定在「配置待办」页;凭据请只在目标系统录入,不要写在这里。</li>
        <li>完整文字版见项目 acceptance 目录的 01-开发规范 / 02-UI验收标准 / 03-功能点与验收标准。</li>
      </ul>
```
7. 详情里 `尚无开发自测记录。开发完成并在云验证机自测后,证据会出现在这里。` → `尚无开发自测记录。开发完成并在 {{ENV_UI}} 自测后,证据会出现在这里。`
8. CSS `:root{` 块里 `--info:#0284C7; --info-soft:#E0F2FE;` 后追加 ` --weak:#C026D3; --weak-soft:#FAE8FF;`；两个暗色块里 `--info:#38BDF8; --info-soft:#082F49;` 后追加 ` --weak:#E879F9; --weak-soft:#4A044E;`
9. `.s-pass{background:var(--ok)} .s-fail{background:var(--bad)} .s-block{background:var(--warn)}` 后追加 ` .s-weak{background:var(--weak)}`；`.p-pass{…} .p-fail{…} .p-block{…}` 那行后追加 ` .p-weak{background:var(--weak-soft);color:var(--weak)}`
10. `ST` 对象在 `ready:{…}` 后加 `weak:{t:'证据不足',c:'weak'},`；`ORDER` 改为 `['none','dev','ready','weak','pass','fail','block']`
11. `const S = { verdicts:{}, selftests:{}, signoffs:{}, config:{}, sel:null,` → `const S = { verdicts:{}, selftests:{}, signoffs:{}, config:{}, audits:{}, sel:null,`
12. `status` 函数整体替换为：
```js
function status(id){
  const v=S.verdicts[id]; if(v&&v.status&&v.status!=='pending') return v.status;
  const s=S.selftests[id];
  if(s){ if(s.status==='dev_pass'){const a=S.audits[id]; return (a&&a.ok===false)?'weak':'ready'} if(s.status)return'dev'; }
  return 'none';
}
```
13. `renderDetail` 里 `const ev=t?…:…;` 这条语句之后插入：
```js
  const au=S.audits[i.id];
  const auHtml=au?`<div class="box" style="border-color:var(--${au.ok?'ok':'weak'})"><h4 style="margin:0;font-size:12.5px;color:var(--${au.ok?'ok':'weak'})">Vibe Foreman 核对 · ${au.ok?'通过':'证据不足'}${au.head?` · <span class="mono">${esc(au.head)}</span>`:''} · ${fmt(au.at)}</h4>${(au.reasons||[]).map(r=>`<div>· ${esc(r)}</div>`).join('')}</div>`:'';
```
并把 `<div class="sec"><h4>开发自测记录</h4>${ev}</div>` 改为 `<div class="sec"><h4>开发自测记录</h4>${ev}${auHtml}</div>`
14. `const DATA = /*__DATA__*/null;` 后加一行 `const PRELOAD = /*__STATE__*/null;`
15. `init` 里 `renderAll();` 第一次出现之前插入 `if(PRELOAD){for(const k of ['verdicts','selftests','signoffs','config','audits'])if(PRELOAD[k])S[k]=PRELOAD[k];}`
16. `sub('verdicts','verdicts');sub('selftests','selftests');sub('signoffs','signoffs');sub('config','config');` 末尾追加 `sub('audits','audits');`

- [ ] **Step 2: 写失败测试** `scripts/acceptance/tests/test_board.py`

```python
import json, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, board

FIX = Path(__file__).parent / "fixtures" / "mini"

class BoardTests(unittest.TestCase):
    def setUp(self):
        self.d = schema.load_items(FIX / "items.json")
        self.t = board.TEMPLATE_PATH.read_text(encoding="utf-8")

    def test_template_has_required_markers(self):
        for s in ("{{TITLE}}", "{{SUBTITLE}}", "{{STORAGE_KEY}}", "{{ENV_UI}}", "/*__DATA__*/null",
                  "/*__STATE__*/null", "weak:{t:'证据不足'", "sub('audits','audits')", "S.audits[i.id]"):
            self.assertIn(s, self.t, s)
        self.assertTrue(self.t.startswith('<meta charset="utf-8">'))
        for bad in ("artux", "v3tab", "云验证机", "云机"):
            self.assertNotIn(bad, self.t, bad)

    def test_render_replaces_everything(self):
        out = board.render_board(self.d, self.t)
        self.assertNotIn("{{", out)
        self.assertIn("<title>demo 验收台</title>", out)
        self.assertIn("'demotab'", out)
        self.assertIn("本地 dev server(Chrome 1280 宽)", out)
        self.assertIn('"id":"G-01"', out)
        self.assertIn("const PRELOAD = null;", out)

    def test_render_escapes_closing_tags_in_data(self):
        self.d["items"][0]["desc"] = "含 </script> 的描述"
        out = board.render_board(self.d, self.t)
        self.assertIn("<\\/script> 的描述", out)
        self.assertNotIn("含 </script>", out)

    def test_render_with_state_preloads(self):
        st = {"selftests": {"G-01": {"status": "dev_pass"}}, "audits": {"G-01": {"ok": False, "reasons": ["diff 未触及"]}}}
        out = board.render_board(self.d, self.t, state=st)
        self.assertIn('"audits":{"G-01":{"ok":false', out)
        self.assertNotIn("const PRELOAD = null;", out)

    def test_storage_key_is_slug(self):
        self.d["project"] = "My Proj/v3"
        self.assertEqual(board.placeholders(self.d)["STORAGE_KEY"], "my-proj-v3")

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 3: 跑测试确认失败**

Run: `python3 -m unittest discover -s scripts/acceptance/tests -v` → `test_board` 报 `No module named 'board'`

- [ ] **Step 4: 实现 `board.py`**

```python
"""items.json + 模板 → 验收台 html。可选把本地 state 预载进去(离线查看 / 本机自测)。"""
import json, re
from pathlib import Path

TEMPLATE_PATH = Path(__file__).resolve().parents[2] / "skills" / "acceptance-board" / "templates" / "board.template.html"
STATE_KEYS = ("verdicts", "selftests", "signoffs", "config", "audits")

def _js(obj) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).replace("</", "<\\/")

def slug(s: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-") or "board"

def placeholders(data: dict) -> dict:
    doc, env = data["doc"], data.get("env", {})
    return {
        "TITLE": f'{data["project"]} 验收台',
        "SUBTITLE": doc.get("subtitle", "逐条判定、按里程碑签字"),
        "STORAGE_KEY": slug(data["project"]),
        "ENV_UI": env.get("ui") or "目标环境",
    }

def render_board(data: dict, template: str, state: dict | None = None) -> str:
    out = template
    for k, v in placeholders(data).items():
        out = out.replace("{{" + k + "}}", v)
    out = out.replace("/*__DATA__*/null", _js(data), 1)
    pre = {k: (state or {}).get(k, {}) for k in STATE_KEYS} if state else None
    out = out.replace("/*__STATE__*/null", _js(pre) if pre else "null", 1)
    left = re.findall(r"\{\{[A-Z_]+\}\}", out)
    if left: raise ValueError(f"模板占位符未替换:{sorted(set(left))}")
    return out
```

- [ ] **Step 5: 跑测试确认通过**

Run: `python3 -m unittest discover -s scripts/acceptance/tests -v` → 全部 PASS

- [ ] **Step 6: 提交**

```bash
git add skills/acceptance-board/templates/board.template.html scripts/acceptance/board.py scripts/acceptance/tests/test_board.py
git commit -m "feat(acceptance): 通用验收台模板(证据不足列 + audits + 离线预载) + board.py"
```

---

### Task 4: 本地状态 `state.py`（selftest / 四列统计 / failing / gate）

**Files:**
- Create: `scripts/acceptance/state.py`、`scripts/acceptance/tests/test_state.py`

**Interfaces:**
- Consumes: `schema.load_items`
- Produces:
  - `state.COLLECTIONS = ("selftests","verdicts","signoffs","config","audits")`
  - `state.load(acc_dir: Path, name: str) -> dict`、`state.save(acc_dir, name, docs: dict)`（文件 `state/<name>.json`，顶层 `{doc_id: doc}`，`indent=1, ensure_ascii=False, sort_keys=True`，缺文件返回 `{}`）
  - `state.now() -> str`（本地时区 ISO 秒级）
  - `state.record_selftest(acc_dir, data, item_id, status, build, note, evidence: list[dict], by="dev") -> dict`（写 selftests + 追加 outbox；id 不存在抛 `KeyError`，消息含相近 id；status 必须 dev_pass/dev_fail/in_progress；note/evidence 命中密钥模式抛 `ValueError`）
  - `state.outbox_add(acc_dir, collection, doc_id)` / `state.outbox(acc_dir) -> list[dict]` / `state.outbox_clear(acc_dir)`（文件 `state/outbox.json`，列表 `[{"collection","doc_id"}]` 去重）
  - `state.status_of(item_id, st: dict) -> str`（镜像板子 JS：`pass|fail|block|weak|ready|dev|none`）
  - `state.counts(data, st, milestone=None) -> dict`（键 `total, dev_pass, pass, fail, block, weak, in_progress, none`）
  - `state.failing(data, st) -> list[dict]`（verdict 为 fail/block 的条目，带 note）
  - `state.gate(data, st, milestone) -> list[str]`（空 = 可放行；否则每条缺口一句话）
  - `state.load_all(acc_dir) -> dict`（五个集合）

- [ ] **Step 1: 写失败测试** `scripts/acceptance/tests/test_state.py`

```python
import json, shutil, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, state

FIX = Path(__file__).parent / "fixtures" / "mini"

class StateBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); shutil.copy(FIX / "items.json", self.tmp / "items.json")
        self.d = schema.load_items(self.tmp / "items.json")
    def tearDown(self): shutil.rmtree(self.tmp)

class SelftestTests(StateBase):
    def test_record_writes_file_and_outbox(self):
        doc = state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc1234", "跑过了",
                                    [{"text": "npm test 12 passed"}])
        self.assertEqual(doc["status"], "dev_pass"); self.assertEqual(doc["by"], "dev"); self.assertIn("at", doc)
        on_disk = json.loads((self.tmp / "state" / "selftests.json").read_text(encoding="utf-8"))
        self.assertEqual(on_disk["G-01"]["build"], "abc1234")
        self.assertEqual(state.outbox(self.tmp), [{"collection": "selftests", "doc_id": "G-01"}])

    def test_record_twice_dedups_outbox(self):
        for _ in range(2):
            state.record_selftest(self.tmp, self.d, "G-01", "in_progress", "a", "", [])
        self.assertEqual(len(state.outbox(self.tmp)), 1)

    def test_unknown_id_suggests_near(self):
        with self.assertRaises(KeyError) as cm:
            state.record_selftest(self.tmp, self.d, "G-1", "dev_pass", "a", "", [])
        self.assertIn("G-01", str(cm.exception))
        self.assertFalse((self.tmp / "state" / "selftests.json").exists())

    def test_bad_status(self):
        with self.assertRaises(ValueError): state.record_selftest(self.tmp, self.d, "G-01", "passed", "a", "", [])

    def test_secret_like_text_rejected(self):
        for bad in ("token sk-abcdef0123456789", "AKIAABCDEFGHIJKLMNOP", "password=hunter2"):
            with self.assertRaises(ValueError, msg=bad):
                state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", bad, [])
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", [{"text": "secret=xyz"}])

class StatusTests(StateBase):
    def st(self, **k):
        base = {c: {} for c in state.COLLECTIONS}; base.update(k); return base
    def test_precedence(self):
        self.assertEqual(state.status_of("G-01", self.st()), "none")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "in_progress"}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_fail"}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}})), "ready")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}},
                                                           audits={"G-01": {"ok": False}})), "weak")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "in_progress"}},
                                                           audits={"G-01": {"ok": False}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}},
                                                           audits={"G-01": {"ok": False}},
                                                           verdicts={"G-01": {"status": "pass"}})), "pass")
        self.assertEqual(state.status_of("G-01", self.st(verdicts={"G-01": {"status": "pending"}})), "none")

    def test_counts_four_columns(self):
        st = self.st(selftests={"G-01": {"status": "dev_pass"}, "H-01": {"status": "dev_pass"}, "U-W01": {"status": "in_progress"}},
                     audits={"H-01": {"ok": False}}, verdicts={"G-01": {"status": "pass"}})
        c = state.counts(self.d, st)
        self.assertEqual((c["total"], c["dev_pass"], c["pass"], c["fail"], c["weak"], c["in_progress"]), (3, 2, 1, 0, 1, 1))
        self.assertEqual(state.counts(self.d, st, milestone="M1")["total"], 2)

    def test_failing_lists_fail_and_block(self):
        st = self.st(verdicts={"G-01": {"status": "fail", "note": "第 2 步没过"}, "H-01": {"status": "block"}})
        ids = [f["id"] for f in state.failing(self.d, st)]
        self.assertEqual(ids, ["G-01", "H-01"])
        self.assertEqual(state.failing(self.d, st)[0]["note"], "第 2 步没过")

class GateTests(StateBase):
    def st(self, **k):
        base = {c: {} for c in state.COLLECTIONS}; base.update(k); return base
    def test_gate_lists_missing_p0_and_signoff(self):
        gaps = state.gate(self.d, self.st(), "M1")
        self.assertTrue(any("U-W01" in g for g in gaps)); self.assertTrue(any("签字" in g for g in gaps))
        self.assertFalse(any("H-01" in g for g in gaps))  # P1 不是闸门条件
        self.assertTrue(any("M0" in g and "签字" in g for g in gaps))  # after 前置
    def test_gate_passes(self):
        st = self.st(verdicts={"U-W01": {"status": "pass"}}, signoffs={"M1": {"signed": True}, "M0": {"signed": True}})
        self.assertEqual(state.gate(self.d, st, "M1"), [])
    def test_gate_unknown_milestone(self):
        self.assertTrue(any("未登记" in g for g in state.gate(self.d, self.st(), "M9")))

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 2: 跑测试确认失败** → `No module named 'state'`

- [ ] **Step 3: 实现 `state.py`**

```python
"""本地状态:state/<collection>.json 是真相源,Artifact db 是同步目标。"""
import difflib, json, re
from datetime import datetime
from pathlib import Path

COLLECTIONS = ("selftests", "verdicts", "signoffs", "config", "audits")
SELFTEST_STATUSES = ("dev_pass", "dev_fail", "in_progress")
SECRET_PATTERNS = [re.compile(p) for p in (r"\bsk-[A-Za-z0-9]{8,}", r"\bAKIA[0-9A-Z]{16}\b",
                                           r"(?i)\b(secret|password|passwd|token|api[_-]?key)\s*[=:]\s*\S+")]

def now() -> str: return datetime.now().astimezone().isoformat(timespec="seconds")

def _path(acc_dir: Path, name: str) -> Path: return Path(acc_dir) / "state" / f"{name}.json"

def load(acc_dir, name) -> dict:
    p = _path(acc_dir, name)
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else ({} if name != "outbox" else [])

def save(acc_dir, name, docs):
    p = _path(acc_dir, name); p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(docs, ensure_ascii=False, indent=1, sort_keys=True) + "\n", encoding="utf-8")

def load_all(acc_dir) -> dict: return {c: load(acc_dir, c) for c in COLLECTIONS}

def outbox(acc_dir) -> list: return load(acc_dir, "outbox")
def outbox_clear(acc_dir): save(acc_dir, "outbox", [])
def outbox_add(acc_dir, collection, doc_id):
    ob = outbox(acc_dir); entry = {"collection": collection, "doc_id": doc_id}
    if entry not in ob: ob.append(entry); save(acc_dir, "outbox", ob)

def screen_secrets(*texts):
    for t in texts:
        for pat in SECRET_PATTERNS:
            if t and pat.search(t): raise ValueError(f"文本疑似含密钥({pat.pattern}),拒绝写入:{t[:40]}…")

def record_selftest(acc_dir, data, item_id, status, build, note, evidence, by="dev") -> dict:
    ids = [i["id"] for i in data["items"]]
    if item_id not in ids:
        near = difflib.get_close_matches(item_id, ids, n=3, cutoff=0.5)
        raise KeyError(f"条目 {item_id} 不存在" + (f",相近:{'、'.join(near)}" if near else ""))
    if status not in SELFTEST_STATUSES: raise ValueError(f"status 必须是 {'/'.join(SELFTEST_STATUSES)}")
    screen_secrets(note, *[e.get("text", "") for e in evidence], *[e.get("url", "") for e in evidence])
    doc = {"status": status, "build": build or "", "note": note or "", "evidence": evidence, "at": now(), "by": by}
    docs = load(acc_dir, "selftests"); docs[item_id] = doc; save(acc_dir, "selftests", docs)
    outbox_add(acc_dir, "selftests", item_id)
    return doc

def status_of(item_id, st) -> str:
    v = st.get("verdicts", {}).get(item_id)
    if v and v.get("status") and v["status"] != "pending": return v["status"]
    s = st.get("selftests", {}).get(item_id)
    if s and s.get("status"):
        if s["status"] == "dev_pass":
            a = st.get("audits", {}).get(item_id)
            return "weak" if (a and a.get("ok") is False) else "ready"
        return "dev"
    return "none"

def counts(data, st, milestone=None) -> dict:
    items = [i for i in data["items"] if milestone is None or i["milestone"] == milestone]
    c = dict(total=len(items), dev_pass=0, in_progress=0, none=0, pass_=0, fail=0, block=0, weak=0)
    for i in items:
        s = st.get("selftests", {}).get(i["id"], {}).get("status")
        if s == "dev_pass": c["dev_pass"] += 1
        elif s in ("in_progress", "dev_fail"): c["in_progress"] += 1
        else: c["none"] += 1
        stt = status_of(i["id"], st)
        if stt == "pass": c["pass_"] += 1
        elif stt in ("fail", "block"): c[stt] += 1
        elif stt == "weak": c["weak"] += 1
    c["pass"] = c.pop("pass_")
    return c

def failing(data, st) -> list:
    out = []
    for i in data["items"]:
        v = st.get("verdicts", {}).get(i["id"], {})
        if v.get("status") in ("fail", "block"):
            out.append({"id": i["id"], "title": i["title"], "status": v["status"], "note": v.get("note", ""), "milestone": i["milestone"]})
    return out

def gate(data, st, milestone) -> list:
    ms = next((m for m in data["milestones"] if m["id"] == milestone), None)
    if not ms: return [f"里程碑 {milestone} 未登记"]
    gaps = []
    for a in ms.get("after", []):
        if not st.get("signoffs", {}).get(a, {}).get("signed"): gaps.append(f"前置里程碑 {a} 尚未签字")
    for i in data["items"]:
        if i["milestone"] == milestone and i["priority"] == "P0" and status_of(i["id"], st) != "pass":
            gaps.append(f"P0 条目 {i['id']}「{i['title']}」当前状态 {status_of(i['id'], st)},未通过")
    if not st.get("signoffs", {}).get(milestone, {}).get("signed"): gaps.append(f"里程碑 {milestone} 尚未签字")
    return gaps
```

- [ ] **Step 4: 跑测试确认通过** → 全部 PASS

- [ ] **Step 5: 提交**

```bash
git add scripts/acceptance/state.py scripts/acceptance/tests/test_state.py
git commit -m "feat(acceptance): 本地状态 —— 自测回写、outbox、四列统计、failing、gate"
```

---

### Task 5: 与 Artifact db 的桥 `sync.py`（push 清单 / pull 吸收）

**Files:**
- Create: `scripts/acceptance/sync.py`、`scripts/acceptance/tests/test_sync.py`

**Interfaces:**
- Consumes: `state.load / save / outbox / outbox_clear / now`
- Produces:
  - `sync.versions(acc_dir) -> dict`（`state/_versions.json`，键 `"<collection>/<doc_id>"` → int）
  - `sync.push_manifest(acc_dir) -> list[dict]`：按 outbox 把每个 doc 写到 `state/_push/<collection>/<doc_id>.json`，返回 `[{"op":"set","collection","doc_id","file_path"(绝对路径), "if_version"(有则带)}]`，outbox 为空返回 `[]`
  - `sync.chunks(writes, size=50) -> list[list]`
  - `sync.mark_pushed(acc_dir)`：清 outbox、删 `_push/`
  - `sync.absorb_pull(acc_dir, pull_dir: Path) -> dict`：读 `pull_dir/<collection>/<doc_id>.json`（两种形状：`{"id","data","version",...}` 包装或裸 data），`at` 新者为准写回本地集合，记录 version，删掉已吸收文件；返回 `{collection: {"updated": n, "kept": n}}`
  - `sync.newer(remote: dict, local: dict | None) -> bool`

- [ ] **Step 1: 写失败测试** `scripts/acceptance/tests/test_sync.py`

```python
import json, shutil, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, state, sync

FIX = Path(__file__).parent / "fixtures" / "mini"

class SyncBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); shutil.copy(FIX / "items.json", self.tmp / "items.json")
        self.d = schema.load_items(self.tmp / "items.json")
    def tearDown(self): shutil.rmtree(self.tmp)

class PushTests(SyncBase):
    def test_empty_outbox(self):
        self.assertEqual(sync.push_manifest(self.tmp), [])
    def test_manifest_writes_files_and_versions(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        sync.save_versions(self.tmp, {"selftests/G-01": 2})
        m = sync.push_manifest(self.tmp)
        self.assertEqual(len(m), 1); w = m[0]
        self.assertEqual((w["op"], w["collection"], w["doc_id"], w["if_version"]), ("set", "selftests", "G-01", 2))
        self.assertTrue(Path(w["file_path"]).is_absolute())
        body = json.loads(Path(w["file_path"]).read_text(encoding="utf-8"))
        self.assertEqual(body["status"], "dev_pass"); self.assertNotIn("id", body)
    def test_manifest_without_version_omits_key(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        self.assertNotIn("if_version", sync.push_manifest(self.tmp)[0])
    def test_chunks(self):
        self.assertEqual([len(c) for c in sync.chunks(list(range(120)), 50)], [50, 50, 20])
    def test_mark_pushed(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        sync.push_manifest(self.tmp); sync.mark_pushed(self.tmp)
        self.assertEqual(state.outbox(self.tmp), []); self.assertFalse((self.tmp / "state" / "_push").exists())

class PullTests(SyncBase):
    def put(self, coll, did, obj):
        p = self.tmp / "state" / "_pull" / coll; p.mkdir(parents=True, exist_ok=True)
        (p / f"{did}.json").write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")
    def test_absorb_wrapped_and_bare(self):
        self.put("verdicts", "G-01", {"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 3})
        self.put("signoffs", "M0", {"signed": True, "at": "2026-10-14T20:01:00+08:00"})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertEqual(r["verdicts"]["updated"], 1); self.assertEqual(r["signoffs"]["updated"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "pass")
        self.assertEqual(sync.versions(self.tmp)["verdicts/G-01"], 3)
        self.assertFalse((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
    def test_local_newer_is_kept(self):
        state.save(self.tmp, "verdicts", {"G-01": {"status": "fail", "at": "2026-10-14T22:00:00+08:00"}})
        self.put("verdicts", "G-01", {"data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 5})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertEqual(r["verdicts"]["kept"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "fail")
        self.assertEqual(sync.versions(self.tmp)["verdicts/G-01"], 5)  # 版本仍记,下次 push 要用
    def test_remote_without_at_only_fills_missing(self):
        self.put("config", "C-01", {"provided": True})
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")["config"]["updated"], 1)
        state.save(self.tmp, "config", {"C-01": {"provided": False, "at": "2026-10-14T20:00:00+08:00"}})
        self.put("config", "C-01", {"provided": True})
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")["config"]["kept"], 1)
    def test_unknown_collection_ignored(self):
        self.put("junk", "x", {"a": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("junk", r)
    def test_missing_pull_dir(self):
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "nope"), {})

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 2: 跑测试确认失败** → `No module named 'sync'`

- [ ] **Step 3: 实现 `sync.py`**

```python
"""本地 state ↔ Artifact db。本模块不联网:只产推送清单、吸收拉取结果;真正的读写由 Claude 用 ArtifactData 工具执行。"""
import json, shutil
from datetime import datetime
from pathlib import Path
import state

def _vpath(acc_dir): return Path(acc_dir) / "state" / "_versions.json"
def versions(acc_dir) -> dict:
    p = _vpath(acc_dir); return json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}
def save_versions(acc_dir, v: dict):
    p = _vpath(acc_dir); p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(v, indent=1, sort_keys=True) + "\n", encoding="utf-8")

def push_manifest(acc_dir) -> list:
    acc_dir = Path(acc_dir); ob = state.outbox(acc_dir)
    if not ob: return []
    vers = versions(acc_dir); out = []
    for e in ob:
        docs = state.load(acc_dir, e["collection"]); doc = docs.get(e["doc_id"])
        if doc is None: continue
        p = acc_dir / "state" / "_push" / e["collection"] / f'{e["doc_id"]}.json'
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        w = {"op": "set", "collection": e["collection"], "doc_id": e["doc_id"], "file_path": str(p.resolve())}
        key = f'{e["collection"]}/{e["doc_id"]}'
        if key in vers: w["if_version"] = vers[key]
        out.append(w)
    return out

def chunks(xs, size=50): return [xs[i:i + size] for i in range(0, len(xs), size)]

def mark_pushed(acc_dir):
    acc_dir = Path(acc_dir); state.outbox_clear(acc_dir)
    shutil.rmtree(acc_dir / "state" / "_push", ignore_errors=True)

def _at(doc):
    try: return datetime.fromisoformat(doc.get("at", "").replace("Z", "+00:00"))
    except Exception: return None

def newer(remote: dict, local) -> bool:
    if local is None: return True
    ra, la = _at(remote), _at(local)
    if ra is None: return False          # 远端没时间戳,只能补空
    if la is None: return True
    return ra > la

def absorb_pull(acc_dir, pull_dir) -> dict:
    acc_dir, pull_dir = Path(acc_dir), Path(pull_dir)
    if not pull_dir.exists(): return {}
    vers = versions(acc_dir); report = {}
    for coll_dir in sorted(p for p in pull_dir.iterdir() if p.is_dir()):
        coll = coll_dir.name
        if coll not in state.COLLECTIONS: continue
        docs = state.load(acc_dir, coll); rep = report.setdefault(coll, {"updated": 0, "kept": 0})
        for f in sorted(coll_dir.glob("*.json")):
            raw = json.loads(f.read_text(encoding="utf-8")); did = f.stem
            if isinstance(raw, dict) and "data" in raw and ("version" in raw or "id" in raw):
                data = raw["data"]; did = raw.get("id", did)
                if "version" in raw: vers[f"{coll}/{did}"] = raw["version"]
            else:
                data = raw
            if newer(data, docs.get(did)): docs[did] = data; rep["updated"] += 1
            else: rep["kept"] += 1
            f.unlink()
        state.save(acc_dir, coll, docs)
    save_versions(acc_dir, vers)
    return report
```

- [ ] **Step 4: 跑测试确认通过** → 全部 PASS

- [ ] **Step 5: 提交**

```bash
git add scripts/acceptance/sync.py scripts/acceptance/tests/test_sync.py
git commit -m "feat(acceptance): Artifact db 同步桥 —— push 清单与 pull 吸收(at 新者为准)"
```

---

### Task 6: 项目模板（01 开发规范 / 02 UI 通用标准头 / items 示例）

**Files:**
- Create: `skills/acceptance-board/templates/01-开发规范.template.md`、`02-head.template.md`、`items.example.json`
- Test: `scripts/acceptance/tests/test_templates.py`

**Interfaces:**
- Produces: 三个模板文件；`acc init` 原样拷贝（Task 7）。占位符统一 `{{大写_下划线}}`，`acc init --project X` 只替换 `{{PROJECT}}` 与 `{{DATE}}`，其余占位符留给 Claude 按 SKILL.md 填；`acc build` 对 01 不做处理。

- [ ] **Step 1: 写 `01-开发规范.template.md`**（通用段来自 artux 01 §2/§3/§10/§11 去项目化；项目段用占位符 + HTML 注释说明怎么填）

```markdown
# {{PROJECT}} 开发规范(开发要求总则)

| 项 | 值 |
|---|---|
| 版本 | v1.0({{DATE}}) |
| 适用范围 | {{SCOPE}} <!-- 本轮开发覆盖的子项目 / 模块 --> |
| 需求事实源 | {{PRD_SOURCES}} <!-- PRD、schema、原型的路径 --> |
| 验收事实源 | `02-UI验收标准.md`、`03-功能点与验收标准.md`、`items.json`、验收台(判定存储) |
| 仓库规范 | {{REPO_STANDARDS}} <!-- 仓库 CLAUDE.md、技术规范文档、架构测试说明 --> |

本文件定「怎么开发、什么算做完」。功能口径有冲突时,以 PRD 为准;PRD 要改,先改 PRD 再改代码,并在 `items.json` 同步修改对应条目后 `acc build`。

---

## 1. 分支与合并

<!-- 项目段:集成分支、里程碑分支命名、同步主干的时机、进主干的条件(里程碑签字后)、禁止事项 -->

| 规则 | 说明 |
|---|---|
| 集成分支 | {{INTEGRATION_BRANCH}} |
| 里程碑分支 | `{{MILESTONE_BRANCH_PATTERN}}`,合回集成分支 |
| 进主干 | 里程碑在验收台**签字**后才提 PR;维护者同意后合入 |
| 禁止 | 直接在主干上做任何事;`--no-verify` 常态化;`\|\| true` 软化门禁 |

## 2. 蜂群(多 agent)开发纪律

每个里程碑用一个 Workflow 执行,单次不超过 10 个 agent。分四段:

| 段 | 谁 | 产出 | 通过条件 |
|---|---|---|---|
| 合同 | 1 个合同 agent | 接口清单、归属、不变量、失败表达、迁移草案 | 主控审过;与 PRD 一致 |
| 实现 | 并行 agent,每个在独立 git worktree | 代码 + 单测 | 只改自己名下的文件;本地类型检查与目标单测绿 |
| 审查 | 对抗式 reviewer(各盯一个维度) | 只报经过复核的问题 | 问题全部修复或写明不修理由 |
| 收口 | 主控 | 合并、门禁、真实环境验证、验收台自测记录 | 见 §6 完成定义 |

**文件所有权**:实现段开工前,主控把文件按 agent 切分并写进任务说明;热点文件只由一个 agent 持有:

<!-- 项目段:列出路由表、迁移目录、i18n、全局样式等热点文件 -->
- {{HOT_FILES}}

**agent 任务说明必须包含**:对应 PRD 章节、**对应验收条目编号**、名下文件清单、要复用的现有函数(file:line)、禁止事项、完成判据。汇报时按条目编号写证据,不写泛泛的「已完成」。

## 3. 先查再写(反重复造轮子)

动手前必须完成三步:

1. **grep 同类实现**与共享库;确需变体时抽公共层,禁止复制第二份。
2. **定位归属**:要动的状态已有 owner 就走它的公开接口。
3. **合同先行**:新状态 / 新边界先写合同再写实现。

本项目「必须复用、不得另写」清单:

| 能力 | 唯一实现 | 说明 |
|---|---|---|
| {{REUSE_TABLE}} | | | <!-- 项目段 -->

## 4. 配置、接口与红线

<!-- 项目段:配置读取顺序、密钥处理、接口落点、身份 / 租户隔离红线、审计要求 -->
- {{CONFIG_AND_REDLINES}}

## 5. 测试、门禁与真实环境验证

| 层 | 要求 |
|---|---|
| 提交前 | {{PRE_COMMIT_GATE}} |
| 交审前 | {{PRE_REVIEW_GATE}} |
| 合主干前 | {{PRE_MERGE_GATE}} |
| UI | 必须在 Chrome 打开**{{ENV_UI}}**实测点击、输入、跳转、状态变化;截图 / GIF 路径写入自测证据 |

真实环境验证流程:

<!-- 项目段:部署到验证环境的步骤、读数方式、回滚方式 -->
1. {{ENV_VERIFY_STEPS}}

## 6. 完成定义(DoD)

一个功能点「开发完成」需同时满足:

1. 对应验收条目的每条预期都在**目标环境**上观察到,证据已用 `acc selftest <id> --status dev_pass …` 写入(单测绿不等于自测通过)。
2. 门禁通过;目标单测绿;隔离 / 红线类单测在列。
3. 新状态有归属与合同;没有新增重复实现(审查段确认)。
4. 失败路径有明确错误表达与中文提示,不出现静默失败。
5. UI 改动亮暗主题、窄宽窄窗都检查过,证据含截图路径。

一个里程碑「完成」= 该里程碑全部 P0 条目「开发自测通过」→ 维护者在验收台逐条判定 → 维护者**签字**(`acc gate <里程碑>` 为空)→ 方可进入下一里程碑。不通过条目(`acc failing`)自动成为下一轮修复任务。

## 7. 配置与协作

需要维护者提供或操作的事项,统一列在 `items.json` 的 `config` 段并显示在验收台「配置待办」页签。开发方在开发前把需要的项提前标出,维护者勾选「已提供」后再用;凭据只经目标系统录入,不经对话、不进日志、不进本目录任何文件。
```

- [ ] **Step 2: 写 `02-head.template.md`**（通用 UG-01…UG-20，项目特有名词用占位符；**文件末尾恰好两个换行**）

```markdown
# {{PROJECT}} UI 输出验收标准

| 项 | 值 |
|---|---|
| 版本 | v1.0({{DATE}}) |
| 设计基准 | {{DESIGN_BASELINE}} <!-- 全局样式文件 / 设计系统 --> |
| 信息架构基准 | {{IA_BASELINE}} <!-- 原型图路径与页面编号范围、PRD 章节 --> |
| 验证环境 | {{ENV_UI}},Chrome 桌面 1280 / 1440 宽 + 窄窗 1024 宽 |

颜色、字号、圆角、按钮、表单、表格外观一律以设计基准为准;原型只约束信息架构、字段与交互。两者冲突时以设计基准为准。

---

## 1. 通用标准(每个新页面 / 改造页面都要逐条过)

| 编号 | 类别 | 标准 | 检查方法 |
|---|---|---|---|
| UG-01 | 令牌 | 颜色只用设计基准里的 role 变量;视图里不出现硬编码十六进制色 | grep 视图源码无 `#[0-9a-f]{3,6}`(图表 SVG 除外须注明) |
| UG-02 | 组件 | 按钮、面板、徽标只用全局组件类;视图内不再定义同类样式 | grep;Chrome 目测与现有页面一致 |
| UG-03 | 品牌 | 品牌渐变 / 强调色只出现在品牌标、主按钮、活跃导航指示;不当装饰底色 | 目测 |
| UG-04 | 排版 | 基础字号与行高与现有页面一致;标题层级一致;数字用等宽 | 目测 |
| UG-05 | 亮 / 暗 | 两个主题下都无不可读文字、无亮色块残留、边框与分隔线可见 | 切主题逐页截图 |
| UG-06 | 多语言 | 所有可见文案走 i18n;切语言后无残留、无 key 原样露出(单语项目标「不适用」) | 切语言逐页检查 |
| UG-07 | 布局 | 1280 宽无横向滚动;1024 宽内容不重叠、不截断关键操作;表格过宽时表格内横滚 | 调窗口宽度 |
| UG-08 | 导航 | 新页面出现在规定的菜单组;选中态正确;刷新后停留原页;深链可直接打开 | 点击 + 刷新 + 粘贴 URL |
| UG-09 | 状态 | 每个数据区都有 载入中 / 空态(说明下一步做什么)/ 出错(说明原因 + 重试)三态 | 断网、清空数据、构造错误 |
| UG-10 | 降级 | 后端返回降级标时界面有明确徽标与中文说明 | 构造降级 |
| UG-11 | 危险操作 | 删除、停用、重建等有二次确认,写明影响范围;完成后 toast 结果 | 点击 |
| UG-12 | 审计 | 所有写操作在审计里可查到操作者与前后值(无审计的项目标「不适用」) | 审计页查询 |
| UG-13 | 密钥 | 凭据输入框只写不回显(显示「已设置」+ 更新时间);接口响应中不含明文 | 查看网络响应 |
| UG-14 | 只读态 | 不可改的配置标明原因与在哪改;写接口返回 403 时界面提示而非静默 | 实测 |
| UG-15 | 表格 | 列表 > 20 行有分页或虚拟滚动;筛选条件在 URL query 中可回放 | 操作 + 刷新 |
| UG-16 | 键盘 | Tab 可达所有可操作元素;`:focus-visible` 焦点环可见;抽屉 / 弹窗 Esc 关闭 | 键盘操作 |
| UG-17 | 实时 | 长连接状态、进度类动态数据自动刷新,不需要手动刷新页面 | 观察 30 秒 |
| UG-18 | 性能 | 首屏数据 ≤ 2 秒出现;列表接口带分页,不一次拉全量 | Chrome 网络面板 |
| UG-19 | 控制台 | 页面操作全程浏览器控制台无报错、无未处理的 Promise 拒绝 | 控制台 |
| UG-20 | 证据 | 每个页面验收附亮 / 暗各一张截图;关键交互附 GIF;路径写进自测证据 | `acc selftest … --path` |

---

## 2. 逐页标准

下表由 `items.json` 中 UI 模块的条目生成(`acc build`),与验收台一致。每页都默认要求满足 §1 全部通用标准。

```

- [ ] **Step 3: 写 `items.example.json`**（就是 Task 1 的 mini fixture，把 `"project": "demo"` 改成 `"project": "{{PROJECT}}"`，`"generated_at": "{{DATE}}"`，`title_03` 改成 `"{{PROJECT}} 功能点与验收标准"`，其余不变；`acc init` 替换这两个占位符）

- [ ] **Step 4: 写测试** `scripts/acceptance/tests/test_templates.py`

```python
import json, re, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema

T = Path(__file__).resolve().parents[3] / "skills" / "acceptance-board" / "templates"

class TemplateTests(unittest.TestCase):
    def test_files_exist(self):
        for n in ("01-开发规范.template.md", "02-head.template.md", "items.example.json", "board.template.html"):
            self.assertTrue((T / n).exists(), n)
    def test_02_head_ends_with_blank_line(self):
        self.assertTrue((T / "02-head.template.md").read_text(encoding="utf-8").endswith("## 2. 逐页标准\n\n")
                        or (T / "02-head.template.md").read_text(encoding="utf-8").endswith("。\n\n"))
    def test_02_head_has_20_ug(self):
        self.assertEqual(len(re.findall(r"^\| UG-\d\d \|", (T / "02-head.template.md").read_text(encoding="utf-8"), re.M)), 20)
    def test_example_items_valid_after_placeholder_fill(self):
        raw = (T / "items.example.json").read_text(encoding="utf-8").replace("{{PROJECT}}", "demo").replace("{{DATE}}", "2026-01-01")
        data = schema.apply_defaults(json.loads(raw))
        self.assertEqual(schema.validate(data), [])
    def test_01_mentions_acc_commands(self):
        t = (T / "01-开发规范.template.md").read_text(encoding="utf-8")
        for s in ("acc selftest", "acc gate", "acc failing", "对应验收条目编号"): self.assertIn(s, t)

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 5: 跑测试** → 全部 PASS（02-head 末尾两换行记得检查：`tail -c 3 … | xxd`）

- [ ] **Step 6: 提交**

```bash
git add skills/acceptance-board/templates scripts/acceptance/tests/test_templates.py
git commit -m "feat(acceptance): 01 开发规范 / 02 UI 通用标准 / items 示例三份模板"
```

---

### Task 7: `acc` 全部子命令 + `extract.py`

**Files:**
- Modify: `scripts/acceptance/cli.py`（在 Task 1 基础上加子命令）
- Create: `scripts/acceptance/extract.py`、`scripts/acceptance/tests/test_cli.py`、`scripts/acceptance/tests/test_extract.py`

**Interfaces:**
- Consumes: Task 1–6 的全部模块
- Produces 子命令（都接受全局 `--dir`）：

| 子命令 | 行为 | 退出码 |
|---|---|---|
| `init --project NAME [--force]` | 建目录；拷三份模板（01→`01-开发规范.md`、02-head→`02-head.md`、items.example→`items.json`），替换 `{{PROJECT}}`/`{{DATE}}`；建 `state/` 五个空集合 + `outbox.json` + `.gitignore`（内容 `_push/\n_pull/\n_versions.json\n`）；已存在的文件不覆盖（除 `--force`） | 0 |
| `validate` | 同 Task 1 | 有错 1 |
| `build [--with-state]` | validate 不过就退出；写 `02-UI验收标准.md`、`03-功能点与验收标准.md`、`board.html`（`--with-state` 注入 `state.load_all`） | 校验失败 1 |
| `publish [--url URL]` | 无 `--url`：打印给 Claude 的发布步骤（Artifact 工具、capabilities 规则、把结果 URL 回填的命令）；有 `--url`：写 `board.json` `{"artifact_url", "published_at", "schema": 1}` | 0 |
| `import-json PATH` | 读 artux 形状的 json（顶层 version/generated_at/modules/milestones/items/config），`apply_defaults` 后写成 `items.json`（`indent=1, ensure_ascii=False`），`--project NAME` 设 project，`--title-03`、`--verify-legend`、`--order-note`、`--json-name` 设 doc 字段；`--allow-vague` 把黑名单命中降为警告（旧数据迁移） | 校验失败 1 |
| `selftest ID --status S [--build SHA] [--note T] [--evidence T]... [--url U]... [--path P]... [--by B]` | `--build` 缺省 `git rev-parse --short HEAD`（失败则空串）；第 n 个 `--url`/`--path` 附到第 n 个 `--evidence`；调用 `state.record_selftest`；打印一行结果 + outbox 条数 | 条目不存在 2；密钥 3 |
| `status [--milestone M] [--json]` | 四列进度一行 + 按里程碑的表；`--json` 输出 `state.counts` 与逐条 `status_of` | 0 |
| `failing [--json]` | `state.failing` | 有不通过 1，否则 0 |
| `gate MILESTONE` | 打印缺口；为空打印「可放行」 | 有缺口 1 |
| `push [--done]` | 无 `--done`：`sync.push_manifest` → 按 50 分批打印 JSON（每批一段 `=== batch k/n ===` + `writes` 数组），并提示用 ArtifactData `batch` 执行；`--done`：`sync.mark_pushed` | outbox 空 0 |
| `pull` | 吸收 `state/_pull/`，打印每集合 updated/kept；提示先用 ArtifactData `list … out_dir=<acc_dir>/state/_pull` 拉五个集合 | 0 |
| `extract [--ledger PATH]` | 从 Foreman ledger 导出草稿到 `items.json` 的 `drafts` 段 | 0 |

- `extract.ledger_path_for(project_root: Path) -> Path`：`~/Library/Application Support/claude-hub/acceptance/` + 项目绝对路径里 `/` 换 `-`（如 `-Users-lizi-Documents-code-artux-agent.json`）
- `extract.drafts_from_ledger(ledger: dict) -> list[dict]`：取 `items[]` 里 `archivedAt` 为空、`status` 不在 `dropped` 的条目，输出 `{"id": f"D-{n:02d}", "title": text, "origin": origin 映射(userPrompt→prompt, plan→plan, manual→manual, inferred→inferred, assistantTask→inferred), "check": acceptance 或 null, "source_id": id}`；按 `createdAt` 顺序编号
- `extract.merge_drafts(data: dict, drafts: list) -> int`：按 `source_id` 去重并入 `data["drafts"]`，返回新增数

- [ ] **Step 1: 写失败测试** `scripts/acceptance/tests/test_cli.py`（走子进程，和真实用法一致）

```python
import json, os, shutil, subprocess, sys, tempfile, unittest
from pathlib import Path

ACC = Path(__file__).resolve().parents[1] / "acc"
FIX = Path(__file__).parent / "fixtures" / "mini"

def run(*args, cwd=None, env=None):
    e = dict(os.environ); e.pop("ACC_DIR", None); e.update(env or {})
    return subprocess.run([str(ACC), *args], capture_output=True, text=True, cwd=cwd, env=e)

class CliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.acc = self.tmp / "docs" / "acceptance"
        subprocess.run(["git", "init", "-q"], cwd=self.tmp, check=True)
    def tearDown(self): shutil.rmtree(self.tmp)

    def test_init_then_validate_build(self):
        r = run("init", "--project", "demo", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        for n in ("items.json", "01-开发规范.md", "02-head.md", "state/selftests.json", "state/outbox.json", "state/.gitignore"):
            self.assertTrue((self.acc / n).exists(), n)
        self.assertIn("demo", (self.acc / "01-开发规范.md").read_text(encoding="utf-8"))
        self.assertNotIn("{{PROJECT}}", (self.acc / "items.json").read_text(encoding="utf-8"))
        self.assertEqual(run("validate", cwd=self.tmp).returncode, 0)
        r = run("build", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        for n in ("02-UI验收标准.md", "03-功能点与验收标准.md", "board.html"): self.assertTrue((self.acc / n).exists(), n)
        self.assertTrue((self.acc / "board.html").read_text(encoding="utf-8").startswith('<meta charset="utf-8">'))

    def test_init_does_not_overwrite(self):
        run("init", "--project", "demo", cwd=self.tmp)
        (self.acc / "items.json").write_text("{}", encoding="utf-8")
        run("init", "--project", "demo", cwd=self.tmp)
        self.assertEqual((self.acc / "items.json").read_text(encoding="utf-8"), "{}")

    def test_build_fails_on_invalid(self):
        run("init", "--project", "demo", cwd=self.tmp)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8")); d["items"][0]["steps"] = []
        (self.acc / "items.json").write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")
        r = run("build", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("steps", r.stdout + r.stderr)
        self.assertFalse((self.acc / "board.html").exists())

    def test_dir_flag_and_env(self):
        alt = self.tmp / "方案" / "acc"; alt.mkdir(parents=True)
        self.assertEqual(run("--dir", str(alt), "init", "--project", "x", cwd=self.tmp).returncode, 0)
        self.assertTrue((alt / "items.json").exists())
        self.assertEqual(run("validate", cwd=self.tmp, env={"ACC_DIR": str(alt)}).returncode, 0)

    def test_selftest_status_failing_gate(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("selftest", "G-01", "--status", "dev_pass", "--note", "ok", "--evidence", "npm test 过", "--path", "docs/acceptance/evidence/g01.png", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr)
        st = json.loads((self.acc / "state" / "selftests.json").read_text(encoding="utf-8"))
        self.assertEqual(st["G-01"]["evidence"][0]["path"], "docs/acceptance/evidence/g01.png")
        self.assertEqual(run("selftest", "G-99", "--status", "dev_pass", cwd=self.tmp).returncode, 2)
        self.assertEqual(run("selftest", "G-01", "--status", "dev_pass", "--note", "password=abc", cwd=self.tmp).returncode, 3)
        r = run("status", "--json", cwd=self.tmp); c = json.loads(r.stdout)
        self.assertEqual(c["counts"]["dev_pass"], 1); self.assertEqual(c["items"]["G-01"], "ready")
        self.assertEqual(run("failing", cwd=self.tmp).returncode, 0)
        (self.acc / "state" / "verdicts.json").write_text(json.dumps({"G-01": {"status": "fail", "note": "x", "at": "2026-10-14T20:00:00+08:00"}}), encoding="utf-8")
        r = run("failing", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("G-01", r.stdout)
        r = run("gate", "M0", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("G-01", r.stdout)

    def test_push_pull_roundtrip(self):
        run("init", "--project", "demo", cwd=self.tmp)
        run("selftest", "G-01", "--status", "dev_pass", cwd=self.tmp)
        r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0)
        self.assertIn('"collection": "selftests"', r.stdout); self.assertIn("batch 1/1", r.stdout)
        self.assertEqual(run("push", "--done", cwd=self.tmp).returncode, 0)
        self.assertEqual(json.loads((self.acc / "state" / "outbox.json").read_text()), [])
        p = self.acc / "state" / "_pull" / "verdicts"; p.mkdir(parents=True)
        (p / "G-01.json").write_text(json.dumps({"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T21:00:00+08:00"}, "version": 1}), encoding="utf-8")
        r = run("pull", cwd=self.tmp); self.assertEqual(r.returncode, 0); self.assertIn("verdicts", r.stdout)
        self.assertEqual(json.loads((self.acc / "state" / "verdicts.json").read_text(encoding="utf-8"))["G-01"]["status"], "pass")

    def test_publish_writes_board_json(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("publish", cwd=self.tmp); self.assertIn("Artifact", r.stdout); self.assertIn("capabilities", r.stdout)
        run("publish", "--url", "https://claude.ai/artifact/abc", cwd=self.tmp)
        self.assertEqual(json.loads((self.acc / "board.json").read_text())["artifact_url"], "https://claude.ai/artifact/abc")

    def test_import_json(self):
        run("init", "--project", "demo", cwd=self.tmp)
        src = json.loads((FIX / "items.json").read_text(encoding="utf-8")); src.pop("doc"); src.pop("project")
        p = self.tmp / "legacy.json"; p.write_text(json.dumps(src, ensure_ascii=False), encoding="utf-8")
        src["items"][0]["expect"].append("两类回复都符合预期")
        p.write_text(json.dumps(src, ensure_ascii=False), encoding="utf-8")
        self.assertEqual(run("import-json", str(p), cwd=self.tmp).returncode, 1)
        r = run("import-json", str(p), "--project", "artux v3", "--json-name", "acceptance-items.json", "--allow-vague", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr); self.assertIn("△", r.stdout)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8"))
        self.assertEqual(d["project"], "artux v3"); self.assertEqual(d["doc"]["json_name"], "acceptance-items.json")
        self.assertEqual(d["items"][1]["files"], [])

if __name__ == "__main__": unittest.main()
```

`scripts/acceptance/tests/test_extract.py`：

```python
import json, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import extract

LEDGER = {"projectPath": "/x", "items": [
  {"id": "u1", "text": "移动端能翻页", "origin": "userPrompt", "status": "open", "acceptance": None, "createdAt": 2},
  {"id": "u2", "text": "跑 swift test", "origin": "plan", "status": "claimed", "acceptance": "swift test", "createdAt": 1},
  {"id": "u3", "text": "删掉的", "origin": "manual", "status": "dropped", "createdAt": 3},
  {"id": "u4", "text": "归档的", "origin": "assistantTask", "status": "open", "archivedAt": 5, "createdAt": 4},
]}

class ExtractTests(unittest.TestCase):
    def test_ledger_path(self):
        p = extract.ledger_path_for(Path("/Users/lizi/Documents/code/artux-agent"))
        self.assertEqual(p.name, "-Users-lizi-Documents-code-artux-agent.json")
        self.assertIn("Application Support/claude-hub/acceptance", str(p))
    def test_drafts(self):
        ds = extract.drafts_from_ledger(LEDGER)
        self.assertEqual([d["title"] for d in ds], ["跑 swift test", "移动端能翻页"])
        self.assertEqual(ds[0]["id"], "D-01"); self.assertEqual(ds[0]["origin"], "plan"); self.assertEqual(ds[0]["check"], "swift test")
        self.assertEqual(ds[1]["origin"], "prompt"); self.assertIsNone(ds[1]["check"])
    def test_merge_dedups(self):
        data = {"drafts": [{"id": "D-01", "source_id": "u2"}]}
        self.assertEqual(extract.merge_drafts(data, extract.drafts_from_ledger(LEDGER)), 1)
        self.assertEqual(len(data["drafts"]), 2)

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 2: 跑测试确认失败**（`init` 等子命令 argparse 报 `invalid choice`；extract 模块缺失）

- [ ] **Step 3: 实现 `extract.py`**

```python
"""把 Foreman 原话抽取的清单导出为草稿条目(没有 PRD 的项目的退路)。"""
import json
from pathlib import Path

ORIGIN_MAP = {"userPrompt": "prompt", "plan": "plan", "manual": "manual", "inferred": "inferred", "assistantTask": "inferred"}

def ledger_path_for(project_root: Path) -> Path:
    base = Path.home() / "Library" / "Application Support" / "claude-hub" / "acceptance"
    return base / (str(Path(project_root).resolve()).replace("/", "-") + ".json")

def drafts_from_ledger(ledger: dict) -> list:
    rows = [i for i in ledger.get("items", []) if not i.get("archivedAt") and i.get("status") != "dropped"]
    rows.sort(key=lambda i: i.get("createdAt", 0))
    return [{"id": f"D-{n:02d}", "title": i.get("text", ""), "origin": ORIGIN_MAP.get(i.get("origin"), "inferred"),
             "check": i.get("acceptance") or None, "source_id": i.get("id")} for n, i in enumerate(rows, 1)]

def merge_drafts(data: dict, drafts: list) -> int:
    have = {d.get("source_id") for d in data.setdefault("drafts", [])}
    new = [d for d in drafts if d["source_id"] not in have]
    data["drafts"].extend(new)
    return len(new)
```

- [ ] **Step 4: 把 `cli.py` 扩成完整版**

```python
"""acc —— acceptance-board 命令行。只做参数解析与打印,逻辑在各模块。"""
import argparse, datetime, json, shutil, subprocess, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import board, extract, locate, render, schema, state, sync

TEMPLATES = Path(__file__).resolve().parents[2] / "skills" / "acceptance-board" / "templates"
PUBLISH_HELP = """发布 / 更新验收台(由 Claude 用 Artifact 工具执行):
1. 先 `acc build`(或 `acc build --with-state`)得到 board.html。
2. 调用 Artifact publish:file_path=<acc_dir>/board.html,icon=checklist,
   capabilities={{"db": {{"rules": [
     {{"path": "selftests", "read": "view", "write": "owner"}},
     {{"path": "audits",    "read": "view", "write": "owner"}},
     {{"path": "verdicts",  "read": "view", "write": "admin"}},
     {{"path": "signoffs",  "read": "view", "write": "admin"}},
     {{"path": "config",    "read": "view", "write": "admin"}}]}}, "user": {{}}}}
   已有 board.json 时带 url=<artifact_url> 原地更新。
3. 把结果 URL 回填:acc publish --url <URL>
注意:Chrome 扩展点不进 claude.ai 的 artifact iframe,交互用本地 board.html(acc build --with-state)验证。"""

def _data(args):
    d = locate.acceptance_dir(args.dir); return d, schema.load_items(d / "items.json")

def _git_short_head(cwd):
    try: return subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()
    except Exception: return ""

def cmd_init(args):
    d = locate.acceptance_dir(args.dir); d.mkdir(parents=True, exist_ok=True); (d / "state").mkdir(exist_ok=True)
    today = datetime.date.today().isoformat()
    def put(src, dst, fill=True):
        if dst.exists() and not args.force: print(f"保留 {dst.name}"); return
        t = (TEMPLATES / src).read_text(encoding="utf-8")
        if fill: t = t.replace("{{PROJECT}}", args.project).replace("{{DATE}}", today)
        dst.write_text(t, encoding="utf-8"); print(f"写入 {dst.name}")
    put("01-开发规范.template.md", d / "01-开发规范.md"); put("02-head.template.md", d / "02-head.md"); put("items.example.json", d / "items.json")
    for c in state.COLLECTIONS:
        if not (d / "state" / f"{c}.json").exists(): state.save(d, c, {})
    if not (d / "state" / "outbox.json").exists(): state.save(d, "outbox", [])
    gi = d / "state" / ".gitignore"
    if not gi.exists(): gi.write_text("_push/\n_pull/\n_versions.json\n", encoding="utf-8")
    print(f"acceptance 目录就绪:{d}\n下一步:按 SKILL.md 从 PRD 推导条目写进 items.json,然后 acc build")
    return 0

def cmd_validate(args):
    _, data = _data(args); errs = schema.validate(data)
    for e in errs: print("✗", e)
    for w in schema.warnings(data): print("△", w)
    print(f"{'通过' if not errs else '失败'}:{len(data['items'])} 条,{len(errs)} 个问题"); return 1 if errs else 0

def cmd_build(args):
    d, data = _data(args); errs = schema.validate(data)
    if errs:
        for e in errs: print("✗", e)
        print(f"校验失败,{len(errs)} 个问题,未生成"); return 1
    head = (d / "02-head.md").read_text(encoding="utf-8") if (d / "02-head.md").exists() else ""
    (d / "03-功能点与验收标准.md").write_text(render.render_03(data), encoding="utf-8")
    (d / "02-UI验收标准.md").write_text(render.render_02(data, head), encoding="utf-8")
    st = state.load_all(d) if args.with_state else None
    (d / "board.html").write_text(board.render_board(data, board.TEMPLATE_PATH.read_text(encoding="utf-8"), st), encoding="utf-8")
    print(f"已生成 02 / 03 / board.html({len(data['items'])} 条{',含本地状态' if st else ''})"); return 0

def cmd_publish(args):
    d = locate.acceptance_dir(args.dir)
    if args.url:
        (d / "board.json").write_text(json.dumps({"artifact_url": args.url, "published_at": state.now(), "schema": 1}, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        print(f"已记录验收台地址:{args.url}"); return 0
    bj = d / "board.json"
    print(PUBLISH_HELP); print("当前 board.json:", bj.read_text(encoding="utf-8").strip() if bj.exists() else "(无,首次发布)"); return 0

def cmd_import_json(args):
    d = locate.acceptance_dir(args.dir); d.mkdir(parents=True, exist_ok=True)
    raw = json.loads(Path(args.path).read_text(encoding="utf-8"))
    if args.project: raw["project"] = args.project
    doc = raw.setdefault("doc", {})
    for k in ("title_03", "verify_legend", "order_note", "json_name"):
        v = getattr(args, k); 
        if v: doc[k] = v
    data = schema.apply_defaults(raw); errs = schema.validate(data, allow_vague=args.allow_vague)
    for e in errs: print("✗", e)
    for w in schema.warnings(data, allow_vague=args.allow_vague): print("△", w)
    if errs: print(f"校验失败,{len(errs)} 个问题,未写入"); return 1
    (d / "items.json").write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"已写入 {d / 'items.json'}({len(data['items'])} 条)"); return 0

def cmd_selftest(args):
    d, data = _data(args)
    ev = []
    for n, text in enumerate(args.evidence or []):
        e = {"text": text}
        if args.url and n < len(args.url): e["url"] = args.url[n]
        if args.path and n < len(args.path): e["path"] = args.path[n]
        ev.append(e)
    build = args.build or _git_short_head(d)
    try: doc = state.record_selftest(d, data, args.id, args.status, build, args.note or "", ev, by=args.by)
    except KeyError as e: print("✗", e.args[0]); return 2
    except ValueError as e: print("✗", e); return 3
    print(f"{args.id} ← {doc['status']} @ {doc['build'] or '(无 build)'},证据 {len(ev)} 条;待推送 {len(state.outbox(d))} 条(acc push)"); return 0

def cmd_status(args):
    d, data = _data(args); st = state.load_all(d)
    if args.json:
        print(json.dumps({"counts": state.counts(data, st, args.milestone), "items": {i["id"]: state.status_of(i["id"], st) for i in data["items"] if not args.milestone or i["milestone"] == args.milestone}}, ensure_ascii=False, indent=1)); return 0
    c = state.counts(data, st, args.milestone)
    print(f"共 {c['total']} 条 · 开发自测 {c['dev_pass']} · 通过 {c['pass']} · 不通过 {c['fail'] + c['block']} · 证据不足 {c['weak']} · 进行中 {c['in_progress']} · 未开始 {c['none']}")
    for ms in data["milestones"]:
        if args.milestone and ms["id"] != args.milestone: continue
        mc = state.counts(data, st, ms["id"]); signed = st["signoffs"].get(ms["id"], {}).get("signed")
        print(f"\n{ms['id']} {ms['name']}  自测 {mc['dev_pass']}/{mc['total']} 通过 {mc['pass']} 不通过 {mc['fail'] + mc['block']} 证据不足 {mc['weak']}  {'已签字' if signed else '未签字'}")
        for i in data["items"]:
            if i["milestone"] == ms["id"]: print(f"  {i['id']:<8} {i['priority']} {state.status_of(i['id'], st):<6} {i['title']}")
    ob = state.outbox(d)
    if ob: print(f"\n待推送 {len(ob)} 条(acc push)")
    return 0

def cmd_failing(args):
    d, data = _data(args); rows = state.failing(data, state.load_all(d))
    if args.json: print(json.dumps(rows, ensure_ascii=False, indent=1))
    else:
        for r in rows: print(f"{r['id']} [{r['status']}] {r['title']} —— {r['note'] or '(无备注)'}")
        print("没有不通过的条目" if not rows else f"{len(rows)} 条需要修复")
    return 1 if rows else 0

def cmd_gate(args):
    d, data = _data(args); gaps = state.gate(data, state.load_all(d), args.milestone)
    for g in gaps: print("✗", g)
    print(f"{args.milestone}:{'可放行' if not gaps else f'{len(gaps)} 个缺口,不能开下一里程碑'}"); return 1 if gaps else 0

def cmd_push(args):
    d = locate.acceptance_dir(args.dir)
    if args.done: sync.mark_pushed(d); print("outbox 已清空"); return 0
    writes = sync.push_manifest(d)
    if not writes: print("没有待推送的改动"); return 0
    bj = d / "board.json"; url = json.loads(bj.read_text(encoding="utf-8")).get("artifact_url") if bj.exists() else "<先 acc publish --url>"
    batches = sync.chunks(writes, 50)
    print(f"共 {len(writes)} 个 doc,{len(batches)} 批。每批用 ArtifactData action=batch, url={url}, writes=如下;全部成功后执行 acc push --done")
    for k, b in enumerate(batches, 1): print(f"=== batch {k}/{len(batches)} ==="); print(json.dumps(b, ensure_ascii=False, indent=1))
    return 0

def cmd_pull(args):
    d = locate.acceptance_dir(args.dir); rep = sync.absorb_pull(d, d / "state" / "_pull")
    if not rep:
        print(f"state/_pull 为空。先对五个集合各执行 ArtifactData action=list, collection=<名>, out_dir={d / 'state' / '_pull'},再 acc pull"); return 0
    for c, r in rep.items(): print(f"{c}: 更新 {r['updated']},保留本地 {r['kept']}")
    return 0

def cmd_extract(args):
    d, data = _data(args)
    lp = Path(args.ledger) if args.ledger else extract.ledger_path_for(locate.git_root(d) or d.parent.parent)
    if not lp.exists(): print(f"没有 Foreman 清单:{lp}"); return 0
    n = extract.merge_drafts(data, extract.drafts_from_ledger(json.loads(lp.read_text(encoding="utf-8"))))
    (d / "items.json").write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"新增草稿 {n} 条到 items.json 的 drafts 段;补齐 steps / expect / verify 后挪进 items"); return 0

def build_parser():
    p = argparse.ArgumentParser(prog="acc", description="验收台:条目生成、自测回写、同步与闸门")
    p.add_argument("--dir", help="acceptance 目录(默认 <git 根>/docs/acceptance,或 ACC_DIR)")
    s = p.add_subparsers(dest="cmd", required=True)
    a = s.add_parser("init", help="铺目录与模板"); a.add_argument("--project", required=True); a.add_argument("--force", action="store_true"); a.set_defaults(fn=cmd_init)
    s.add_parser("validate", help="校验 items.json").set_defaults(fn=cmd_validate)
    a = s.add_parser("build", help="生成 02 / 03 / board.html"); a.add_argument("--with-state", action="store_true"); a.set_defaults(fn=cmd_build)
    a = s.add_parser("publish", help="发布说明 / 回填 Artifact 地址"); a.add_argument("--url"); a.set_defaults(fn=cmd_publish)
    a = s.add_parser("import-json", help="导入旧版 acceptance-items.json"); a.add_argument("path"); a.add_argument("--project")
    for k in ("title-03", "verify-legend", "order-note", "json-name"): a.add_argument(f"--{k}", dest=k.replace("-", "_"))
    a.add_argument("--allow-vague", action="store_true"); a.set_defaults(fn=cmd_import_json)
    a = s.add_parser("selftest", help="写开发自测"); a.add_argument("id"); a.add_argument("--status", required=True, choices=state.SELFTEST_STATUSES)
    a.add_argument("--build"); a.add_argument("--note"); a.add_argument("--evidence", action="append"); a.add_argument("--url", action="append"); a.add_argument("--path", action="append"); a.add_argument("--by", default="dev"); a.set_defaults(fn=cmd_selftest)
    a = s.add_parser("status", help="四列进度"); a.add_argument("--milestone"); a.add_argument("--json", action="store_true"); a.set_defaults(fn=cmd_status)
    a = s.add_parser("failing", help="不通过 / 阻塞的条目"); a.add_argument("--json", action="store_true"); a.set_defaults(fn=cmd_failing)
    a = s.add_parser("gate", help="里程碑闸门检查"); a.add_argument("milestone"); a.set_defaults(fn=cmd_gate)
    a = s.add_parser("push", help="生成推送清单 / 标记已推送"); a.add_argument("--done", action="store_true"); a.set_defaults(fn=cmd_push)
    s.add_parser("pull", help="吸收拉取结果").set_defaults(fn=cmd_pull)
    a = s.add_parser("extract", help="从 Foreman 清单导出草稿"); a.add_argument("--ledger"); a.set_defaults(fn=cmd_extract)
    return p

def main(argv=None):
    args = build_parser().parse_args(argv); return args.fn(args)

if __name__ == "__main__": sys.exit(main())
```

- [ ] **Step 5: 跑全部测试** → PASS。再手工走一遍：在临时目录 `acc init --project demo && acc build --with-state && open board.html`，看到标题「demo 验收台」、三条条目、离线提示。

- [ ] **Step 6: 提交**

```bash
git add scripts/acceptance
git commit -m "feat(acceptance): acc 全部子命令 + Foreman 清单导出草稿"
```

---

### Task 8: SKILL.md、安装与 hub 文档

**Files:**
- Create: `skills/acceptance-board/SKILL.md`
- Create: 符号链接 `~/.claude/skills/acceptance-board/SKILL.md`
- Modify: `CLAUDE.md`（skill 表加一行；快捷指令表加「验收 xxx」）
- Test: `scripts/acceptance/tests/test_skill_doc.py`

**Interfaces:**
- Consumes: Task 7 的子命令名与退出码（SKILL.md 里的命令必须与 `acc --help` 一致）

- [ ] **Step 1: 写 `skills/acceptance-board/SKILL.md`**

````markdown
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
# --build 缺省取当前 HEAD 短 sha;做不到就 --status dev_fail / in_progress 并写原因
acc push            # 打印 ArtifactData batch 清单 → 照单调用 → acc push --done
```

禁止:把凭据写进 note / evidence(脚本会拒绝,但别依赖它);没实测就标 dev_pass;用上一轮的截图充数。

## 4. 读判定:不通过回流成修复任务

每次会话开始、每个里程碑开工前、维护者说「判完了」时:
1. 对 selftests / verdicts / signoffs / config / audits 五个集合各调 ArtifactData `list`,`out_dir=<acc_dir>/state/_pull`;
2. `acc pull`;
3. `acc failing` → 每条不通过 / 阻塞都是一个修复任务,修好后重新 `acc selftest … --status dev_pass`(状态会回到「开发自测通过」等复验);
4. `acc status` 看四列:开发自测 / 通过 / 不通过 / 证据不足。「证据不足」是 Foreman 核对出的,先看核对原因再补证据。

## 5. 里程碑闸门

`acc gate <里程碑>` 为空才能开下一个里程碑。缺口是 P0 未通过或未签字时,**停下来等维护者**,不要自己把条目标通过、不要改 verdicts / signoffs(那两个集合只有维护者写)。

## 6. 维护 items.json

- PRD 改了:先改 PRD,再改条目,`acc build && acc publish`(带 url 原地更新)。
- 条目 id 一旦发布过就不改、不复用;作废的条目加 `"priority": "P2"` 并在 desc 开头写「[作废] 原因」。
- `acc validate` 不过不要绕过。

## 已知坑

- Chrome 扩展点不进 claude.ai 的 artifact iframe:交互逻辑用本地 `acc build --with-state` 生成的 board.html 验;db 规则用 ArtifactData 的 `as_level` 验。
- board.html 自带 `<meta charset>`,本地直接打开不乱码。
- 本地 `state/` 是真相源,Artifact 是同步目标;同一 doc 以 `at` 新者为准。推送前先 pull,避免 if_version 冲突。
````

- [ ] **Step 2: 装符号链接 + 改 CLAUDE.md**

```bash
mkdir -p ~/.claude/skills/acceptance-board
ln -sf ~/Documents/code/claude-hub/skills/acceptance-board/SKILL.md ~/.claude/skills/acceptance-board/SKILL.md
```

`CLAUDE.md` 的 skill 表加一行：`| acceptance-board | skills/acceptance-board/SKILL.md | ✅ 符号链接 | 按需安装到各项目 .claude/skills/ |`；快捷指令表加：`| "给 xxx 生成验收标准" / "验收 xxx" | /acceptance-board skill(acc init → 推导条目 → build → publish) |`。

- [ ] **Step 3: 写测试** `scripts/acceptance/tests/test_skill_doc.py`（保证文档里的子命令和 CLI 不漂移）

```python
import re, subprocess, sys, unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[3]

class SkillDocTests(unittest.TestCase):
    def test_every_subcommand_in_skill_exists_in_cli(self):
        doc = (ROOT / "skills" / "acceptance-board" / "SKILL.md").read_text(encoding="utf-8")
        used = set(re.findall(r"\bacc ([a-z-]+)", doc))
        help_out = subprocess.run([str(ROOT / "scripts" / "acceptance" / "acc"), "--help"], capture_output=True, text=True).stdout
        for cmd in used:
            self.assertIn(cmd, help_out, f"SKILL.md 用了 acc {cmd},CLI 没有")
    def test_claude_md_lists_skill(self):
        self.assertIn("acceptance-board", (ROOT / "CLAUDE.md").read_text(encoding="utf-8"))
    def test_symlink_installed(self):
        p = Path.home() / ".claude" / "skills" / "acceptance-board" / "SKILL.md"
        self.assertTrue(p.is_symlink() and p.resolve() == (ROOT / "skills" / "acceptance-board" / "SKILL.md").resolve())

if __name__ == "__main__": unittest.main()
```

- [ ] **Step 4: 跑全部测试** → PASS

- [ ] **Step 5: 提交**

```bash
git add skills/acceptance-board/SKILL.md CLAUDE.md scripts/acceptance/tests/test_skill_doc.py
git commit -m "feat(acceptance): acceptance-board skill 操作约定 + 安装 + hub 文档"
```

---

### Task 9: artux 本机对照 + 验收台 Chrome 实测（不提交 artux 数据）

**Files:**
- 只读：`/Users/lizi/Documents/方案/artux升级/开发验收计划/{acceptance-items.json,02-UI验收标准.md,03-功能点与验收标准.md,_build/02-head.md}`
- 临时：`$SCRATCH/artux-check/`（scratchpad 目录，不进仓库）

**Interfaces:**
- Consumes: `acc import-json / build`

- [ ] **Step 1: 导入并生成**

```bash
A="/Users/lizi/Documents/方案/artux升级/开发验收计划"; W="$SCRATCH/artux-check"; mkdir -p "$W"
ACC=~/Documents/code/claude-hub/scripts/acceptance/acc
$ACC --dir "$W" import-json "$A/acceptance-items.json" --project "artux v3" \
  --json-name acceptance-items.json --allow-vague \
  --verify-legend "$(sed -n 's/^\*\*验证方式\*\*/**验证方式**/p' "$A/03-功能点与验收标准.md" | head -1)" \
  --order-note "$(grep -m1 '^开发顺序' "$A/03-功能点与验收标准.md")"
cp "$A/_build/02-head.md" "$W/02-head.md"
$ACC --dir "$W" build
```
Expected: `import-json` 通过 136 条，打印 6 条 △ 警告（「正常」×5：G-04 / G-07 / A2-04 / B2-01…，「符合预期」×1：B3-05）。B3-05「两类回复都符合预期」确实不可观测，在交接给 artux 会话时让它改措辞；本任务不改黑名单。

- [ ] **Step 2: 逐字节对照**

```bash
diff "$A/03-功能点与验收标准.md" "$W/03-功能点与验收标准.md" && echo "03 一致"
diff "$A/02-UI验收标准.md" "$W/02-UI验收标准.md" && echo "02 一致"
```
Expected: 两个都「一致」。有差异时先看是 `verify_legend` / `order_note` 没抓全（第一行定位），再看渲染。

- [ ] **Step 3: 注入模拟状态，Chrome 实测验收台**

```bash
cd "$W" && $ACC --dir "$W" selftest G-01 --status dev_pass --build c95fc649 --note "本机演示" --evidence "self-check 7/7"
$ACC --dir "$W" selftest G-03 --status dev_pass --build bf82dc24 --evidence "迁移重跑无副作用"
python3 - <<'PY'
import json,pathlib,os
w=pathlib.Path(os.environ["W"])/"state"
json.dump({"G-03":{"ok":False,"reasons":["build bf82dc24 之后 packages/db/src/migrations/ 又改了 2 个文件","证据 path 未给出"],"head":"deadbee","at":"2026-10-14T21:00:00+08:00"}},open(w/"audits.json","w"),ensure_ascii=False,indent=1)
json.dump({"G-02":{"status":"pass","note":"","at":"2026-10-14T21:00:00+08:00"}},open(w/"verdicts.json","w"),ensure_ascii=False,indent=1)
PY
$ACC --dir "$W" build --with-state && $ACC --dir "$W" status | head -5
```
用 `/browser-auto`（Claude in Chrome）打开 `file://$W/board.html`，逐项核对并截图到 `$W/`：
1. 顶部总进度 legend 出现「证据不足 1」「开发自测通过 1」「已通过 1」；
2. 左侧状态筛选点「证据不足」只剩 G-03；详情里有品红边框「Vibe Foreman 核对 · 证据不足」块，两条原因可见；
3. G-01 详情为紫色「开发自测通过」，无核对块；G-02 为绿色「已通过」；
4. 切暗色主题（系统或 `data-theme`）品红块可读；
5. 窄窗 720 宽以下详情变底部抽屉，「收起」可用；
6. 控制台无报错（`read_console_messages`）；连接状态显示「离线查看(判定不会保存)」。
任何一项不符 → 回 Task 3 修模板，重跑 Task 3 测试后再测。

- [ ] **Step 4: 记录结果**

在 `docs/superpowers/plans/2026-10-14-acceptance-board-phase1.md` 末尾追加「验证记录」小节：对照结果（一致 / 差异及处理）、Chrome 六项的勾选、截图路径。提交该文档。

```bash
git add docs/superpowers/plans/2026-10-14-acceptance-board-phase1.md
git commit -m "docs(acceptance): 第一期 artux 对照与验收台 Chrome 实测记录"
```

- [ ] **Step 5: 交接给 artux 会话**（由维护者转达或 SendMessage）：在 artux 仓库 `acc init --project "artux v3"` → `acc import-json <方案目录>/acceptance-items.json …`（同 Step 1 参数）→ 拷 `02-head.md` → `acc build` → `acc publish --url https://claude.ai/artifact/BGhDLbtU2G2Q3VHrVAFhAf`（用新 board.html 原地更新现有 Artifact，db 规则加 `audits`）→ 已有 15 条 selftests 用 `acc pull` 拉回本地成为真相源。

## 验证记录（Task 9）

**import-json**:通过 136 条,6 条 △ 警告(均因 `--allow-vague`):G-04、G-07、A2-04、B2-01、N-08 命中「正常」;B3-05 命中「符合预期」。

**逐字节对照**(`acc build` 产物 vs artux 原文档):
- 03-功能点与验收标准.md:一致
- 02-UI验收标准.md:一致(`verify_legend` / `order_note` 抓取无需调整)

**Chrome 实测**(Claude in Chrome,新开标签,经 `python3 -m http.server` 在 127.0.0.1:8765 提供 board.html;`file://` 被扩展拒绝):
- [x] 1. 顶部 legend 出现「开发自测通过 1」「证据不足 1」「已通过 1」,共 136 条,未开始 133
- [x] 2. 点「证据不足」后列表仅剩 G-03;详情有品红边框「Vibe Foreman 核对 · 证据不足 · deadbee」块,两条原因均可见
- [x] 3. G-01 详情为紫色「开发自测通过」、只有蓝框自测记录、无核对块;G-02 为绿色「已通过」,判定按钮「通过」高亮
- [x] 4. `data-theme=dark` 后品红核对块与自测块文字清晰可读,背景 rgb(10,10,24)
- [x] 5. 窄窗:`resize_window` 报成功但视口仍 1920,改用 680px 宽 iframe 加载同页(媒体查询按 iframe 视口生效);详情变底部抽屉(`.detail-col` fixed 贴底、max-height 82vh),「收起」点击后抽屉关闭回到列表
- [x] 6. 页面自身控制台无报错(`onlyErrors` 为空);仅有 Chrome 其它扩展的 MaxListeners / ObjectMultiplex 警告;连接状态显示「离线查看(判定不会保存)」

截图(scratchpad `artux-check/`,不入库):check1-legend.jpg、check2-filter.jpg、check2-audit-block.jpg、check3-g01.jpg、check3-g02.jpg、check4-dark.jpg、check5-drawer.jpg、check5-closed.jpg、check6-console.jpg。
控制台只能以文字描述,没有单独截图,check6-console.jpg 是重载后的离线状态页。

**偏差 / 发现**:
- `acc build`(及 `acc validate`)没有 `--allow-vague`,只有 `import-json` 有。artux 数据含 B3-05「符合预期」,导入后直接 `acc build` 会被校验拒绝(「正常」只是 △ 警告,不阻塞)。本次用 scratchpad 里的包装脚本(只把 `schema.validate/warnings` 的 `allow_vague` 强制为 True,仓库代码未改)完成 build。需决定:给 build/validate 加 `--allow-vague`,或由 artux 会话先改 B3-05 措辞(「两类回复都符合预期」不可观测)。
- 窗口缩放工具未改变视口,窄窗用 iframe 替代,效果等价于 720px 以下媒体查询。

**Step 5 交接(给 artux 会话)**,在 artux 仓库执行:
```bash
acc init --project "artux v3"
acc import-json <方案目录>/acceptance-items.json --project "artux v3" --json-name acceptance-items.json --allow-vague \
  --verify-legend "$(sed -n 's/^\*\*验证方式\*\*/**验证方式**/p' <方案目录>/03-功能点与验收标准.md | head -1)" \
  --order-note "$(grep -m1 '^开发顺序' <方案目录>/03-功能点与验收标准.md)"
cp <方案目录>/_build/02-head.md <acceptance 目录>/02-head.md
acc build        # 注意:B3-05 未改措辞前会因「符合预期」被拒,见上方偏差
acc publish --url https://claude.ai/artifact/BGhDLbtU2G2Q3VHrVAFhAf   # 原地更新,db 规则加 audits
acc pull         # 把已有 15 条 selftests 拉回本地成为真相源
```
