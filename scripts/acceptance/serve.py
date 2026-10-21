"""acc serve —— 本地验收台。只监听 127.0.0.1,纯标准库。
GET /            每次重新渲染 board.html,预载当前 state(items.json 改了也立刻生效)
GET /api/state   {"acc_serve":1,"state":{五个集合}};页面用它探测「本地保存」模式
POST /api/write  {"collection","doc_id","data"} → state.record_doc → 落盘 + 进 outbox
只允许写 verdicts / signoffs / config(人判定的三类);selftests / audits 仍走 acc selftest / Foreman。
防跨站:POST 必须是 application/json(触发浏览器预检,而本服务不发 CORS 头),带 Origin 时必须是本机同端口。"""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit
import board, schema, state

LOCAL_WRITABLE = ("verdicts", "signoffs", "config")
MAX_BODY = 64 * 1024

def render_page(acc_dir: Path) -> str:
    data = schema.load_items(acc_dir / "items.json")
    errs = schema.validate(data, allow_vague=True)
    if errs: raise ValueError(f"items.json 校验不过({len(errs)} 个问题):{errs[0]}")
    return board.render_board(data, board.TEMPLATE_PATH.read_text(encoding="utf-8"), state.load_all(acc_dir))

def handle_write(acc_dir: Path, payload, by: str) -> tuple[int, dict]:
    """纯函数,便于测试:返回 (http 状态码, 响应体)。"""
    if not isinstance(payload, dict): return 400, {"error": "请求体必须是对象"}
    coll, did, data = payload.get("collection"), payload.get("doc_id"), payload.get("data")
    if coll not in LOCAL_WRITABLE: return 400, {"error": f"本地只能写 {' / '.join(LOCAL_WRITABLE)},不能写 {coll!r}(selftests 请用 acc selftest)"}
    if "data" not in payload: return 400, {"error": "缺 data"}
    try: doc = state.record_doc(acc_dir, coll, did, data, by)
    except ValueError as e: return 400, {"error": str(e)}
    except OSError as e: return 500, {"error": f"写入失败:{e}"}
    return 200, {"ok": True, "doc": doc}

def make_server(acc_dir, port: int = 8765, by: str = "local") -> ThreadingHTTPServer:
    acc_dir = Path(acc_dir)

    class Handler(BaseHTTPRequestHandler):
        server_version = "acc-serve/1"
        def log_message(self, fmt, *args):  # 只记写操作,GET 太吵
            if self.command == "POST": print(f"{self.command} {self.path} {args[1] if len(args) > 1 else ''}", flush=True)

        def _send(self, code, body, ctype):
            raw = body.encode("utf-8") if isinstance(body, str) else body
            self.send_response(code)
            self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store"); self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers(); self.wfile.write(raw)
        def _json(self, code, obj): self._send(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8")

        def do_GET(self):
            path = urlsplit(self.path).path
            if path in ("/", "/board.html", "/index.html"):
                try: self._send(200, render_page(acc_dir), "text/html; charset=utf-8")
                except (OSError, ValueError) as e: self._send(500, f"无法渲染验收台:{e}\n(items.json 或 state 有问题,先跑 acc validate)", "text/plain; charset=utf-8")
                return
            if path == "/api/state":
                try: self._json(200, {"acc_serve": 1, "by": by, "state": state.load_all(acc_dir)})
                except (OSError, ValueError) as e: self._json(500, {"error": str(e)})
                return
            self._send(404, "not found", "text/plain; charset=utf-8")

        def _same_origin(self) -> bool:
            origin = self.headers.get("Origin")
            if not origin: return True  # 同源 fetch 不一定带 Origin;跨站 POST 一定带
            u = urlsplit(origin)
            return u.scheme == "http" and u.hostname in ("127.0.0.1", "localhost", "::1") and u.port == self.server.server_address[1]

        def do_POST(self):
            path = urlsplit(self.path).path
            if path != "/api/write": self._send(404, "not found", "text/plain; charset=utf-8"); return
            if not self.headers.get("Content-Type", "").split(";")[0].strip() == "application/json":
                self._json(415, {"error": "Content-Type 必须是 application/json"}); return
            if not self._same_origin(): self._json(403, {"error": "拒绝跨站写入"}); return
            try: n = int(self.headers.get("Content-Length") or 0)
            except ValueError: n = -1
            if n < 0 or n > MAX_BODY: self._json(413, {"error": "请求体过大"}); return
            try: payload = json.loads(self.rfile.read(n).decode("utf-8"))
            except (ValueError, UnicodeDecodeError): self._json(400, {"error": "请求体不是合法 JSON"}); return
            code, body = handle_write(acc_dir, payload, by)
            self._json(code, body)

    return ThreadingHTTPServer(("127.0.0.1", port), Handler)
