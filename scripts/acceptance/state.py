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
