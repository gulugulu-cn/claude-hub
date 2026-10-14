import sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, render

FIX = Path(__file__).parent / "fixtures" / "mini"

def read(name): return (FIX / name).read_text(encoding="utf-8")

class RenderTests(unittest.TestCase):
    def setUp(self): self.d = schema.load_items(FIX / "items.json")

    def test_03_matches_expected_bytewise(self):
        self.assertEqual(render.render_03(self.d), read("expected-03.md"))

    def test_02_matches_expected_bytewise(self):
        self.assertEqual(render.render_02(self.d, read("02-head.md")), read("expected-02.md"))

    def test_03_uses_json_name_override(self):
        self.d["doc"]["json_name"] = "acceptance-items.json"
        self.assertIn("| 机器可读版 | `acceptance-items.json`(验收台读同一份) |", render.render_03(self.d))

    def test_02_drops_generic_standard_line_only(self):
        out = render.render_02(self.d, "")
        self.assertNotIn("满足通用标准", out)
        self.assertIn("- 出错显示原因并可重试", out)

    def test_02_without_page_items_is_just_head(self):
        self.d["items"] = [i for i in self.d["items"] if i["module"] != "U"]
        self.assertEqual(render.render_02(self.d, "HEAD\n\n"), "HEAD\n\n")

if __name__ == "__main__": unittest.main()
