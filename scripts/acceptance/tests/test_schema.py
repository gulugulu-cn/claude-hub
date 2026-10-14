import json, sys, unittest, tempfile, io, contextlib
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import schema, cli

FIX = Path(__file__).parent / "fixtures" / "mini" / "items.json"

class LoadTests(unittest.TestCase):
    def test_load_fills_defaults(self):
        d = schema.load_items(FIX)
        h = next(i for i in d["items"] if i["id"] == "H-01")
        self.assertEqual(h["files"], [])
        self.assertIsNone(h["check"])
        self.assertEqual(h["origin"], "prd")
        self.assertEqual(h["evidence"], [])
        self.assertEqual(d["doc"]["title_03"], "demo 功能点与验收标准")

    def test_load_default_doc_when_missing(self):
        d = schema.load_items(FIX)
        d.pop("doc")
        d = schema.apply_defaults(d)
        self.assertEqual(d["doc"]["title_03"], "demo 功能点与验收标准")
        self.assertIn("验证方式", d["doc"]["verify_legend"])

class StructureTests(unittest.TestCase):
    def test_structure_errors_all_cases(self):
        errs = schema.structure_errors({"items": ["x"], "modules": 5, "milestones": ["x"]})
        self.assertIn("items[0]: 必须是对象", errs)
        self.assertIn("modules 必须是列表", errs)
        self.assertIn("milestones[0]: 必须是对象", errs)
        errs = schema.structure_errors({"milestones": [{"id": "M0", "after": 5}]})
        self.assertIn("milestones[0]: after 必须是列表", errs)

    def test_structure_errors_null_is_error(self):
        self.assertIn("items 必须是列表", schema.structure_errors({"items": None}))
        self.assertIn("modules 必须是列表", schema.structure_errors({"modules": None}))
        self.assertIn("milestones[0]: after 必须是列表",
                      schema.structure_errors({"milestones": [{"id": "M0", "after": None}]}))

    def test_structure_errors_valid_fixture(self):
        with open(FIX, encoding="utf-8") as f:
            raw = json.load(f)
        self.assertEqual(schema.structure_errors(raw), [])

