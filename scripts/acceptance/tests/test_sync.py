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
    def test_unknown_version_sentinel_omits_if_version_and_is_reported(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc", "ok", [])
        sync.save_versions(self.tmp, {"selftests/G-01": sync.UNKNOWN})
        m = sync.push_manifest(self.tmp)
        self.assertNotIn("if_version", m[0])
        self.assertEqual(sync.unknown_version_keys(self.tmp, m), ["selftests/G-01"])
    def test_set_versions_records_and_validates(self):
        new = sync.set_versions(self.tmp, ["selftests/G-01=3", "verdicts/G-02=1"])
        self.assertEqual(new, {"selftests/G-01": 3, "verdicts/G-02": 1})
        self.assertEqual(sync.versions(self.tmp), {"selftests/G-01": 3, "verdicts/G-02": 1})
        for bad in ("selftests/G-01", "nope/G-01=1", "selftests/../x=1", "selftests/G-01=0", "selftests/G-01=abc"):
            with self.assertRaises(ValueError, msg=bad): sync.set_versions(self.tmp, [bad])
        self.assertEqual(sync.versions(self.tmp), {"selftests/G-01": 3, "verdicts/G-02": 1})  # 坏输入不写盘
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
    def test_bare_pull_marks_version_unknown_without_downgrading(self):
        self.put("verdicts", "G-01", {"status": "pass", "at": "2026-10-14T20:00:00+08:00"})
        self.put("verdicts", "G-02", {"status": "pass", "at": "2026-10-14T20:00:00+08:00"})
        sync.save_versions(self.tmp, {"verdicts/G-02": 4})
        sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        v = sync.versions(self.tmp)
        self.assertEqual(v["verdicts/G-01"], sync.UNKNOWN)
        self.assertEqual(v["verdicts/G-02"], 4)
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
        # Bad file remains on disk
        self.assertTrue((vdir / "X.json").exists())
    def test_non_dict_wrapped_data_skipped(self):
        self.put("verdicts", "G-01", {"id": "G-01", "data": "not_a_dict", "version": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("G-01", state.load(self.tmp, "verdicts"))
        self.assertIn("_skipped", r)
        self.assertIn("文档必须是对象", r["_skipped"][0])
        self.assertTrue((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
    def test_non_dict_bare_data_skipped(self):
        self.put("verdicts", "G-01", [])
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("G-01", state.load(self.tmp, "verdicts"))
        self.assertIn("_skipped", r)
        self.assertIn("文档必须是对象", r["_skipped"][0])
        self.assertTrue((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
    def test_non_dict_null_skipped(self):
        vdir = self.tmp / "state" / "_pull" / "verdicts"; vdir.mkdir(parents=True, exist_ok=True)
        (vdir / "G-01.json").write_text("null", encoding="utf-8")
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("G-01", state.load(self.tmp, "verdicts"))
        self.assertIn("_skipped", r)
        self.assertTrue((vdir / "G-01.json").exists())
    def test_atomicity_bad_file_remains_good_saved(self):
        self.put("verdicts", "G-01", {"status": "pass", "at": "2026-10-14T20:00:00+08:00"})
        vdir = self.tmp / "state" / "_pull" / "verdicts"
        (vdir / "BAD.json").write_text("x" * 1000, encoding="utf-8")  # Invalid JSON, will fail to parse
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        # G-01 should be absorbed and saved
        self.assertEqual(r["verdicts"]["updated"], 1)
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "pass")
        # BAD.json should remain on disk (skipped)
        self.assertTrue((vdir / "BAD.json").exists())
        # G-01.json should be deleted
        self.assertFalse((vdir / "G-01.json").exists())
    def test_unsafe_id_skipped(self):
        self.put("verdicts", "G-01", {"id": "../../x", "data": {"status": "pass"}, "version": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn("../../x", state.load(self.tmp, "verdicts"))
        self.assertIn("_skipped", r)
        self.assertIn("不合法", r["_skipped"][0])
    def test_string_version_not_recorded(self):
        self.put("verdicts", "G-01", {"id": "G-01", "data": {"status": "pass"}, "version": "3"})
        sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        v = sync.versions(self.tmp)
        self.assertNotIn("verdicts/G-01", v)
    def test_corrupt_versions_json_recovers(self):
        vpath = self.tmp / "state" / "_versions.json"
        vpath.parent.mkdir(parents=True, exist_ok=True)
        vpath.write_text("{", encoding="utf-8")
        v = sync.versions(self.tmp)
        self.assertEqual(v, {})
        self.assertTrue((vpath.with_suffix(".json.broken")).exists())
    def test_save_versions_no_tmp_remains(self):
        sync.save_versions(self.tmp, {"verdicts/G-01": 1})
        self.assertFalse((self.tmp / "state" / "_versions.json.tmp").exists())
    def test_timezone_aware_vs_naive(self):
        from datetime import datetime
        # (a) remote naive `2026-10-14T21:00:00`, local aware `2026-10-14T20:00:00+08:00`
        # Both get interpreted as their respective zones, comparison should work
        state.save(self.tmp, "verdicts", {"G-01": {"status": "fail", "at": "2026-10-14T20:00:00+08:00"}})
        self.put("verdicts", "G-01", {"data": {"status": "pass", "at": "2026-10-14T21:00:00"}, "version": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        # Should not raise TypeError; result depends on local timezone
        self.assertIsInstance(r["verdicts"]["updated"] + r["verdicts"]["kept"], int)
        # (b) reverse: remote aware with Z, local naive
        state.save(self.tmp, "verdicts", {"G-02": {"status": "fail", "at": "2026-10-14T20:00:00"}})
        self.put("verdicts", "G-02", {"data": {"status": "pass", "at": "2026-10-14T21:00:00Z"}, "version": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertIsInstance(r["verdicts"]["updated"] + r["verdicts"]["kept"], int)
    def test_non_string_id_in_pull(self):
        self.put("verdicts", "G-01", {"id": 5, "data": {"status": "pass"}, "version": 1})
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        self.assertNotIn(5, state.load(self.tmp, "verdicts"))
        self.assertIn("_skipped", r)
        self.assertIn("不合法", r["_skipped"][0])
        self.assertTrue((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
    def test_unsafe_doc_id_in_push(self):
        # Write outbox with unsafe doc_id directly
        outbox_path = self.tmp / "state" / "outbox.json"
        outbox_path.parent.mkdir(parents=True, exist_ok=True)
        outbox_path.write_text(json.dumps([{"collection": "selftests", "doc_id": "../x"}]), encoding="utf-8")
        m = sync.push_manifest(self.tmp)
        self.assertEqual(m, [])  # Nothing written
        self.assertFalse((self.tmp / "state" / "_push").exists())
    def test_atomicity_save_versions_before_unlink(self):
        # Verify that save_versions is called before unlinking files
        # First collection: wrapped with version
        self.put("verdicts", "G-01", {"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 1})
        # Second collection: bare format (no version)
        self.put("signoffs", "M0", {"signed": True, "at": "2026-10-14T20:01:00+08:00"})
        # Make M0 file invalid JSON to cause skip
        mdir = self.tmp / "state" / "_pull" / "signoffs"
        (mdir / "M0.json").write_text("{invalid", encoding="utf-8")
        r = sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        # First collection: file deleted, data saved, version recorded
        self.assertFalse((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
        self.assertEqual(state.load(self.tmp, "verdicts")["G-01"]["status"], "pass")
        self.assertIn("verdicts/G-01", sync.versions(self.tmp))
        # Second collection: file still exists (skipped)
        self.assertTrue((mdir / "M0.json").exists())
    def test_versions_saved_before_unlink_even_if_later_collection_fails(self):
        self.put("config", "C-01", {"id": "C-01", "data": {"provided": True, "at": "2026-10-14T20:00:00+08:00"}, "version": 7})
        self.put("verdicts", "G-01", {"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T20:00:00+08:00"}, "version": 3})
        real_save = state.save
        def boom(acc_dir, name, docs):
            if name == "verdicts": raise OSError("磁盘满")
            return real_save(acc_dir, name, docs)
        state.save = boom
        try:
            with self.assertRaises(OSError):
                sync.absorb_pull(self.tmp, self.tmp / "state" / "_pull")
        finally:
            state.save = real_save
        # config(按字母序先处理)已存盘、版本已记、文件已删
        self.assertEqual(state.load(self.tmp, "config")["C-01"]["provided"], True)
        self.assertEqual(sync.versions(self.tmp)["config/C-01"], 7)
        self.assertFalse((self.tmp / "state" / "_pull" / "config" / "C-01.json").exists())
        # verdicts 失败:文件仍在,本地未写
        self.assertTrue((self.tmp / "state" / "_pull" / "verdicts" / "G-01.json").exists())
        self.assertEqual(state.load(self.tmp, "verdicts"), {})
    def test_newer_z_vs_offset(self):
        # 12:00Z == 20:00+08:00 → 不更新;12:00:01Z 比 20:00+08:00 新 1 秒 → 更新
        self.assertFalse(sync.newer({"at": "2026-10-14T12:00:00Z"}, {"at": "2026-10-14T20:00:00+08:00"}))
        self.assertTrue(sync.newer({"at": "2026-10-14T12:00:01Z"}, {"at": "2026-10-14T20:00:00+08:00"}))
        self.assertFalse(sync.newer({"at": "2026-10-14T20:00:00+08:00"}, {"at": "2026-10-14T12:00:01Z"}))


class FinalReviewSyncTests(SyncBase):
    def write_outbox(self, ob):
        p = self.tmp / "state" / "outbox.json"; p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(ob), encoding="utf-8")
    def test_bad_collection_and_missing_doc_id_skipped(self):
        state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", [])
        self.write_outbox([{"collection": "nope", "doc_id": "G-01"}, {"collection": "selftests"}, {"collection": "selftests", "doc_id": 5},
                           {"collection": "selftests", "doc_id": "G-01"}, "junk"])
        m = sync.push_manifest(self.tmp)
        self.assertEqual([w["doc_id"] for w in m], ["G-01"])
        self.assertEqual(len(sync.skipped_entries(self.tmp)), 4)
    def test_safe_id_shared_with_schema(self):
        self.assertIs(sync.SAFE_ID, schema.SAFE_ID)

if __name__ == "__main__": unittest.main()
