// hubagents init：按仓库**现状**生成 .hubagents/ 初稿。
//
// 初稿只描述事实、不定规范：每个顶层目录一个槽位、照现状放行，接上就是 0 违规。
// 规范（命名、该放哪、上限）每个项目不一样，Hub 和检查器都没资格替项目定 ——
// 那一步交给在项目里运行的 AI 读项目自己的约定去收紧（Hub 的「复制给 AI 完善规范」）。
//
// 被忽略的东西里，只有公认的构建产物 / 系统杂物会被声明；其余的（日志、scratch、.env……）
// 故意不声明，接入后作为「被忽略但未声明」提醒出来 —— 那正是需要人看一眼的。
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, join } from 'node:path';
import { CONFIG_DIR } from './config.mjs';
import { listFiles, listIgnored } from './files.mjs';

const require = createRequire(import.meta.url);

// 各生态公认的构建产物 / 依赖 / 缓存目录名。只认名字完全相同的，并且磁盘上真的存在、被 git 忽略。
const BUILD_DIRS = new Set([
  'node_modules', 'dist', 'build', 'out', 'target', 'coverage',
  '.build', '.swiftpm', 'DerivedData', 'Pods',
  '.next', '.nuxt', '.output', '.svelte-kit', '.turbo', '.vite', '.parcel-cache',
  '.gradle', '.cxx', '.dart_tool',
  '__pycache__', '.venv', 'venv', '.pytest_cache', '.mypy_cache', '.ruff_cache', '.tox',
]);
const JUNK_FILES = new Set(['.DS_Store', 'Thumbs.db']);

const LANGUAGES = {
  ts: 'typescript', tsx: 'typescript', mts: 'typescript', js: 'javascript', jsx: 'javascript', mjs: 'javascript', cjs: 'javascript',
  vue: 'vue', svelte: 'svelte', go: 'go', py: 'python', swift: 'swift', kt: 'kotlin', kts: 'kotlin', java: 'java',
  rs: 'rust', rb: 'ruby', php: 'php', cs: 'csharp', dart: 'dart', c: 'c', h: 'c', cpp: 'cpp', cc: 'cpp', m: 'objective-c',
  sh: 'bash', sql: 'sql',
};

export class InitError extends Error {}

/** 按根目录的标志文件识别框架。只看文件在不在、package.json 里写了什么依赖。 */
export function detectFramework(root, rootFiles) {
  const has = (name) => rootFiles.includes(name);
  if (has('Package.swift')) return 'swiftpm';
  if (has('go.mod')) return 'go';
  if (has('package.json')) {
    let pkg = {};
    try {
      pkg = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
    } catch {
      // package.json 坏了也照样能生成初稿，框架只是用来显示。
    }
    const deps = { ...pkg.dependencies, ...pkg.devDependencies };
    if (pkg.workspaces || has('pnpm-workspace.yaml') || has('lerna.json') || has('turbo.json')) return 'node-monorepo';
    if (deps.next) return 'nextjs';
    if (deps.nuxt) return 'nuxt';
    if (deps.vue) return 'vue';
    if (deps.react) return 'react';
    return 'node';
  }
  if (has('pyproject.toml') || has('requirements.txt') || has('setup.py')) return 'python';
  if (has('Cargo.toml')) return 'rust';
  if (has('pubspec.yaml')) return 'flutter';
  if (rootFiles.some((f) => /^(settings|build)\.gradle(\.kts)?$/.test(f))) return 'android';
  try {
    if (readdirSync(root).some((f) => f.endsWith('.xcodeproj') || f.endsWith('.xcworkspace'))) return 'xcode';
  } catch {
    // 读不了根目录就当未知。
  }
  return 'unknown';
}

/** 按已跟踪文件的扩展名数，取占比 ≥5% 的语言，多的在前。 */
export function detectLanguages(files) {
  const counts = new Map();
  for (const rel of files) {
    const ext = rel.includes('.') ? rel.slice(rel.lastIndexOf('.') + 1).toLowerCase() : '';
    const lang = LANGUAGES[ext];
    if (lang) counts.set(lang, (counts.get(lang) ?? 0) + 1);
  }
  const total = [...counts.values()].reduce((a, b) => a + b, 0);
  return [...counts.entries()]
    .filter(([, n]) => n / total >= 0.05)
    .sort((a, b) => b[1] - a[1])
    .map(([lang]) => lang);
}

/**
 * 生成初稿（不写盘）。
 * @returns {{ framework, languages, files: { 'project.yaml': string, 'structure.yaml': string }, facts }}
 */
