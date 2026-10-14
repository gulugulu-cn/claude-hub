import json, shutil, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, state

FIX = Path(__file__).parent / "fixtures" / "mini"

class StateBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); shutil.copy(FIX / "items.json", self.tmp / "items.json")
        self.d = schema.load_items(self.tmp / "items.json")
    def tearDown(self): shutil.rmtree(self.tmp)

class SelftestTests(StateBase):
    def test_record_writes_file_and_outbox(self):
        doc = state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "abc1234", "跑过了",
                                    [{"text": "npm test 12 passed"}])
        self.assertEqual(doc["status"], "dev_pass"); self.assertEqual(doc["by"], "dev"); self.assertIn("at", doc)
        on_disk = json.loads((self.tmp / "state" / "selftests.json").read_text(encoding="utf-8"))
        self.assertEqual(on_disk["G-01"]["build"], "abc1234")
        self.assertEqual(state.outbox(self.tmp), [{"collection": "selftests", "doc_id": "G-01"}])

    def test_record_twice_dedups_outbox(self):
        for _ in range(2):
            state.record_selftest(self.tmp, self.d, "G-01", "in_progress", "a", "", [])
        self.assertEqual(len(state.outbox(self.tmp)), 1)

    def test_unknown_id_suggests_near(self):
        with self.assertRaises(KeyError) as cm:
            state.record_selftest(self.tmp, self.d, "G-1", "dev_pass", "a", "", [])
        self.assertIn("G-01", str(cm.exception))
        self.assertFalse((self.tmp / "state" / "selftests.json").exists())

    def test_bad_status(self):
        with self.assertRaises(ValueError): state.record_selftest(self.tmp, self.d, "G-01", "passed", "a", "", [])

    def test_secret_like_text_rejected(self):
        for bad in ("token sk-abcdef0123456789", "AKIAABCDEFGHIJKLMNOP", "password=hunter2", "my_token=abc"):
            with self.assertRaises(ValueError, msg=bad):
                state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", bad, [])
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", [{"text": "secret=xyz"}])

    def test_evidence_none_treated_as_empty(self):
        doc = state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "note", None)
        self.assertEqual(doc["evidence"], [])

    def test_evidence_not_list_rejected(self):
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", "string")

    def test_evidence_non_dict_item_rejected(self):
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", ["x"])

    def test_evidence_non_string_field_rejected(self):
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", [{"text": 5}])

class StateFileTests(StateBase):
    def test_corrupt_json_raises(self):
        (self.tmp / "state").mkdir(parents=True, exist_ok=True)
        (self.tmp / "state" / "selftests.json").write_text("{", encoding="utf-8")
        with self.assertRaises(ValueError) as cm:
            state.load(self.tmp, "selftests")
        self.assertIn("状态文件损坏", str(cm.exception))

    def test_wrong_container_type_in_selftests_raises(self):
        (self.tmp / "state").mkdir(parents=True, exist_ok=True)
        (self.tmp / "state" / "selftests.json").write_text("[]", encoding="utf-8")
        with self.assertRaises(ValueError) as cm:
            state.load(self.tmp, "selftests")
        self.assertIn("状态文件损坏", str(cm.exception))

    def test_wrong_container_type_in_outbox_raises(self):
        (self.tmp / "state").mkdir(parents=True, exist_ok=True)
        (self.tmp / "state" / "outbox.json").write_text("{}", encoding="utf-8")
        with self.assertRaises(ValueError) as cm:
            state.load(self.tmp, "outbox")
        self.assertIn("状态文件损坏", str(cm.exception))

    def test_save_no_tmp_file_remains(self):
        state.save(self.tmp, "selftests", {"test": {}})
        tmp_file = self.tmp / "state" / "selftests.json.tmp"
        self.assertFalse(tmp_file.exists())
        on_disk = json.loads((self.tmp / "state" / "selftests.json").read_text(encoding="utf-8"))
        self.assertEqual(on_disk, {"test": {}})

class StatusTests(StateBase):
    def st(self, **k):
        base = {c: {} for c in state.COLLECTIONS}; base.update(k); return base
    def test_precedence(self):
        self.assertEqual(state.status_of("G-01", self.st()), "none")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "in_progress"}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_fail"}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}})), "ready")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}},
                                                           audits={"G-01": {"ok": False}})), "weak")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "in_progress"}},
                                                           audits={"G-01": {"ok": False}})), "dev")
        self.assertEqual(state.status_of("G-01", self.st(selftests={"G-01": {"status": "dev_pass"}},
                                                           audits={"G-01": {"ok": False}},
                                                           verdicts={"G-01": {"status": "pass"}})), "pass")
        self.assertEqual(state.status_of("G-01", self.st(verdicts={"G-01": {"status": "pending"}})), "none")

    def test_counts_four_columns(self):
        st = self.st(selftests={"G-01": {"status": "dev_pass"}, "H-01": {"status": "dev_pass"}, "U-W01": {"status": "in_progress"}},
                     audits={"H-01": {"ok": False}}, verdicts={"G-01": {"status": "pass"}})
        c = state.counts(self.d, st)
        self.assertEqual((c["total"], c["dev_pass"], c["pass"], c["fail"], c["weak"], c["in_progress"]), (3, 2, 1, 0, 1, 1))
        self.assertEqual(state.counts(self.d, st, milestone="M1")["total"], 2)

    def test_failing_lists_fail_and_block(self):
        st = self.st(verdicts={"G-01": {"status": "fail", "note": "第 2 步没过"}, "H-01": {"status": "block"}})
        ids = [f["id"] for f in state.failing(self.d, st)]
        self.assertEqual(ids, ["G-01", "H-01"])
        self.assertEqual(state.failing(self.d, st)[0]["note"], "第 2 步没过")

class GateTests(StateBase):
    def st(self, **k):
        base = {c: {} for c in state.COLLECTIONS}; base.update(k); return base
    def test_gate_lists_missing_p0_and_signoff(self):
        gaps = state.gate(self.d, self.st(), "M1")
        self.assertTrue(any("U-W01" in g for g in gaps)); self.assertTrue(any("签字" in g for g in gaps))
        self.assertFalse(any("H-01" in g for g in gaps))  # P1 不是闸门条件
        self.assertTrue(any("M0" in g and "签字" in g for g in gaps))  # after 前置
    def test_gate_passes(self):
        st = self.st(verdicts={"U-W01": {"status": "pass"}}, signoffs={"M1": {"signed": True}, "M0": {"signed": True}})
        self.assertEqual(state.gate(self.d, st, "M1"), [])
    def test_gate_unknown_milestone(self):
        self.assertTrue(any("未登记" in g for g in state.gate(self.d, self.st(), "M9")))


class FinalReviewStateTests(StateBase):
    def st(self, **k):
        base = {c: {} for c in state.COLLECTIONS}; base.update(k); return base
    def test_unknown_verdict_status_ignored(self):
        st = self.st(selftests={"G-01": {"status": "dev_pass"}}, verdicts={"G-01": {"status": "maybe"}})
        self.assertEqual(state.status_of("G-01", st), "ready")
        self.assertEqual(state.status_of("G-01", self.st(verdicts={"G-01": {"status": "approved"}})), "none")
        for s in ("pass", "fail", "block"):
            self.assertEqual(state.status_of("G-01", self.st(verdicts={"G-01": {"status": s}})), s)
    def test_evidence_path_screened(self):
        with self.assertRaises(ValueError):
            state.record_selftest(self.tmp, self.d, "G-01", "dev_pass", "a", "", [{"text": "ok", "path": "a.png?token=abc"}])

if __name__ == "__main__": unittest.main()
