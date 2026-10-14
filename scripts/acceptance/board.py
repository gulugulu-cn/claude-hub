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