class ValidateTests(unittest.TestCase):
    def setUp(self):
        self.d = schema.load_items(FIX)

    def test_fixture_is_valid(self):
        self.assertEqual(schema.validate(self.d), [])

    def test_duplicate_id(self):
        self.d["items"].append(dict(self.d["items"][0]))
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "重复" in e for e in errs), errs)

    def test_unknown_milestone_and_module(self):
        self.d["items"][0]["milestone"] = "M9"
        self.d["items"][1]["module"] = "ZZ"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "milestone" in e and "M9" in e for e in errs), errs)
        self.assertTrue(any("H-01" in e and "module" in e and "ZZ" in e for e in errs), errs)

    def test_empty_steps_expect_verify(self):
        self.d["items"][0]["steps"] = []
        self.d["items"][1]["expect"] = []
        self.d["items"][2]["verify"] = []
        errs = schema.validate(self.d)
        for key, iid in (("steps", "G-01"), ("expect", "H-01"), ("verify", "U-W01")):
            self.assertTrue(any(iid in e and key in e for e in errs), (key, errs))

    def test_forbidden_words_in_expect(self):
        self.d["items"][0]["expect"].append("两类回复都符合预期")
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "不可观测词" in e and "符合预期" in e for e in errs), errs)
        self.assertEqual(schema.validate(self.d, allow_vague=True), [])
        self.assertTrue(any("符合预期" in w for w in schema.warnings(self.d, allow_vague=True)))

    def test_zhengchang_is_warning_not_error(self):
        self.d["items"][0]["expect"].append("bot 收发正常")
        self.assertEqual(schema.validate(self.d), [])
        ws = schema.warnings(self.d)
        self.assertTrue(any("G-01" in w and "正常" in w for w in ws), ws)

    def test_verify_must_be_list(self):
        self.d["items"][0]["verify"] = "单测"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "verify" in e and "列表" in e for e in errs), errs)

    def test_bad_priority(self):
        self.d["items"][0]["priority"] = "P5"
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "priority" in e for e in errs), errs)

    def test_config_duplicate_id(self):
        self.d["config"].append(dict(self.d["config"][0]))
        errs = schema.validate(self.d)
        self.assertTrue(any("C-01" in e and "重复" in e for e in errs), errs)

    def test_missing_module_id(self):
        self.d["modules"].append({"name": "X", "desc": "test"})
        errs = schema.validate(self.d)
        self.assertTrue(any("缺 id" in e and "modules" in e for e in errs), errs)

    def test_missing_milestone_id(self):
        self.d["milestones"].append({"name": "M9", "desc": "test"})
        errs = schema.validate(self.d)
        self.assertTrue(any("缺 id" in e and "milestones" in e for e in errs), errs)

    def test_non_string_expect_element(self):
        self.d["items"][0]["expect"].append(123)
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "字符串" in e for e in errs), errs)

    def test_non_string_item_id(self):
        self.d["items"][0]["id"] = 123
        errs = schema.validate(self.d)
        self.assertTrue(any("字符串" in e and "id" in e for e in errs), errs)

    def test_non_string_module(self):
        self.d["items"][1]["module"] = 123
        errs = schema.validate(self.d)
        self.assertTrue(any("H-01" in e and "字符串" in e and "module" in e for e in errs), errs)

    def test_non_string_milestone(self):
        self.d["items"][0]["milestone"] = 123
        errs = schema.validate(self.d)
        self.assertTrue(any("G-01" in e and "字符串" in e and "milestone" in e for e in errs), errs)

    def test_non_dict_module(self):
        self.d["modules"].append("not a dict")
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是对象" in e and "modules" in e for e in errs), errs)

    def test_non_string_module_id(self):
        self.d["modules"][0]["id"] = ["list"]
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是字符串" in e and "modules" in e and "id" in e for e in errs), errs)

    def test_non_dict_milestone(self):
        self.d["milestones"].append("not a dict")
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是对象" in e and "milestones" in e for e in errs), errs)

    def test_non_string_milestone_id(self):
        self.d["milestones"][0]["id"] = 123
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是字符串" in e and "milestones" in e and "id" in e for e in errs), errs)

    def test_non_dict_item(self):
        self.d["items"].append("not a dict")
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是对象" in e and "items" in e for e in errs), errs)

    def test_non_dict_config(self):
        self.d["config"].append(123)
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是对象" in e and "config" in e for e in errs), errs)

    def test_non_string_config_id(self):
        self.d["config"][0]["id"] = {"nested": "dict"}
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是字符串" in e and "config" in e and "id" in e for e in errs), errs)

    def test_non_string_config_milestone(self):
        self.d["config"][0]["milestone"] = []
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是字符串" in e and "C-01" in e and "milestone" in e for e in errs), errs)

    def test_non_string_milestone_after_element(self):
        self.d["milestones"][1]["after"] = ["M0", 123]
        errs = schema.validate(self.d)
        self.assertTrue(any("必须是字符串" in e and "after" in e and "M1" in e for e in errs), errs)

