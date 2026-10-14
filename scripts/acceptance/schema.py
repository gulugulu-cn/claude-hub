"""items.json 的读取、默认值与校验。零依赖。"""
import json
from pathlib import Path

PRIORITIES = ("P0", "P1", "P2")
ORIGINS = ("prd", "prototype", "prompt", "plan", "manual", "inferred")
FORBIDDEN_WORDS = ["体验良好", "流畅", "符合预期", "没问题"]
WARN_WORDS = ["正常"]
ITEM_LIST_FIELDS = ("steps", "expect", "verify")

def structure_errors(raw) -> list[str]:
    """Check container shapes before apply_defaults. Return list of error messages or empty."""
    errs = []
    # Top-level must be dict
    if not isinstance(raw, dict):
        errs.append("items.json 顶层必须是 JSON 对象")
        return errs  # Can't proceed if top level is invalid
    # Check each container key
    for key in ("modules", "milestones", "items", "config", "drafts"):
        val = raw.get(key)
        if val is None: continue  # Optional
        if not isinstance(val, list):
            errs.append(f"{key} 必须是列表")
            continue
        # Check each entry in the list
        for i, entry in enumerate(val):
            if not isinstance(entry, dict):
                errs.append(f"{key}[{i}]: 必须是对象")
    # Check milestone.after structure
    milestones = raw.get("milestones")
    if isinstance(milestones, list):
        for i, ms in enumerate(milestones):
            if isinstance(ms, dict):
                after = ms.get("after")
                if after is not None and not isinstance(after, list):
                    errs.append(f"milestones[{i}]: after 必须是列表")
    return errs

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
        raw = json.load(f)
        errs = structure_errors(raw)
        if errs:
            raise ValueError("items.json 结构不合法:" + ";".join(errs))
        return apply_defaults(raw)

def _vague(data, words):
    out = []
    for it in data.get("items") or []:
        if not isinstance(it, dict): continue
        exp = it.get("expect")
        if not isinstance(exp, list): continue
        for i, e in enumerate(exp):
            if not isinstance(e, str):
                out.append(f'{it.get("id")}: expect 第 {i} 项必须是字符串')
                continue
            for w in words:
                if w in e: out.append(f'{it.get("id")}: expect 含不可观测词「{w}」:{e}')
    return out

def warnings(data: dict, allow_vague: bool = False) -> list[str]:
    return _vague(data, WARN_WORDS) + (_vague(data, FORBIDDEN_WORDS) if allow_vague else [])

def validate(data: dict, allow_vague: bool = False) -> list[str]:
    errs: list[str] = []
    # Build module/milestone id sets safely
    mods = set()
    for i, m in enumerate(data.get("modules") or []):
        if not isinstance(m, dict):
            errs.append(f"modules[{i}]: 必须是对象")
            continue
        mid = m.get("id")
        if mid is None:
            errs.append(f"modules[{i}]: 缺 id")
        elif not isinstance(mid, str):
            errs.append(f"modules[{i}]: id 必须是字符串")
        else:
            mods.add(mid)
    mss = set()
    for i, m in enumerate(data.get("milestones") or []):
        if not isinstance(m, dict):
            errs.append(f"milestones[{i}]: 必须是对象")
            continue
        mid = m.get("id")
        if mid is None:
            errs.append(f"milestones[{i}]: 缺 id")
        elif not isinstance(mid, str):
            errs.append(f"milestones[{i}]: id 必须是字符串")
        else:
            mss.add(mid)
    seen: set[str] = set()
    for n, it in enumerate(data.get("items") or []):
        if not isinstance(it, dict):
            errs.append(f"items[{n}]: 必须是对象")
            continue
        iid = it.get("id") or "<无 id>"
        # Check id is a string
        if not isinstance(it.get("id"), str):
            errs.append(f"items[{n}]: id 必须是字符串")
            continue
        if iid in seen: errs.append(f"{iid}: id 重复")
        seen.add(iid)
        for key in ("title", "desc"):
            if not it.get(key): errs.append(f"{iid}: {key} 为空")
        # Check module and milestone are strings
        mod = it.get("module")
        if not isinstance(mod, str):
            errs.append(f"{iid}: module 必须是字符串")
        elif mod not in mods: errs.append(f"{iid}: module「{mod}」未在 modules 登记")
        mst = it.get("milestone")
        if not isinstance(mst, str):
            errs.append(f"{iid}: milestone 必须是字符串")
        elif mst not in mss: errs.append(f"{iid}: milestone「{mst}」未在 milestones 登记")
        if it.get("priority") not in PRIORITIES: errs.append(f"{iid}: priority 必须是 P0/P1/P2")
        if it.get("origin") not in ORIGINS: errs.append(f"{iid}: origin 必须是 {'/'.join(ORIGINS)}")
        for key in ITEM_LIST_FIELDS:
            v = it.get(key)
            if not isinstance(v, list): errs.append(f"{iid}: {key} 必须是列表"); continue
            if not v: errs.append(f"{iid}: {key} 为空")
        for key in ("files",):
            if not isinstance(it.get(key), list): errs.append(f"{iid}: {key} 必须是列表")
    cseen: set[str] = set()
    for n, c in enumerate(data.get("config") or []):
        if not isinstance(c, dict):
            errs.append(f"config[{n}]: 必须是对象")
            continue
        cid = c.get("id")
        if not isinstance(cid, str):
            errs.append(f"config[{n}]: id 必须是字符串")
            continue
        if cid in cseen: errs.append(f"{cid}: 配置待办 id 重复")
        cseen.add(cid)
        cms = c.get("milestone")
        if not isinstance(cms, str):
            errs.append(f"{cid}: milestone 必须是字符串")
        elif cms not in mss: errs.append(f"{cid}: milestone「{cms}」未在 milestones 登记")
    for ms in data.get("milestones") or []:
        if not isinstance(ms, dict): continue  # Already reported above
        mid = ms.get("id")
        if mid is None: continue  # Already reported above
        for n, a in enumerate(ms.get("after", []) or []):
            if not isinstance(a, str):
                errs.append(f"里程碑 {mid}: after 第 {n} 项必须是字符串")
            elif a not in mss: errs.append(f"里程碑 {mid}: after 引用了未登记的 {a}")
    if not allow_vague: errs += _vague(data, FORBIDDEN_WORDS)
    return errs
