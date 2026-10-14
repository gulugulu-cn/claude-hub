import json, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import extract

LEDGER = {"projectPath": "/x", "items": [
  {"id": "u1", "text": "移动端能翻页", "origin": "userPrompt", "status": "open", "acceptance": None, "createdAt": 2},
  {"id": "u2", "text": "跑 swift test", "origin": "plan", "status": "claimed", "acceptance": "swift test", "createdAt": 1},
  {"id": "u3", "text": "删掉的", "origin": "manual", "status": "dropped", "createdAt": 3},
  {"id": "u4", "text": "归档的", "origin": "assistantTask", "status": "open", "archivedAt": 5, "createdAt": 4},
]}

class ExtractTests(unittest.TestCase):
    def test_ledger_path(self):
        p = extract.ledger_path_for(Path("/Users/lizi/Documents/code/artux-agent"))
        self.assertEqual(p.name, "-Users-lizi-Documents-code-artux-agent.json")
        self.assertIn("Application Support/claude-hub/acceptance", str(p))
    def test_drafts(self):
        ds = extract.drafts_from_ledger(LEDGER)
        self.assertEqual([d["title"] for d in ds], ["跑 swift test", "移动端能翻页"])
        self.assertEqual(ds[0]["id"], "D-01"); self.assertEqual(ds[0]["origin"], "plan"); self.assertEqual(ds[0]["check"], "swift test")
        self.assertEqual(ds[1]["origin"], "prompt"); self.assertIsNone(ds[1]["check"])
    def test_merge_dedups(self):
        data = {"drafts": [{"id": "D-01", "source_id": "u2"}]}
        self.assertEqual(extract.merge_drafts(data, extract.drafts_from_ledger(LEDGER)), 1)
        self.assertEqual(len(data["drafts"]), 2)

    def test_malformed_shapes(self):
        self.assertEqual(extract.drafts_from_ledger({"items": 5}), [])
        self.assertEqual(extract.drafts_from_ledger({"items": ["x", 3, None]}), [])
        ds = extract.drafts_from_ledger({"items": [
            {"id": "a", "text": "A", "createdAt": "oops"}, {"id": "b", "text": "B", "createdAt": 1}]})
        self.assertEqual([d["title"] for d in ds], ["A", "B"])
        data = {"drafts": ["junk", None, {"id": "D-01", "source_id": "u2"}]}
        self.assertEqual(extract.merge_drafts(data, extract.drafts_from_ledger(LEDGER)), 1)

if __name__ == "__main__": unittest.main()