export function draft(root) {
  if (!existsSync(root)) throw new InitError(`${root} 不存在`);
  const files = listFiles(root, [...BUILD_DIRS]);
  const rootFiles = [];
  const topDirs = new Map(); // 目录名 → 文件数
  const skipped = [];
  for (const rel of files) {
    const i = rel.indexOf('/');
    const name = i < 0 ? rel : rel.slice(0, i);
    // 花括号是模式语法，名字里带它的写不进声明；记下来交给人或 AI 处理。
    if (/[{}]/.test(name)) {
      if (!skipped.includes(name)) skipped.push(name);
      continue;
    }
    if (i < 0) rootFiles.push(name);
    else topDirs.set(name, (topDirs.get(name) ?? 0) + 1);
  }
  rootFiles.sort();

  // 和 check 同一口径：目录里另有 .gitignore 时 git 会同时列出目录和里面的条目，父目录列过的子项不再算。
  const rawIgnored = listIgnored(root);
  const ignoredDirs = rawIgnored.filter((e) => e.endsWith('/'));
  const ignored = rawIgnored.filter((e) => !ignoredDirs.some((d) => e !== d && e.startsWith(d)));
  const buildDirs = new Set();
  const junkFiles = new Set();
  for (const entry of ignored) {
    const isDir = entry.endsWith('/');
    const parts = entry.replace(/\/$/, '').split('/');
    const last = parts[parts.length - 1];
    if (isDir) {
      const hit = parts.find((p) => BUILD_DIRS.has(p));
      if (hit) buildDirs.add(hit);
    } else if (JUNK_FILES.has(last)) {
      junkFiles.add(last);
    }
  }
  const isDeclared = (entry) => {
    const parts = entry.replace(/\/$/, '').split('/');
    return parts.some((p) => buildDirs.has(p)) || (!entry.endsWith('/') && junkFiles.has(parts[parts.length - 1]));
  };
  const undeclared = ignored.filter((e) => !isDeclared(e));

  // 根目录认不出来时（server/ + web/ 这类前后端同仓），看一层顶层目录，拼成 go+vue。
  let framework = detectFramework(root, rootFiles);
  if (framework === 'unknown') {
    const sub = new Set();
    for (const dir of topDirs.keys()) {
      const inner = files.filter((f) => f.startsWith(`${dir}/`) && !f.slice(dir.length + 1).includes('/')).map((f) => f.slice(dir.length + 1));
      const found = detectFramework(join(root, dir), inner);
      if (found !== 'unknown') sub.add(found);
    }
    if (sub.size) framework = [...sub].sort().join('+');
  }
  const languages = detectLanguages(files);
  const name = basename(root);

  const ids = new Set(['root']);
  const slotId = (dir) => {
    const base = dir.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'dir';
    let id = base;
    for (let n = 2; ids.has(id); n++) id = `${base}-${n}`;
    ids.add(id);
    return id;
  };
  const slots = [
    { id: 'root', pattern: '', title: '仓库根', files: rootFiles.length ? rootFiles : ['{any}'] },
    // 声明自己也要有位置，否则写进去的这两份文件本身就是「不属于任何槽位」。
    { id: 'hubagents-config', pattern: `${CONFIG_DIR}/`, title: 'Hub 项目规范配置', files: ['project.yaml', 'structure.yaml', 'rules.yaml'] },
  ];
  ids.add('hubagents-config');
  for (const dir of [...topDirs.keys()].sort()) {
    if (dir === CONFIG_DIR) continue;
    slots.push({ id: slotId(dir), pattern: `${dir}/`, files: ['{any}'], dirs: [{ pattern: '', depth: 'any', files: ['{any}'] }] });
  }

  const ignore = {};
  if (buildDirs.size) ignore.buildDirs = [...buildDirs].sort();
  if (junkFiles.size) ignore.junkFiles = [...junkFiles].sort();

  const { stringify } = require('yaml');
  const header = (what) =>
    `# ${name} 的${what}（hubagents init 按仓库现状生成的初稿）。\n` +
    '# 初稿只描述现状、照现状放行，还不是规范：请让项目里的 AI 按项目自己的约定收紧它\n' +
    '# （命名、每个目录该放什么、体量上限），并给槽位写 title / hint。语法见 hubagents 的 SPEC.md。\n';
  const projectYaml = header('项目档案') + stringify({ version: 1, name, framework, languages });
  const structureYaml =
    header('目录结构声明') +
    stringify({ version: 1, ...(Object.keys(ignore).length ? { ignore } : {}), slots }, { lineWidth: 0 });

  return {
    framework,
    languages,
    files: { 'project.yaml': projectYaml, 'structure.yaml': structureYaml },
    facts: {
      trackedFiles: files.length,
      rootFiles: rootFiles.length,
      topDirs: [...topDirs.entries()].sort((a, b) => a[0].localeCompare(b[0])).map(([path, count]) => ({ path, files: count })),
      buildDirs: [...buildDirs].sort(),
      junkFiles: [...junkFiles].sort(),
      undeclaredIgnored: undeclared,
      skipped,
    },
  };
}

/** 生成并写入 .hubagents/。已经存在就拒绝 —— 初稿永远不覆盖项目已有的声明。 */
export function writeDraft(root) {
  const dir = join(root, CONFIG_DIR);
  if (existsSync(dir)) throw new InitError(`${dir} 已存在，不覆盖（要重新生成请先自己移走它）`);
  const result = draft(root);
  // 先写进临时目录再整体改名：写到一半失败时不留下半份声明（半份声明 = 项目被当成已接入）。
  const tmp = join(root, `${CONFIG_DIR}.init-${process.pid}`);
  mkdirSync(tmp);
  try {
    for (const [file, text] of Object.entries(result.files)) writeFileSync(join(tmp, file), text);
    renameSync(tmp, dir);
  } catch (e) {
    rmSync(tmp, { recursive: true, force: true });
    throw e;
  }
  return result;
}
