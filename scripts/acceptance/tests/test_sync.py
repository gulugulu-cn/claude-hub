import json, shutil, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, state, sync

FIX = Path(__file__).parent / "fixtures" / "mini"

class SyncBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); shutil.copy(FIX / "items.json", self.tmp / "items.json")
        self.d = schema.load_items(self.tmp / "items.json")
    def tearDown(self): shutil.rmtree(self.tmp)

class PushTests(SyncBase):
    def test_empty_outbox(self):
        self.assertEqual(sync.push_manifest(self.tmp), [])
    def test_manifest_writes_files_and_versions(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        sync.save_versions(self.tmp, {"selftests/G-01": 2})
        m = sync.push_manifest(self.tmp)
        self.assertEqual(len(m), 1); w = m[0]
        self.assertEqual((w["op"], w["collection"], w["doc_id"], w["if_version"]), ("set", "selftests", "G-01", 2))
        self.assertTrue(Path(w["file_path"]).is_absolute())
        body = json.loads(Path(w["file_path"]).read_text(encoding="utf-8"))
        self.assertEqual(body["status"], "dev_pass"); self.assertNotIn("id", body)
    def test_manifest_without_version_omits_key(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        self.assertNotIn("if_version", sync.push_manifest(self.tmp)[0])
    def test_chunks(self):
        self.assertEqual([len(c) for c in sync.chunks(list(range(120)), 50)], [50, 50, 20])
    def test_mark_pushed(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        sync.push_manifest(self.tmp); sync.mark_pushed(self.tmp)
        self.assertEqual(state.outbox(self.tmp), []); self.assertFalse((self.tmp / "state" / "_push").exists())

class PullTests(SyncBase):
    def put(self, coll, did, obj):
        p = self.tmp / "state" / "_pull" / coll; p.mkdir(parents=True, exist_ok=True)
        (p / f"{did}.json").write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")
    def test_absorb_wrapped_and_bare(self):
        self.put("verdicts", "G-01", {"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 3})
        self.put("signoffs", "M0", {"signed": True, "at": "2026-10-14T20:01:00+08:00"})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertEqual(r["verdicts"]["updated"], 1); self.assertEqual(r["signoffs"]["updated"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "pass")
        self.assertEqual(sync.versions(self.tmp)["verdicts/G-01"], 3)
        self.assertFalse((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
    def test_local_newer_is_kept(self):
        state.save(self.tmp, "verdicts", {"G-01": {"status": "fail", "at": "2026-10-14T22:00:00+08:00"}})
        self.put("verdicts", "G-01", {"data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 5})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertEqual(r["verdicts"]["kept"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "fail")
        self.assertEqual(sync.versions(self.tmp)["verdicts/G-01"], 5)  # 版本仍记,下次 push 要用
    def test_remote_without_at_only_fills_missing(self):
        self.put("config", "C-01", {"provided": True})
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")["config"]["updated"], 1)
        state.save(self.tmp, "config", {"C-01": {"provided": False, "at": "2026-10-14T20:00:00+08:00"}})
        self.put("config", "C-01", {"provided": True})
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")["config"]["kept"], 1)
    def test_unknown_collection_ignored(self):
        self.put("junk", "x", {"a": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("junk", r)
    def test_missing_pull_dir(self):
        self.assertEqual(sync.absorb_pull(self.tmp, self.tmp / "nope"), {})
    def test_invalid_json_skipped_with_reason(self):
        self.put("verdicts", "G-01", {"status": "pass", "at": "2026-10-14T20:00:00+08:00"})
        # Write invalid JSON to verdicts/X.json
        vdir = self.tmp / "state" / "_pull" / "verdicts"
        (vdir / "X.json").write_text("{", encoding="utf-8")
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        # G-01 should be absorbed
        self.assertEqual(r["verdicts"]["updated"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "pass")
        # X.json should be skipped and reported
        self.assertIn("_skipped", r)
        self.assertEqual(len(r["_skipped"]), 1)
        self.assertIn("verdicts/X.json", r["_skipped"][0])

if __name__ == "__main__": unittest.main()