class CliTests(unittest.TestCase):
    def test_validate_missing_items_json(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            old_stdout = sys.stdout
            sys.stdout = io.StringIO()
            try:
                ret = cli.main(["--dir", tmpdir, "validate"])
                output = sys.stdout.getvalue()
            finally:
                sys.stdout = old_stdout
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", output)

    def test_validate_invalid_json(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            items_file = Path(tmpdir) / "items.json"
            items_file.write_text("{", encoding="utf-8")
            old_stdout = sys.stdout
            sys.stdout = io.StringIO()
            try:
                ret = cli.main(["--dir", tmpdir, "validate"])
                output = sys.stdout.getvalue()
            finally:
                sys.stdout = old_stdout
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", output)

    def test_validate_non_object_json(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            items_file = Path(tmpdir) / "items.json"
            items_file.write_text("[]", encoding="utf-8")
            old_stdout = sys.stdout
            sys.stdout = io.StringIO()
            try:
                ret = cli.main(["--dir", tmpdir, "validate"])
                output = sys.stdout.getvalue()
            finally:
                sys.stdout = old_stdout
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", output)

    def test_validate_items_not_list(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            items_file = Path(tmpdir) / "items.json"
            items_file.write_text('{"items":["x"]}', encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                ret = cli.main(["--dir", tmpdir, "validate"])
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", out.getvalue())
            self.assertIn("items[0]: 必须是对象", out.getvalue())

    def test_validate_modules_not_list(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            items_file = Path(tmpdir) / "items.json"
            items_file.write_text('{"items":[{"id":"a"}],"modules":5}', encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                ret = cli.main(["--dir", tmpdir, "validate"])
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", out.getvalue())
            self.assertIn("modules 必须是列表", out.getvalue())

    def test_validate_milestone_after_not_list(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            items_file = Path(tmpdir) / "items.json"
            items_file.write_text('{"milestones":[{"id":"M0","after":5}]}', encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                ret = cli.main(["--dir", tmpdir, "validate"])
            self.assertEqual(ret, 1)
            self.assertIn("无法读取", out.getvalue())
            self.assertIn("milestones[0]: after 必须是列表", out.getvalue())

    def _run_bad(self, text, fragment):
        with tempfile.TemporaryDirectory() as tmpdir:
            (Path(tmpdir) / "items.json").write_text(text, encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                ret = cli.main(["--dir", tmpdir, "validate"])
            self.assertEqual(ret, 1)
            self.assertIn("✗ 无法读取", out.getvalue())
            self.assertIn(fragment, out.getvalue())

    def test_validate_milestones_entry_not_object(self):
        self._run_bad('{"milestones":["x"]}', "milestones[0]: 必须是对象")

    def test_validate_items_null(self):
        self._run_bad('{"items":null}', "items 必须是列表")

    def test_validate_milestone_after_null(self):
        self._run_bad('{"milestones":[{"id":"M0","after":null}]}', "milestones[0]: after 必须是列表")


class FinalReviewValidateTests(unittest.TestCase):
    def setUp(self):
        self.d = schema.load_items(FIX)

    def has(self, frag):
        errs = schema.validate(self.d)
        self.assertTrue(any(frag in e for e in errs), errs)

    def test_defaults_generated_at_and_version(self):
        raw = json.loads(FIX.read_text(encoding="utf-8")); raw.pop("generated_at", None); raw.pop("version", None)
        d = schema.apply_defaults(raw)
        self.assertRegex(d["generated_at"], r"^\d{4}-\d{2}-\d{2}$"); self.assertEqual(d["version"], "1.0")
        self.assertEqual(schema.validate(d), [])

    def test_env_doc_must_be_objects(self):
        self.assertIn("env 必须是对象", schema.structure_errors({"env": "x"}))
        self.assertIn("doc 必须是对象", schema.structure_errors({"doc": "x"}))
        self.assertEqual(schema.structure_errors({"env": {}, "doc": {}}), [])

    def test_text_fields_must_be_strings(self):
        for k in ("title", "desc", "pre", "prd"):
            d = schema.load_items(FIX); d["items"][0][k] = ["a"]
            errs = schema.validate(d); self.assertTrue(any(f"{k} 必须是字符串" in e for e in errs), (k, errs))

    def test_list_elements_must_be_strings(self):
        for k in ("steps", "expect", "verify", "files"):
            d = schema.load_items(FIX); d["items"][0][k] = [None] if k == "files" else d["items"][0][k] + [None]
            errs = schema.validate(d); self.assertTrue(any(k in e and "字符串" in e for e in errs), (k, errs))

    def test_duplicate_module_and_milestone_ids(self):
        self.d["modules"].append(dict(self.d["modules"][0])); self.has("模块 id 重复")
        self.d = schema.load_items(FIX); self.d["milestones"].append(dict(self.d["milestones"][0])); self.has("里程碑 id 重复")

    def test_config_title_desc_strings(self):
        self.d["config"].append({"id": "C-99", "milestone": self.d["milestones"][0]["id"], "title": ["x"], "desc": 1})
        self.has("C-99: title 必须是字符串"); self.has("C-99: desc 必须是字符串")

    def test_unsafe_ids_rejected(self):
        self.d["items"][0]["id"] = "登录-01"; self.has("登录-01: id 只能用 ASCII 字母数字 _ - . ~ : @ +")
        self.d = schema.load_items(FIX); self.d["modules"][0]["id"] = "模块"; self.has("模块: id 只能用")
        self.d = schema.load_items(FIX); self.d["milestones"][0]["id"] = "里程"; self.has("里程: id 只能用")
        self.d = schema.load_items(FIX); self.d["config"].append({"id": "配 置", "milestone": self.d["milestones"][0]["id"], "title": "t", "desc": "d"})
        self.has("配 置: id 只能用")

    def test_safe_id_defined_in_schema(self):
        self.assertTrue(schema.SAFE_ID.match("A2-01.x~:@+_")); self.assertFalse(schema.SAFE_ID.match("a b"))

if __name__ == "__main__":
    unittest.main()
