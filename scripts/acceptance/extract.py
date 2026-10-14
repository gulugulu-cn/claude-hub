"""把 Foreman 原话抽取的清单导出为草稿条目(没有 PRD 的项目的退路)。"""
import json
from pathlib import Path

ORIGIN_MAP = {"userPrompt": "prompt", "plan": "plan", "manual": "manual", "inferred": "inferred", "assistantTask": "inferred"}

def ledger_path_for(project_root: Path) -> Path:
    base = Path.home() / "Library" / "Application Support" / "claude-hub" / "acceptance"
    return base / (str(Path(project_root).resolve()).replace("/", "-") + ".json")

def drafts_from_ledger(ledger: dict) -> list:
    items = ledger.get("items", []) if isinstance(ledger, dict) else []
    if not isinstance(items, list): items = []
    def ts(i):
        v = i.get("createdAt", 0)
        return v if isinstance(v, (int, float)) and not isinstance(v, bool) else 0
    rows = [i for i in items if isinstance(i, dict) and not i.get("archivedAt") and i.get("status") != "dropped"]
    rows.sort(key=ts)
    return [{"id": f"D-{n:02d}", "title": i.get("text", ""), "origin": ORIGIN_MAP.get(i.get("origin"), "inferred"),
             "check": i.get("acceptance") or None, "source_id": i.get("id")} for n, i in enumerate(rows, 1)]

def merge_drafts(data: dict, drafts: list) -> int:
    have = {d.get("source_id") for d in data.setdefault("drafts", []) if isinstance(d, dict)}
    new = [dict(d) for d in drafts if d["source_id"] not in have]
    used = {d.get("id") for d in data["drafts"] if isinstance(d, dict)}
    n = len(data["drafts"])
    for d in new:  # 新草稿接着已有编号往后排,避免 id 撞车
        n += 1
        while f"D-{n:02d}" in used: n += 1
        d["id"] = f"D-{n:02d}"; used.add(d["id"])
    data["drafts"].extend(new)
    return len(new)
