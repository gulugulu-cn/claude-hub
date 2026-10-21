"""本地状态:state/<collection>.json 是真相源,Artifact db 是同步目标。"""
import difflib, json, os, re
from datetime import datetime
from pathlib import Path

COLLECTIONS = ("selftests", "verdicts", "signoffs", "config", "audits")
SELFTEST_STATUSES = ("dev_pass", "dev_fail", "in_progress")
SECRET_PATTERNS = [re.compile(p) for p in (r"\bsk-[A-Za-z0-9]{8,}", r"\bAKIA[0-9A-Z]{16}\b",
                                           r"(?i)(secret|password|passwd|token|api[_-]?key)\s*[=:]\s*\S+")]

def now() -> str: return datetime.now().astimezone().isoformat(timespec="seconds")

def _path(acc_dir: Path, name: str) -> Path: return Path(acc_dir) / "state" / f"{name}.json"

def load(acc_dir, name):
    p = _path(acc_dir, name)
    if not p.exists(): return {} if name != "outbox" else []
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        if name == "outbox":
            if not isinstance(data, list): raise ValueError("应为列表")
        else:
            if not isinstance(data, dict): raise ValueError("应为对象")
        return data
    except (json.JSONDecodeError, ValueError) as e: raise ValueError(f"状态文件损坏:{p}:{e}")

def save(acc_dir, name, docs):
    p = _path(acc_dir, name); p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(docs, ensure_ascii=False, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, p)

def load_all(acc_dir) -> dict: return {c: load(acc_dir, c) for c in COLLECTIONS}

def outbox(acc_dir) -> list: return load(acc_dir, "outbox")
def outbox_clear(acc_dir): save(acc_dir, "outbox", [])
def outbox_add(acc_dir, collection, doc_id):
    ob = outbox(acc_dir); entry = {"collection": collection, "doc_id": doc_id}
    if entry not in ob: ob.append(entry); save(acc_dir, "outbox", ob)

def screen_secrets(*texts):
    for t in texts:
        for pat in SECRET_PATTERNS:
            if t and pat.search(t): raise ValueError(f"文本疑似含密钥(命中 {pat.pattern}),拒绝写入")

def record_selftest(acc_dir, data, item_id, status, build, note, evidence, by="dev") -> dict:
    if evidence is None: evidence = []
    if not isinstance(evidence, list): raise ValueError("evidence 必须是列表")
    for n, e in enumerate(evidence):
        if not isinstance(e, dict): raise ValueError(f"evidence 第 {n} 项必须是对象")
        for k in ("text", "url", "path"):
            if k in e and not isinstance(e[k], str): raise ValueError(f"evidence 第 {n} 项的 {k} 必须是字符串")
    ids = [i["id"] for i in data["items"]]
    if item_id not in ids:
        near = difflib.get_close_matches(item_id, ids, n=3, cutoff=0.5)
        raise KeyError(f"条目 {item_id} 不存在" + (f",相近:{'、'.join(near)}" if near else ""))
    if status not in SELFTEST_STATUSES: raise ValueError(f"status 必须是 {'/'.join(SELFTEST_STATUSES)}")
    screen_secrets(note, *[e.get("text", "") for e in evidence], *[e.get("url", "") for e in evidence], *[e.get("path", "") for e in evidence])
    doc = {"status": status, "build": build or "", "note": note or "", "evidence": evidence, "at": now(), "by": by}
    docs = load(acc_dir, "selftests"); docs[item_id] = doc; save(acc_dir, "selftests", docs)
    outbox_add(acc_dir, "selftests", item_id)
    return doc

def record_doc(acc_dir, collection, doc_id, body, by) -> dict:
    """本地验收台(acc serve)写判定 / 签字 / 配置勾选:校验 → 盖 at/by → 落盘 → 进 outbox。
    body 只收一层字符串 / 布尔 / 数字,字符串过密钥筛;at 与 by 由服务端决定,调用方传的会被覆盖。"""
    from schema import SAFE_ID
    if collection not in COLLECTIONS: raise ValueError(f"集合名不对:{collection}(可用:{', '.join(COLLECTIONS)})")
    if not isinstance(doc_id, str) or not SAFE_ID.match(doc_id): raise ValueError(f"doc id 不合法:{doc_id!r}")
    if not isinstance(body, dict): raise ValueError("data 必须是对象")
    for k, v in body.items():
        if not isinstance(k, str) or not isinstance(v, (str, bool, int, float)):
            raise ValueError(f"data.{k} 只能是字符串 / 布尔 / 数字")
    screen_secrets(*[v for v in body.values() if isinstance(v, str)])
    doc = {**body, "at": now(), "by": by}
    docs = load(acc_dir, collection); docs[doc_id] = doc; save(acc_dir, collection, docs)
    outbox_add(acc_dir, collection, doc_id)
    return doc

def status_of(item_id, st) -> str:
    v = st.get("verdicts", {}).get(item_id)
    if v and v.get("status") in ("pass", "fail", "block"): return v["status"]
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
