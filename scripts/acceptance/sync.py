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
            try:
                raw = json.loads(f.read_text(encoding="utf-8"))
            except (json.JSONDecodeError, ValueError) as e:
                report.setdefault("_skipped", []).append(f"{coll}/{f.name}: {e}")
                continue
            did = f.stem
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
