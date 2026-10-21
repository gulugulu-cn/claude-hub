import http.client, json, shutil, sys, tempfile, threading, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, serve, state

FIX = Path(__file__).parent / "fixtures" / "mini"

class ServeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.acc = self.tmp / "docs" / "acceptance"
        self.acc.mkdir(parents=True); shutil.copy(FIX / "items.json", self.acc / "items.json")
        for c in state.COLLECTIONS: state.save(self.acc, c, {})
        state.save(self.acc, "outbox", [])
        self.srv = serve.make_server(self.acc, port=0, by="tester")
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
    def tearDown(self):
        self.srv.shutdown(); self.srv.server_close(); shutil.rmtree(self.tmp)

    def req(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        h = {"Content-Type": "application/json"} if body is not None else {}
        h.update(headers or {})
        c.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
        r = c.getresponse(); data = r.read().decode("utf-8"); c.close()
        return r.status, r.getheader("Content-Type", ""), data

    def test_binds_loopback_only(self):
        self.assertEqual(self.srv.server_address[0], "127.0.0.1")

    def test_root_serves_board_with_current_state(self):
        state.save(self.acc, "selftests", {"G-01": {"status": "dev_pass", "at": "x"}})
        st, ct, body = self.req("GET", "/")
        self.assertEqual(st, 200); self.assertIn("text/html", ct)
        self.assertIn("<title>demo 验收台</title>", body)
        self.assertIn('"selftests":{"G-01":{', body)      # 每次 GET 重新渲染,带最新 state
        self.assertNotIn("const PRELOAD = null;", body)
        st2, _, body2 = self.req("GET", "/board.html"); self.assertEqual(st2, 200); self.assertEqual(body2, body)

    def test_api_state_marks_local_mode(self):
        st, ct, body = self.req("GET", "/api/state")
        self.assertEqual(st, 200); self.assertIn("application/json", ct)
        j = json.loads(body); self.assertEqual(j["acc_serve"], 1)
        self.assertEqual(set(j["state"]), set(state.COLLECTIONS))

    def test_write_verdict_persists_and_queues_outbox(self):
        st, _, body = self.req("POST", "/api/write", {"collection": "verdicts", "doc_id": "G-01", "data": {"status": "fail", "note": "第 2 步没弹窗"}})
        self.assertEqual(st, 200, body)
        doc = json.loads(body)["doc"]
        self.assertEqual(doc["status"], "fail"); self.assertEqual(doc["by"], "tester"); self.assertTrue(doc["at"])
        on_disk = state.load(self.acc, "verdicts")["G-01"]
        self.assertEqual(on_disk, doc)
        self.assertIn({"collection": "verdicts", "doc_id": "G-01"}, state.outbox(self.acc))
        # 刷新页面能看到
        _, _, page = self.req("GET", "/"); self.assertIn('"verdicts":{"G-01":{', page)

    def test_write_signoff_and_config(self):
        st, _, _ = self.req("POST", "/api/write", {"collection": "signoffs", "doc_id": "M0", "data": {"signed": True, "note": ""}})
        self.assertEqual(st, 200)
        st, _, _ = self.req("POST", "/api/write", {"collection": "config", "doc_id": "C-01", "data": {"provided": True, "note": "已给"}})
        self.assertEqual(st, 200)
        self.assertTrue(state.load(self.acc, "signoffs")["M0"]["signed"])
        self.assertTrue(state.load(self.acc, "config")["C-01"]["provided"])

    def test_write_rejects_bad_input(self):
        cases = [
            ({"collection": "selftests", "doc_id": "G-01", "data": {"status": "dev_pass"}}, "selftests"),   # 自测只能走 acc selftest
            ({"collection": "verdicts", "doc_id": "../x", "data": {"status": "pass"}}, "id"),
            ({"collection": "verdicts", "doc_id": "G-01", "data": "pass"}, "data"),
            ({"collection": "verdicts", "doc_id": "G-01", "data": {"status": "pass", "note": "token=abcdef123456"}}, "密钥"),
            ({"collection": "verdicts", "doc_id": "G-01"}, "data"),
        ]
        for payload, hint in cases:
            st, _, body = self.req("POST", "/api/write", payload)
            self.assertEqual(st, 400, (payload, body)); self.assertIn(hint, body)
        self.assertEqual(state.load(self.acc, "verdicts"), {}); self.assertEqual(state.outbox(self.acc), [])

    def test_write_rejects_non_json_and_foreign_origin(self):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.request("POST", "/api/write", body="collection=verdicts", headers={"Content-Type": "application/x-www-form-urlencoded"})
        self.assertEqual(c.getresponse().status, 415); c.close()
        st, _, body = self.req("POST", "/api/write", {"collection": "verdicts", "doc_id": "G-01", "data": {"status": "pass"}}, headers={"Origin": "https://evil.example"})
        self.assertEqual(st, 403)
        st, _, _ = self.req("POST", "/api/write", {"collection": "verdicts", "doc_id": "G-01", "data": {"status": "pass"}}, headers={"Origin": f"http://127.0.0.1:{self.port}"})
        self.assertEqual(st, 200)
        self.assertEqual(state.load(self.acc, "verdicts")["G-01"]["status"], "pass")

    def test_unknown_paths_404_and_no_directory_listing(self):
        for p in ("/items.json", "/state/verdicts.json", "/../cli.py", "/api/nope"):
            st, _, _ = self.req("GET", p); self.assertEqual(st, 404, p)

    def test_broken_items_json_returns_500_not_crash(self):
        (self.acc / "items.json").write_text("{", encoding="utf-8")
        st, _, body = self.req("GET", "/"); self.assertEqual(st, 500); self.assertIn("items.json", body)

class RecordDocTests(unittest.TestCase):
    def setUp(self):
        self.acc = Path(tempfile.mkdtemp()) / "acc"; (self.acc / "state").mkdir(parents=True)
    def tearDown(self): shutil.rmtree(self.acc.parent)

    def test_record_doc_sets_at_by_and_outbox(self):
        doc = state.record_doc(self.acc, "verdicts", "A-1", {"status": "pass", "note": "", "by": "spoof", "at": "1999"}, by="me")
        self.assertEqual(doc["by"], "me"); self.assertNotEqual(doc["at"], "1999")
        self.assertEqual(state.load(self.acc, "verdicts")["A-1"], doc)
        self.assertEqual(state.outbox(self.acc), [{"collection": "verdicts", "doc_id": "A-1"}])

    def test_record_doc_validates(self):
        with self.assertRaises(ValueError): state.record_doc(self.acc, "nope", "A-1", {}, by="me")
        with self.assertRaises(ValueError): state.record_doc(self.acc, "verdicts", "a/b", {}, by="me")
        with self.assertRaises(ValueError): state.record_doc(self.acc, "verdicts", "A-1", [], by="me")
        with self.assertRaises(ValueError): state.record_doc(self.acc, "verdicts", "A-1", {"note": "password: hunter2"}, by="me")
        with self.assertRaises(ValueError): state.record_doc(self.acc, "verdicts", "A-1", {"nested": {"x": 1}}, by="me")

if __name__ == "__main__": unittest.main()
