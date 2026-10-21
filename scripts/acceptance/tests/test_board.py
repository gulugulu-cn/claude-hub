import json, sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, board

FIX = Path(__file__).parent / "fixtures" / "mini"

class BoardTests(unittest.TestCase):
    def setUp(self):
        self.d = schema.load_items(FIX / "items.json")
        self.t = board.TEMPLATE_PATH.read_text(encoding="utf-8")

    def test_template_has_required_markers(self):
        for s in ("{{TITLE}}", "{{SUBTITLE}}", "{{STORAGE_KEY}}", "{{ENV_UI}}", "/*__DATA__*/null",
                  "/*__STATE__*/null", "weak:{t:'证据不足'", "sub('audits','audits')", "S.audits[i.id]",
                  "fetch('/api/state'", "j.acc_serve!==1", "fetch('/api/write'", "本地保存(写入项目 docs/acceptance/state)", "probeLocal();return}"):
            self.assertIn(s, self.t, s)
        self.assertTrue(self.t.startswith('<meta charset="utf-8">'))
        for bad in ("artux", "v3tab", "云验证机", "云机"):
            self.assertNotIn(bad, self.t, bad)

    def test_render_replaces_everything(self):
        out = board.render_board(self.d, self.t)
        self.assertNotIn("{{", out)
        self.assertIn("<title>demo 验收台</title>", out)
        self.assertIn("'demotab'", out)
        self.assertIn("本地 dev server(Chrome 1280 宽)", out)
        self.assertIn('"id":"G-01"', out)
        self.assertIn("const PRELOAD = null;", out)

    def test_render_escapes_closing_tags_in_data(self):
        self.d["items"][0]["desc"] = "含 </script> 的描述"
        out = board.render_board(self.d, self.t)
        self.assertIn("<\\/script> 的描述", out)
        self.assertNotIn("含 </script>", out)

    def test_render_with_state_preloads(self):
        st = {"selftests": {"G-01": {"status": "dev_pass"}}, "audits": {"G-01": {"ok": False, "reasons": ["diff 未触及"]}}}
        out = board.render_board(self.d, self.t, state=st)
        self.assertIn('"audits":{"G-01":{"ok":false', out)
        self.assertNotIn("const PRELOAD = null;", out)

    def test_storage_key_is_slug(self):
        self.d["project"] = "My Proj/v3"
        self.assertEqual(board.placeholders(self.d)["STORAGE_KEY"], "my-proj-v3")


class FinalReviewBoardTests(unittest.TestCase):
    def setUp(self): self.t = board.TEMPLATE_PATH.read_text(encoding="utf-8")
    def test_status_guard_and_escaped_ids(self):
        self.assertIn("['pass','fail','block'].includes(", self.t)
        self.assertNotIn('data-id="${i.id}"', self.t); self.assertNotIn('<span class="id">${i.id}</span>', self.t)
        self.assertNotIn('<span class="mono muted" style="font-weight:400">${i.id}</span>', self.t)
        self.assertIn("开发方自测证据", self.t); self.assertNotIn("我的自测证据", self.t)

if __name__ == "__main__": unittest.main()
