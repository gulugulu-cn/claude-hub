"""本地 state ↔ Artifact db。本模块不联网:只产推送清单、吸收拉取结果;真正的读写由 Claude 用 ArtifactData 工具执行。"""
import json, os, re, shutil
from datetime import datetime
from pathlib import Path
import state
from schema import SAFE_ID

def _vpath(acc_dir): return Path(acc_dir) / "state" / "_versions.json"
def versions(acc_dir) -> dict:
    p = _vpath(acc_dir)
    if not p.exists(): return {}
    try:
        v = json.loads(p.read_text(encoding="utf-8"))
        if not isinstance(v, dict): raise ValueError("not a dict")
        return v
    except (json.JSONDecodeError, ValueError):
        p.rename(p.with_suffix(".json.broken")); return {}
def save_versions(acc_dir, v: dict):
    p = _vpath(acc_dir); p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(v, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(str(tmp), str(p))

UNKNOWN = 0  # _versions.json 里的哨兵:线上已存在,但 version 未知(ArtifactData 落盘的文件不带 version)

def set_versions(acc_dir, pairs) -> dict:
    """记录 Claude 从 ArtifactData 结果里看到的 version:pairs 形如 ["selftests/A-01=3", …]。不合法整条拒绝,不写盘。"""
    vers = versions(acc_dir); new = {}
    for s in pairs:
        if not isinstance(s, str) or "=" not in s: raise ValueError(f"版本格式应为 <集合>/<id>=<数字>:{s!r}")
        key, _, n = s.rpartition("=")
        coll, _, did = key.partition("/")
        if coll not in state.COLLECTIONS: raise ValueError(f"集合名不对:{key}(可用:{', '.join(state.COLLECTIONS)})")
        if not SAFE_ID.match(did or ""): raise ValueError(f"doc id 不合法:{key}")
        if not n.isdigit() or int(n) < 1: raise ValueError(f"version 必须是 ≥1 的整数:{s}")
        new[f"{coll}/{did}"] = int(n)
    vers.update(new); save_versions(acc_dir, vers); return new

def unknown_version_keys(acc_dir, writes) -> list:
    vers = versions(acc_dir)
    return [f'{w["collection"]}/{w["doc_id"]}' for w in writes if "if_version" not in w and vers.get(f'{w["collection"]}/{w["doc_id"]}') == UNKNOWN]

def entry_problem(e):
    """outbox 项的问题:None = 合法;"entry" = 形状 / collection 不对;"id" = doc_id 不合 SAFE_ID。"""
    if not isinstance(e, dict) or e.get("collection") not in state.COLLECTIONS or not isinstance(e.get("doc_id"), str): return "entry"
    return None if SAFE_ID.match(e["doc_id"]) else "id"

def skipped_entries(acc_dir) -> list:
    return [e for e in state.outbox(Path(acc_dir)) if entry_problem(e)]

def push_manifest(acc_dir) -> list:
    acc_dir = Path(acc_dir); ob = state.outbox(acc_dir)
    if not ob: return []
    vers = versions(acc_dir); out = []
    for e in ob:
        if entry_problem(e): continue
        docs = state.load(acc_dir, e["collection"]); doc = docs.get(e["doc_id"])
        if doc is None: continue
        p = acc_dir / "state" / "_push" / e["collection"] / f'{e["doc_id"]}.json'
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        w = {"op": "set", "collection": e["collection"], "doc_id": e["doc_id"], "file_path": str(p.resolve())}
        key = f'{e["collection"]}/{e["doc_id"]}'
        if isinstance(vers.get(key), int) and vers[key] >= 1: w["if_version"] = vers[key]
        out.append(w)
    return out

def chunks(xs, size=50): return [xs[i:i + size] for i in range(0, len(xs), size)]

def mark_pushed(acc_dir):
    acc_dir = Path(acc_dir); state.outbox_clear(acc_dir)
    shutil.rmtree(acc_dir / "state" / "_push", ignore_errors=True)

def _at(doc):
    try:
        dt = datetime.fromisoformat(doc.get("at", "").replace("Z", "+00:00"))
        if dt.tzinfo is None: dt = dt.astimezone()
        return dt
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
        to_unlink = []
        for f in sorted(coll_dir.glob("*.json")):
            try:
                raw = json.loads(f.read_text(encoding="utf-8"))
            except (json.JSONDecodeError, ValueError) as e:
                report.setdefault("_skipped", []).append(f"{coll}/{f.name}: {e}")
                continue
            did = f.stem
            if isinstance(raw, dict) and "data" in raw and ("version" in raw or "id" in raw):
                did = raw.get("id", did)
                if not isinstance(did, str) or not SAFE_ID.match(did):
                    report.setdefault("_skipped", []).append(f"{coll}/{f.name}: 文档 id 不合法")
                    continue
                data = raw["data"]
                if not isinstance(data, dict):
                    report.setdefault("_skipped", []).append(f"{coll}/{f.name}: 文档必须是对象")
                    continue
                if "version" in raw and isinstance(raw["version"], int):
                    vers[f"{coll}/{did}"] = raw["version"]
            else:
                if not isinstance(did, str) or not SAFE_ID.match(did):
                    report.setdefault("_skipped", []).append(f"{coll}/{f.name}: 文档 id 不合法")
                    continue
                data = raw
                if not isinstance(data, dict):
                    report.setdefault("_skipped", []).append(f"{coll}/{f.name}: 文档必须是对象")
                    continue
                vers.setdefault(f"{coll}/{did}", UNKNOWN)  # 裸文档:知道线上有,不知道 version;已知版本不降级
            if newer(data, docs.get(did)): docs[did] = data; rep["updated"] += 1
            else: rep["kept"] += 1
            to_unlink.append(f)
        state.save(acc_dir, coll, docs)
        save_versions(acc_dir, vers)
        for f in to_unlink: f.unlink()
    return report
