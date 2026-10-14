import json, re, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema

T = Path(__file__).resolve().parents[3] / "skills" / "acceptance-board" / "templates"

class TemplateTests(unittest.TestCase):
    def test_files_exist(self):
        for n in ("01-开发规范.template.md", "02-head.template.md", "items.example.json", "board.template.html"):
            self.assertTrue((T / n).exists(), n)
    def test_02_head_ends_with_blank_line(self):
        self.assertTrue((T / "02-head.template.md").read_text(encoding="utf-8").endswith("## 2. 逐页标准\n\n")
                        or (T / "02-head.template.md").read_text(encoding="utf-8").endswith("。\n\n"))
    def test_02_head_has_20_ug(self):
        self.assertEqual(len(re.findall(r"^\| UG-\d\d \|", (T / "02-head.template.md").read_text(encoding="utf-8"), re.M)), 20)
    def test_example_items_valid_after_placeholder_fill(self):
        raw = (T / "items.example.json").read_text(encoding="utf-8").replace("{{PROJECT}}", "demo").replace("{{DATE}}", "2026-01-01")
        data = schema.apply_defaults(json.loads(raw))
        self.assertEqual(schema.validate(data), [])
    def test_01_mentions_acc_commands(self):
        t = (T / "01-开发规范.template.md").read_text(encoding="utf-8")
        for s in ("acc selftest", "acc gate", "acc failing", "对应验收条目编号"): self.assertIn(s, t)

if __name__ == "__main__": unittest.main()
