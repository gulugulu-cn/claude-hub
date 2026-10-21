import json, os, shutil, subprocess, sys, tempfile, unittest
from pathlib import Path

ACC = Path(__file__).resolve().parents[1] / "acc"
FIX = Path(__file__).parent / "fixtures" / "mini"

def run(*args, cwd=None, env=None):
    e = dict(os.environ); e.pop("ACC_DIR", None); e.update(env or {})
    return subprocess.run([str(ACC), *args], capture_output=True, text=True, cwd=cwd, env=e)

class CliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.acc = self.tmp / "docs" / "acceptance"
        subprocess.run(["git", "init", "-q"], cwd=self.tmp, check=True)
    def tearDown(self): shutil.rmtree(self.tmp)

    def test_init_then_validate_build(self):
        r = run("init", "--project", "demo", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        for n in ("items.json", "01-开发规范.md", "02-head.md", "state/selftests.json", "state/audits.json", "state/outbox.json", "state/.gitignore"):
            self.assertTrue((self.acc / n).exists(), n)
        self.assertIn("demo", (self.acc / "01-开发规范.md").read_text(encoding="utf-8"))
        self.assertNotIn("{{PROJECT}}", (self.acc / "items.json").read_text(encoding="utf-8"))
        self.assertEqual(run("validate", cwd=self.tmp).returncode, 0)
        r = run("build", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        for n in ("02-UI验收标准.md", "03-功能点与验收标准.md", "board.html"): self.assertTrue((self.acc / n).exists(), n)
        self.assertTrue((self.acc / "board.html").read_text(encoding="utf-8").startswith('<meta charset="utf-8">'))

    def test_init_does_not_overwrite(self):
        run("init", "--project", "demo", cwd=self.tmp)
        (self.acc / "items.json").write_text("{}", encoding="utf-8")
        run("init", "--project", "demo", cwd=self.tmp)
        self.assertEqual((self.acc / "items.json").read_text(encoding="utf-8"), "{}")

    def test_build_fails_on_invalid(self):
        run("init", "--project", "demo", cwd=self.tmp)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8")); d["items"][0]["steps"] = []
        (self.acc / "items.json").write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")
        r = run("build", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("steps", r.stdout + r.stderr)
        self.assertFalse((self.acc / "board.html").exists())

    def test_dir_flag_and_env(self):
        alt = self.tmp / "方案" / "acc"; alt.mkdir(parents=True)
        self.assertEqual(run("--dir", str(alt), "init", "--project", "x", cwd=self.tmp).returncode, 0)
        self.assertTrue((alt / "items.json").exists())
        self.assertEqual(run("validate", cwd=self.tmp, env={"ACC_DIR": str(alt)}).returncode, 0)

    def test_selftest_status_failing_gate(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("selftest", "G-01", "--status", "dev_pass", "--note", "ok", "--evidence", "npm test 过", "--path", "docs/acceptance/evidence/g01.png", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr)
        st = json.loads((self.acc / "state" / "selftests.json").read_text(encoding="utf-8"))
        self.assertEqual(st["G-01"]["evidence"][0]["path"], "docs/acceptance/evidence/g01.png")
        self.assertEqual(run("selftest", "G-99", "--status", "dev_pass", cwd=self.tmp).returncode, 2)
        self.assertEqual(run("selftest", "G-01", "--status", "dev_pass", "--note", "password=abc", cwd=self.tmp).returncode, 3)
        r = run("status", "--json", cwd=self.tmp); c = json.loads(r.stdout)
        self.assertEqual(c["counts"]["dev_pass"], 1); self.assertEqual(c["items"]["G-01"], "ready")
        self.assertEqual(run("failing", cwd=self.tmp).returncode, 0)
        (self.acc / "state" / "verdicts.json").write_text(json.dumps({"G-01": {"status": "fail", "note": "x", "at": "2026-10-14T20:00:00+08:00"}}), encoding="utf-8")
        r = run("failing", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("G-01", r.stdout)
        r = run("gate", "M0", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("G-01", r.stdout)

    def test_push_pull_roundtrip(self):
        run("init", "--project", "demo", cwd=self.tmp)
        run("selftest", "G-01", "--status", "dev_pass", cwd=self.tmp)
        r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0)
        self.assertIn('"collection": "selftests"', r.stdout); self.assertIn("batch 1/1", r.stdout)
        self.assertEqual(run("push", "--done", cwd=self.tmp).returncode, 0)
        self.assertEqual(json.loads((self.acc / "state" / "outbox.json").read_text()), [])
        p = self.acc / "state" / "_pull" / "verdicts"; p.mkdir(parents=True)
        (p / "G-01.json").write_text(json.dumps({"id": "G-01", "data": {"status": "pass", "at": "2026-10-14T21:00:00+08:00"}, "version": 1}), encoding="utf-8")
        r = run("pull", cwd=self.tmp); self.assertEqual(r.returncode, 0); self.assertIn("verdicts", r.stdout)
        self.assertEqual(json.loads((self.acc / "state" / "verdicts.json").read_text(encoding="utf-8"))["G-01"]["status"], "pass")

    def test_publish_writes_board_json(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("publish", cwd=self.tmp); self.assertIn("Artifact", r.stdout); self.assertIn("capabilities", r.stdout)
        run("publish", "--url", "https://claude.ai/artifact/abc", cwd=self.tmp)
        self.assertEqual(json.loads((self.acc / "board.json").read_text())["artifact_url"], "https://claude.ai/artifact/abc")

    def test_import_json(self):
        run("init", "--project", "demo", cwd=self.tmp)
        src = json.loads((FIX / "items.json").read_text(encoding="utf-8")); src.pop("doc"); src.pop("project")
        p = self.tmp / "legacy.json"; p.write_text(json.dumps(src, ensure_ascii=False), encoding="utf-8")
        src["items"][0]["expect"].append("两类回复都符合预期")
        p.write_text(json.dumps(src, ensure_ascii=False), encoding="utf-8")
        self.assertEqual(run("import-json", str(p), cwd=self.tmp).returncode, 1)
        r = run("import-json", str(p), "--project", "artux v3", "--json-name", "acceptance-items.json", "--allow-vague", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stderr); self.assertIn("△", r.stdout)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8"))
        self.assertEqual(d["project"], "artux v3"); self.assertEqual(d["doc"]["json_name"], "acceptance-items.json")
        self.assertEqual(d["items"][1]["files"], [])

    def test_no_traceback_on_bad_input(self):
        run("init", "--project", "demo", cwd=self.tmp)
        (self.acc / "items.json").write_text("[1, 2", encoding="utf-8")
        for args in (("validate",), ("build",), ("status",), ("failing",), ("gate", "M0"), ("selftest", "G-01", "--status", "dev_pass"), ("extract",)):
            r = run(*args, cwd=self.tmp)
            self.assertEqual(r.returncode, 1, args); self.assertIn("✗ 无法读取", r.stdout); self.assertNotIn("Traceback", r.stderr, args)
        bad = self.tmp / "bad.json"; bad.write_text("not json", encoding="utf-8")
        r = run("import-json", str(bad), cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertNotIn("Traceback", r.stderr)
        r = run("import-json", str(self.tmp / "missing.json"), cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertNotIn("Traceback", r.stderr)

    def test_corrupt_state_no_traceback(self):
        run("init", "--project", "demo", cwd=self.tmp)
        (self.acc / "state" / "verdicts.json").write_text("{oops", encoding="utf-8")
        p = self.acc / "state" / "_pull" / "verdicts"; p.mkdir(parents=True)
        (p / "G-01.json").write_text(json.dumps({"status": "pass", "at": "2026-10-14T21:00:00+08:00"}), encoding="utf-8")
        for args in (("status",), ("failing",), ("build", "--with-state"), ("pull",), ("gate", "M0")):
            r = run(*args, cwd=self.tmp)
            self.assertEqual(r.returncode, 1, args); self.assertIn("状态文件损坏", r.stdout + r.stderr, args)
            self.assertNotIn("Traceback", r.stderr, args)

    def test_pull_skipped_not_a_collection(self):
        run("init", "--project", "demo", cwd=self.tmp)
        p = self.acc / "state" / "_pull" / "verdicts"; p.mkdir(parents=True)
        (p / "bad.json").write_text("{nope", encoding="utf-8")
        r = run("pull", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("△ 跳过", r.stdout)
        self.assertFalse([l for l in r.stdout.splitlines() if l.startswith("_skipped")])
        self.assertNotIn("Traceback", r.stderr)

    def test_invalid_items_stop_downstream(self):
        run("init", "--project", "demo", cwd=self.tmp)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8")); d["items"][0].pop("milestone")
        (self.acc / "items.json").write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")
        for args in (("status",), ("failing",), ("gate", "M0"), ("selftest", "G-01", "--status", "in_progress")):
            r = run(*args, cwd=self.tmp)
            self.assertEqual(r.returncode, 1, args); self.assertIn("先跑 acc validate", r.stdout, args)
            self.assertNotIn("Traceback", r.stderr, args)

    def test_push_malformed_board_json(self):
        run("init", "--project", "demo", cwd=self.tmp)
        run("selftest", "G-01", "--status", "dev_pass", cwd=self.tmp)
        for body in ("[1]", "{}"):
            (self.acc / "board.json").write_text(body, encoding="utf-8")
            r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("<先 acc publish --url>", r.stdout); self.assertNotIn("Traceback", r.stderr)
            r = run("publish", cwd=self.tmp); self.assertEqual(r.returncode, 0); self.assertNotIn("Traceback", r.stderr)

    def test_push_all_skipped(self):
        run("init", "--project", "demo", cwd=self.tmp)
        (self.acc / "state" / "outbox.json").write_text(json.dumps([{"collection": "selftests", "doc_id": "NOPE"}]), encoding="utf-8")
        r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("△ outbox 有 1 条找不到对应文档", r.stdout)

    def test_extract_bad_ledger(self):
        run("init", "--project", "demo", cwd=self.tmp)
        led = self.tmp / "ledger.json"; led.write_text('{"items": 5}', encoding="utf-8")
        r = run("extract", "--ledger", str(led), cwd=self.tmp)
        self.assertEqual(r.returncode, 1); self.assertIn("items 必须是列表", r.stdout); self.assertNotIn("Traceback", r.stderr)

    def test_extract_cmd(self):
        run("init", "--project", "demo", cwd=self.tmp)
        led = self.tmp / "ledger.json"
        led.write_text(json.dumps({"items": [{"id": "u1", "text": "能翻页", "origin": "userPrompt", "status": "open", "createdAt": 1}]}, ensure_ascii=False), encoding="utf-8")
        self.assertEqual(run("extract", "--ledger", str(led), cwd=self.tmp).returncode, 0)
        self.assertEqual(run("extract", "--ledger", str(led), cwd=self.tmp).returncode, 0)
        d = json.loads((self.acc / "items.json").read_text(encoding="utf-8"))
        self.assertEqual(len(d["drafts"]), 1)

    def test_help_lists_all(self):
        r = run("--help", cwd=self.tmp)
        for c in ("init", "validate", "build", "publish", "import-json", "selftest", "status", "failing", "gate", "push", "pull", "versions", "serve", "extract"):
            self.assertIn(c, r.stdout)

    def test_serve_check_starts_on_loopback_and_refuses_bad_items(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("serve", "--port", "0", "--check", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("本地验收台:http://127.0.0.1:", r.stdout); self.assertIn("by=local", r.stdout)
        (self.acc / "items.json").write_text("{", encoding="utf-8")
        r = run("serve", "--port", "0", "--check", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("无法读取", r.stdout)

    def test_versions_subcommand_and_push_done_records(self):
        run("init", "--project", "demo", cwd=self.tmp)
        r = run("versions", cwd=self.tmp); self.assertEqual(r.returncode, 0); self.assertIn("没有已知 version", r.stdout)
        r = run("versions", "selftests/G-01=2", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)
        r = run("versions", "selftests/G-01=x", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("✗", r.stdout); self.assertNotIn("Traceback", r.stderr)
        r = run("push", "--done", "--version", "verdicts/G-01=5", "--version", "selftests/G-01=3", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)
        r = run("versions", cwd=self.tmp)
        self.assertIn("selftests/G-01\t3", r.stdout); self.assertIn("verdicts/G-01\t5", r.stdout)
        v = json.loads((self.acc / "state" / "_versions.json").read_text(encoding="utf-8"))
        self.assertEqual(v, {"selftests/G-01": 3, "verdicts/G-01": 5})

    def test_push_warns_unknown_version(self):
        run("init", "--project", "demo", cwd=self.tmp)
        run("selftest", "G-01", "--status", "dev_pass", "--note", "x", cwd=self.tmp)
        p = self.acc / "state" / "_pull" / "selftests"; p.mkdir(parents=True)
        (p / "G-01.json").write_text(json.dumps({"status": "dev_pass", "at": "2020-01-01T00:00:00+08:00"}), encoding="utf-8")
        run("pull", cwd=self.tmp)
        r = run("versions", cwd=self.tmp); self.assertIn("未知", r.stdout)
        r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("线上已存在但本地不知道 version", r.stdout); self.assertIn("selftests/G-01", r.stdout); self.assertIn("acc versions", r.stdout)


class FinalReviewCliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.acc = self.tmp / "docs" / "acceptance"
        subprocess.run(["git", "init", "-q"], cwd=self.tmp, check=True)
        run("init", "--project", "demo", cwd=self.tmp)
    def tearDown(self): shutil.rmtree(self.tmp)
    def edit(self, fn):
        p = self.acc / "items.json"; d = json.loads(p.read_text(encoding="utf-8")); fn(d)
        p.write_text(json.dumps(d, ensure_ascii=False), encoding="utf-8")

    def test_vague_does_not_block_downstream_but_build_needs_flag(self):
        self.edit(lambda d: d["items"][0]["expect"].append("符合预期"))
        for args in (("status",), ("failing",), ("gate", "M0"), ("selftest", "G-01", "--status", "in_progress")):
            self.assertIn(run(*args, cwd=self.tmp).returncode, (0, 1), args)
            self.assertNotIn("先跑 acc validate", run(*args, cwd=self.tmp).stdout, args)
        self.assertEqual(run("status", cwd=self.tmp).returncode, 0)
        self.assertEqual(run("validate", cwd=self.tmp).returncode, 1)
        self.assertEqual(run("validate", "--allow-vague", cwd=self.tmp).returncode, 0)
        self.assertEqual(run("build", cwd=self.tmp).returncode, 1)
        r = run("build", "--allow-vague", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("符合预期", r.stdout)

    def test_selftest_url_attaches_to_latest_evidence(self):
        r = run("selftest", "G-01", "--status", "dev_pass", "--evidence", "甲", "--path", "a.png", "--evidence", "乙", "--url", "https://x.test/1", "--evidence", "丙", cwd=self.tmp)
        self.assertEqual(r.returncode, 0, r.stdout)
        ev = json.loads((self.acc / "state" / "selftests.json").read_text(encoding="utf-8"))["G-01"]["evidence"]
        self.assertEqual(ev, [{"text": "甲", "path": "a.png"}, {"text": "乙", "url": "https://x.test/1"}, {"text": "丙"}])

    def test_selftest_url_path_misplaced_rc3(self):
        for args in (("--url", "https://x.test", "--evidence", "甲"),
                     ("--evidence", "甲", "--url", "https://x.test/1", "--url", "https://x.test/2"),
                     ("--evidence", "甲", "--path", "a", "--path", "b")):
            r = run("selftest", "G-01", "--status", "dev_pass", *args, cwd=self.tmp)
            self.assertEqual(r.returncode, 3, args); self.assertIn("--url/--path 必须跟在对应的 --evidence 之后", r.stdout)
            self.assertNotIn("Traceback", r.stderr)

    def test_push_skips_unsafe_id_with_message(self):
        self.edit(lambda d: d["items"][0].update(id="登录-01"))
        (self.acc / "state" / "selftests.json").write_text(json.dumps({"登录-01": {"status": "dev_pass"}, "G-02": {"status": "dev_pass"}}), encoding="utf-8")
        (self.acc / "state" / "outbox.json").write_text(json.dumps([{"collection": "selftests", "doc_id": "登录-01"}, {"collection": "selftests", "doc_id": "G-02"}, {"collection": "bad", "doc_id": "x"}]), encoding="utf-8")
        r = run("push", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("△ 跳过不合法 id:登录-01", r.stdout); self.assertIn("△ 跳过不合法 outbox 项", r.stdout)
        self.assertIn("G-02", r.stdout); self.assertIn("if_version", r.stdout); self.assertIn("acc pull", r.stdout)

    def test_chinese_id_fails_validate(self):
        self.edit(lambda d: d["items"][0].update(id="登录-01"))
        r = run("validate", cwd=self.tmp); self.assertEqual(r.returncode, 1); self.assertIn("登录-01: id 只能用 ASCII", r.stdout)

    def test_pull_hint_mentions_limit_and_cursor(self):
        r = run("pull", cwd=self.tmp)
        self.assertIn('"limit":1000', r.stdout); self.assertIn("next_cursor", r.stdout)

    def test_bad_env_validate_ok_implies_build_ok(self):
        self.edit(lambda d: (d.pop("generated_at", None), d.__setitem__("env", "x")))
        self.assertEqual(run("validate", cwd=self.tmp).returncode, 1)
        self.edit(lambda d: (d.__setitem__("env", {}), d.pop("generated_at", None)))
        self.assertEqual(run("validate", cwd=self.tmp).returncode, 0)
        r = run("build", cwd=self.tmp); self.assertEqual(r.returncode, 0, r.stdout)

    def test_acc_rejects_old_python(self):
        fake = self.tmp / "bin"; fake.mkdir()
        (fake / "python3").write_text("#!/bin/bash\nif [ \"$1\" = -c ]; then exit 1; fi\necho 'Python 3.9.6'\n", encoding="utf-8")
        (fake / "python3").chmod(0o755)
        r = run("status", cwd=self.tmp, env={"PATH": f"{fake}:{os.environ['PATH']}"})
        self.assertEqual(r.returncode, 1); self.assertIn("acc 需要 python3 ≥ 3.11(当前 Python 3.9.6)", r.stderr)

if __name__ == "__main__": unittest.main()
