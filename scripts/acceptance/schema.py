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
