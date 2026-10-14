import os
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]

class SkillDocTests(unittest.TestCase):
    def test_every_subcommand_in_skill_exists_in_cli(self):
        doc = (ROOT / "skills" / "acceptance-board" / "SKILL.md").read_text(encoding="utf-8")
        used = set(re.findall(r"\bacc ([a-z-]+)", doc))
        help_out = subprocess.run([str(ROOT / "scripts" / "acceptance" / "acc"), "--help"], capture_output=True, text=True).stdout
        for cmd in used:
            self.assertIn(cmd, help_out, f"SKILL.md 用了 acc {cmd},CLI 没有")

    def test_claude_md_lists_skill(self):
        self.assertIn("acceptance-board", (ROOT / "CLAUDE.md").read_text(encoding="utf-8"))

    def test_symlink_installed(self):
        p = Path.home() / ".claude" / "skills" / "acceptance-board" / "SKILL.md"
        self.assertTrue(p.is_symlink())
        self.assertTrue(os.readlink(p).endswith("skills/acceptance-board/SKILL.md"))

if __name__ == "__main__":
    unittest.main()
