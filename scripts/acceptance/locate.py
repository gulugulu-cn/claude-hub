"""找到项目的 acceptance 目录。优先级:显式参数 > ACC_DIR > <git 根>/docs/acceptance > ./docs/acceptance。"""
import os, subprocess
from pathlib import Path

def git_root(cwd: Path) -> Path | None:
    try:
        out = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=cwd,
                             capture_output=True, text=True, check=True).stdout.strip()
        return Path(out) if out else None
    except Exception:
        return None

def acceptance_dir(explicit: str | None = None, cwd: Path | None = None) -> Path:
    cwd = cwd or Path.cwd()
    if explicit: return Path(explicit).expanduser().resolve()
    env = os.environ.get("ACC_DIR")
    if env: return Path(env).expanduser().resolve()
    root = git_root(cwd) or cwd
    return (root / "docs" / "acceptance").resolve()
