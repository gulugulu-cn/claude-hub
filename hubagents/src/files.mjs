// 列出要检查的文件。
//
// 优先 `git ls-files -co --exclude-standard`：已跟踪 + 未跟踪但没被 .gitignore 忽略的。
// 被忽略的不检查 —— 那正是项目自己声明「不进仓库」的东西。
// 不是 git 仓库时退回文件系统遍历（跳过 .git 和 ignore.buildDirs）。
// 两条路都**不跟随符号链接**：链接本身算一个条目。
import { execFileSync } from 'node:child_process';
import { lstatSync, readdirSync } from 'node:fs';
import { join, relative } from 'node:path';

export function listFiles(root, buildDirs = []) {
  try {
    const out = execFileSync('git', ['ls-files', '-co', '--exclude-standard', '-z'], {
      cwd: root,
      encoding: 'utf8',
      maxBuffer: 256 * 1024 * 1024,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    // git 对已删除但未提交的文件仍会列出，过滤掉磁盘上不存在的。
    return out
      .split('\0')
      .filter(Boolean)
      .filter((rel) => {
        try {
          lstatSync(join(root, rel));
          return true;
        } catch {
          return false;
        }
      });
  } catch {
    return walk(root, root, new Set(['.git', ...buildDirs]));
  }
}

/**
 * 被 .gitignore 忽略、但磁盘上确实存在的条目（目录以 `/` 结尾，整个目录只列一次）。
 * 它们不参与位置检查，但要**看得见**：AI 常在开发目录里建 scratch/、tmp/、*.log 再顺手加进
 * .gitignore —— 只看 git 管理的文件，这类东西永远藏着。
 */
export function listIgnored(root) {
  try {
    const out = execFileSync('git', ['ls-files', '-o', '-i', '--exclude-standard', '--directory', '-z'], {
      cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'],
    });
    return out.split('\0').filter(Boolean).sort();
  } catch {
    return [];
  }
}

export function isGitRepo(root) {
  try {
    execFileSync('git', ['rev-parse', '--is-inside-work-tree'], { cwd: root, stdio: ['ignore', 'pipe', 'ignore'] });
    return true;
  } catch {
    return false;
  }
}

/** 已跟踪、但有未提交改动的文件（工作区或暂存区相对 HEAD 有变化）。「留下没提交的东西」包括改了没提交的。 */
export function listModified(root) {
  try {
    const out = execFileSync('git', ['status', '--porcelain', '-z', '--untracked-files=no'], {
      cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'],
    });
    const set = new Set();
    const parts = out.split('\0');
    for (let i = 0; i < parts.length; i++) {
      const entry = parts[i];
      if (entry.length < 4) continue;
      set.add(entry.slice(3));
      if (entry[0] === 'R' || entry[0] === 'C') i++; // 改名/复制后面跟着原路径
    }
    return set;
  } catch {
    return new Set();
  }
}

/** 暂存区里新增或修改的文件（提交闸只判这些的位置和命名）。删除的不算。 */
export function listStaged(root) {
  try {
    const out = execFileSync('git', ['diff', '--cached', '--name-only', '--diff-filter=ACMR', '-z'], {
      cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'],
    });
    return new Set(out.split('\0').filter(Boolean));
  } catch {
    return new Set();
  }
}

/** 已在磁盘上但还没提交给 git 的文件（未被忽略的那部分）。 */
export function listUntracked(root) {
  try {
    const out = execFileSync('git', ['ls-files', '-o', '--exclude-standard', '-z'], {
      cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'],
    });
    return new Set(out.split('\0').filter(Boolean));
  } catch {
    return new Set();
  }
}

function walk(root, dir, skip) {
  const out = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (skip.has(entry.name)) continue;
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walk(root, full, skip));
    else out.push(relative(root, full)); // 文件和符号链接都算条目，不进链接
  }
  return out;
}
