// 全仓检查 → 规范检查协议 v1 的 report。
import { lstatSync, readdirSync, readlinkSync } from 'node:fs';
import { basename, join } from 'node:path';
import { classify, dirAllowed, hintFor, instanceDir, selectSlot } from './classify.mjs';
import { isGitRepo, listFiles, listIgnored, listModified, listStaged, listUntracked } from './files.mjs';
import { measure } from './limits.mjs';
import { checkNaming } from './naming.mjs';
import { readNodeDoc } from './docs.mjs';

export const RULES = [
  { id: 'HA-JUNK', title: '不该进仓库的文件' },
  { id: 'HA-LAYOUT', title: '路径不在槽位允许范围内' },
  { id: 'HA-NAMING', title: '禁用名与禁用后缀' },
  { id: 'HA-REQUIRES', title: '目录缺少必需文件' },
  { id: 'HA-LINK', title: '必须是指向同目录文件的符号链接' },
  { id: 'HA-UNDECLARED-IGNORED', title: '被 .gitignore 忽略、但项目没声明过的东西（不属于运行时目录、构建产物、杂物或本地文件）' },
];

/** 不该进仓库的东西：运行时目录、构建产物、杂物文件。提示取自 ignore.hints（项目原文）。 */
export function junkReason(structure, rel) {
  const parts = rel.split('/');
  const { runtimeDirs, buildDirs, buildPathRes, junkRes, hints } = structure.ignore;
  if (buildPathRes.some((re) => re.test(rel))) return { why: `${rel} 在项目声明的构建产物目录里，不进仓库`, hint: hints.buildDirs ?? null };
  if (runtimeDirs.includes(parts[0])) return { why: `${parts[0]}/ 是项目声明的运行时目录，不进仓库`, hint: hints.runtimeDirs ?? null };
  const build = parts.slice(0, -1).find((p) => buildDirs.includes(p));
  if (build) return { why: `${build}/ 是项目声明的构建产物目录，不进仓库`, hint: hints.buildDirs ?? null };
  const name = parts[parts.length - 1];
  if (junkRes.some((re) => re.test(name))) return { why: `${name} 匹配项目声明的杂物文件`, hint: hints.junkFiles ?? null };
  return null;
}

/** 判一个文件：位置、命名。返回 0 或多条违规（位置违规时不再报命名，免得一件事报两遍）。 */
/** 检查器自己的声明文件：位置由格式规定，不要求项目再声明一遍。 */
const OWN_CONFIG = /^\.hubagents\/(?:project|structure|rules)\.yaml$/;

export function judgeFile(structure, rel) {
  if (OWN_CONFIG.test(rel)) return [];
  const junk = junkReason(structure, rel);
  if (junk) return [{ rule: 'HA-JUNK', severity: 'error', file: rel, message: junk.why, hint: junk.hint }];
  const out = [];
  const naming = checkNaming(structure.naming, rel);
  if (naming) {
    out.push({ rule: 'HA-NAMING', severity: 'error', file: rel, message: naming.why, hint: naming.hint });
    return out;
  }
  const verdict = classify(structure, rel);
  if (!verdict.ok) {
    const h = hintFor(verdict.slot);
    out.push({
      rule: verdict.rule,
      severity: 'error',
      file: rel,
      message: verdict.why,
      hint: h?.hint ?? null,
      ...(h?.create ? { create: h.create } : {}),
      ...(verdict.slot ? { slot: verdict.slot.id } : {}),
    });
  }
  return out;
}

/**
 * @param options.staged 提交闸：位置、命名、requires 只判暂存区里的文件；体量是全仓性质的，照样全仓算。
 */
export function check(config, options = {}) {
  const { root, structure } = config;
  if (!structure) throw new Error('没有 .hubagents/structure.yaml');
  const git = isGitRepo(root);
  let files = listFiles(root, structure.ignore.buildDirs);
  if (!git) {
    // 不是 git 仓库：没有「进不进仓库」，也读不了 .gitignore。运行时目录、构建产物、本地文件
    // 三类声明一视同仁地跳过（它们在本地存在是正常的），并在报告里注明忽略规则没生效。
    const { runtimeDirs, buildDirs, buildPathRes, localOnlyRes } = structure.ignore;
    files = files.filter((rel) => {
      const parts = rel.split('/');
      return !(runtimeDirs.includes(parts[0]) || parts.some((p) => buildDirs.includes(p)) ||
        buildPathRes.some((re) => re.test(rel)) || localOnlyRes.some((re) => re.test(rel)));
    });
  }
  const fileSet = new Set(files);
  const staged = options.staged ? listStaged(root) : null;
  const judged = staged ? files.filter((f) => staged.has(f)) : files;
  const violations = [];

  // 未登记目录只报最上层那一个：一整棵未登记的目录（例如未提交的 web/prototypes/，159 个文件）
  // 逐个文件报会把真正的问题淹没。和嵌套 git 仓库一样，在目录这一层报一条，写明里面有多少文件。
  const strayRootOf = new Map();
  const strayRoot = (rel) => {
    const parts = rel.split('/').slice(0, -1);
    for (let i = 1; i <= parts.length; i++) {
      const dir = parts.slice(0, i).join('/');
      if (!strayRootOf.has(dir)) strayRootOf.set(dir, !dirAllowed(structure, dir));
      if (strayRootOf.get(dir)) return dir;
    }
    return null;
  };
  const folded = new Map(); // 最上层未登记目录 → 里面的文件数
  for (const rel of judged) {
    const found = judgeFile(structure, rel);
    const root = found.length ? strayRoot(rel) : null;
    if (root) {
      folded.set(root, (folded.get(root) ?? 0) + 1);
      continue;
    }
    violations.push(...found);
  }
  for (const [dir, n] of folded) {
    const parent = dir.split('/').slice(0, -1).join('/');
    const slot = selectSlot(structure, `${dir}/x`);
    const h = hintFor(slot);
    violations.push({
      rule: 'HA-LAYOUT',
      severity: 'error',
      file: dir,
      message: `「${slot?.title ?? slot?.id ?? (parent || '仓库根')}」下不允许子目录 ${dir.split('/').pop()}/（里面 ${n} 个文件）`,
      hint: h?.hint ?? null,
      ...(h?.create ? { create: h.create } : {}),
      ...(slot ? { slot: slot.id } : {}),
    });
  }

  // requires：每个有 requires 的槽位实例，必须有那些文件。
  const instances = new Map(); // dir -> slot
  for (const rel of files) {
    const slot = selectSlot(structure, rel);
    if (!slot) continue;
    const inst = instanceDir(slot, rel);
    if (rel.split('/').length > slot.segments.length || slot.segments.length === 0) instances.set(inst, slot);
  }
  for (const [dir, slot] of instances) {
    for (const req of slot.requires) {
      const path = dir ? `${dir}/${req}` : req;
      if (!fileSet.has(path)) {
        violations.push({
          rule: 'HA-REQUIRES',
          severity: 'error',
          file: dir || '.',
          message: `「${slot.title ?? slot.id}」目录缺少 ${req}`,
          hint: slot.hint ?? null,
          ...(slot.create ? { create: slot.create } : {}),
        });
      }
    }
  }

  // links：名为 key 的文件必须是指向同目录 value 的符号链接。
  for (const [name, target] of Object.entries(structure.links)) {
    for (const rel of files) {
      if (basename(rel) !== name) continue;
      let ok = false;
      try {
        ok = lstatSync(join(root, rel)).isSymbolicLink() && readlinkSync(join(root, rel)) === target;
      } catch {}
      if (!ok) {
        violations.push({
          rule: 'HA-LINK',
          severity: 'error',
          file: rel,
          message: `${name} 必须是指向同目录 ${target} 的符号链接`,
          hint: null,
        });
      }
    }
  }

  // 被忽略但存在的东西：项目声明过的（运行时目录、构建产物、杂物、本地文件）照常；
  // 没声明过的提醒出来 —— AI 建了个 scratch/ 再顺手塞进 .gitignore，就是这一类。
  // git 在目录里另有 .gitignore 时，会同时列出目录和目录里的条目；父目录列过了，子项不再单独算。
  const rawIgnored = listIgnored(root);
  const ignoredDirs = rawIgnored.filter((e) => e.endsWith('/'));
  const ignored = rawIgnored.filter((e) => !ignoredDirs.some((d) => e !== d && e.startsWith(d))).map((entry) => {
    const isDir = entry.endsWith('/');
    const rel = entry.replace(/\/$/, '');
    const parts = rel.split('/');
    const { runtimeDirs, buildDirs, buildPathRes, junkRes, localOnlyRes } = structure.ignore;
    const declared =
      runtimeDirs.includes(parts[0]) ||
      buildPathRes.some((re) => re.test(`${rel}/`) || re.test(rel)) ||
      parts.some((p) => buildDirs.includes(p)) ||
      (!isDir && junkRes.some((re) => re.test(parts[parts.length - 1]))) ||
      localOnlyRes.some((re) => re.test(rel) || re.test(`${rel}/`));
    return { path: rel, isDir, declared };
  });
  // 没声明的被忽略条目带上「有多大」：只统计文件数和字节数，不读内容、不列文件名。
  // 250MB 的编译产物和 500KB 的日志目录，处理优先级完全不同。
  for (const item of ignored.filter((i) => !i.declared)) {
    const size = measureSize(join(root, item.path));
    item.files = size.files;
    item.bytes = size.bytes;
    violations.push({
      rule: 'HA-UNDECLARED-IGNORED',
      severity: structure.ignore.undeclaredSeverity,
      file: item.path,
      message: `${item.path}${item.isDir ? '/' : ''}（${item.isDir ? `${size.files}${size.capped ? '+' : ''} 个文件，` : ''}${formatBytes(size.bytes)}）`,
      hint: structure.ignore.hints.undeclared ?? null,
    });
  }

  const measured = measure(root, structure, files);
  violations.push(...measured.violations);
  // 排序固定：同一份代码两次运行的输出必须逐字节一致（generatedAt 除外），否则没法做新旧比对。
  violations.sort((a, b) => a.file.localeCompare(b.file) || a.rule.localeCompare(b.rule) || a.message.localeCompare(b.message));

  const count = (id, sev) => violations.filter((v) => v.rule === id && v.severity === sev).length;
  const budgetRules = [...new Set(measured.violations.map((v) => v.rule))].map((id) => ({ id, title: '体量上限' }));
  const rules = [...RULES, ...budgetRules].map((r) => ({ ...r, errors: count(r.id, 'error'), warnings: count(r.id, 'warn') }));

  // tree：带 requires 或 nodeDoc 的槽位实例，当作「模块」。
  const tree = [];
  // 模块行数取自 module-lines 的统计（同一套归属规则）；项目没配 module-lines 时如实给 0。
  const moduleLines = new Map(measured.budgets.filter((b) => b.kind === 'module-lines').map((b) => [b.target, b.value]));
  // files 与 lines 同一种归属：每个文件只算给包含它的**最深**模块（apps/api 只算它直属的装配文件，
  // 不把下面 domains/memory 的文件也算进去）。
  const moduleDirs = [...instances].filter(([, slot]) => slot.requires.length || slot.nodeDoc).map(([d]) => d);
  const deepest = [...moduleDirs].sort((a, b) => b.length - a.length);
  const ownFiles = new Map();
  for (const rel of files) {
    const owner = deepest.find((d) => rel.startsWith(`${d}/`));
    if (owner) ownFiles.set(owner, (ownFiles.get(owner) ?? 0) + 1);
  }
  for (const [dir, slot] of instances) {
    if (!slot.requires.length && !slot.nodeDoc) continue;
    tree.push({
      path: dir,
      // kind / layer 是协议 v1 已有字段：取项目在槽位上的声明（kind、label），没声明 layer 就留空，
      // Hub 不显示标签 —— 标签文字必须来自项目，检查器不知道什么叫 kernel。
      kind: slot.kind ?? 'module',
      layer: slot.label ?? '',
      slot: slot.id,
      files: ownFiles.get(dir) ?? 0,
      lines: moduleLines.get(dir) ?? 0,
      errors: violations.filter((v) => v.severity === 'error' && (v.file === dir || v.file.startsWith(`${dir}/`))).length,
      warnings: violations.filter((v) => v.severity === 'warn' && (v.file === dir || v.file.startsWith(`${dir}/`))).length,
      ...(readNodeDoc(root, dir, slot, structure)?.title ? { title: readNodeDoc(root, dir, slot, structure).title } : {}),
    });
  }
  tree.sort((a, b) => a.path.localeCompare(b.path));

  // 真实目录清单：磁盘上有什么就列什么（含未提交的、被忽略的），每个目录标出是否在声明之内。
  const untracked = listUntracked(root);
  const modified = listModified(root);
  const dirs = new Map();
  const touch = (dir) => {
    if (!dirs.has(dir)) dirs.set(dir, { path: dir, files: 0, untracked: 0, modified: 0, errors: 0, warnings: 0 });
    return dirs.get(dir);
  };
  for (const rel of files) {
    const parts = rel.split('/');
    for (let i = 1; i < parts.length; i++) touch(parts.slice(0, i).join('/'));
    const d = touch(parts.slice(0, -1).join('/'));
    d.files += 1;
    if (untracked.has(rel)) d.untracked += 1;
    else if (modified.has(rel)) d.modified += 1;
  }
  for (const v of violations) {
    const parts = (v.file ?? '').split('/');
    for (let i = 1; i <= parts.length; i++) {
      const d = dirs.get(parts.slice(0, i).join('/'));
      if (d) d[v.severity === 'warn' ? 'warnings' : 'errors'] += 1;
    }
  }
  const directories = [...dirs.values()]
    .filter((d) => d.path !== '')
    .map((d) => {
      const slot = selectSlot(structure, `${d.path}/x`);
      return { ...d, status: dirAllowed(structure, d.path) ? 'ok' : 'stray', ...(slot ? { slot: slot.id } : {}) };
    });
  for (const item of ignored.filter((i) => i.isDir)) {
    directories.push({
      path: item.path, files: item.files ?? 0, untracked: 0, modified: 0,
      errors: !item.declared && structure.ignore.undeclaredSeverity === 'error' ? 1 : 0,
      warnings: !item.declared && structure.ignore.undeclaredSeverity === 'warn' ? 1 : 0,
      status: item.declared ? 'ignored' : 'ignored-undeclared',
      ...(item.bytes !== undefined ? { bytes: item.bytes } : {}),
    });
  }
  directories.sort((a, b) => a.path.localeCompare(b.path));

  return {
    protocol: 1,
    project: config.project.name ?? basename(root),
    generatedAt: new Date().toISOString(),
    summary: {
      errors: violations.filter((v) => v.severity === 'error').length,
      warnings: violations.filter((v) => v.severity === 'warn').length,
      files: files.length,
    },
    violations,
    rules,
    budgets: measured.budgets,
    tree,
    protected: structure.protected.map((p) => p.src),
    unchecked: git
      ? measured.unchecked
      : [{ kind: 'gitignore', reason: '不是 git 仓库：.gitignore 规则未生效，没有检查哪些东西被忽略、哪些未提交' }, ...measured.unchecked],
    directories,
  };
}

/** 统计一个路径下的文件数和字节数，不跟随符号链接、不读内容。最多数 20 万个条目，超出记为下限。 */
export function measureSize(abs) {
  let files = 0;
  let bytes = 0;
  let capped = false;
  const stack = [abs];
  while (stack.length) {
    const p = stack.pop();
    let st;
    try {
      st = lstatSync(p);
    } catch {
      continue;
    }
    if (st.isDirectory()) {
      let names = [];
      try {
        names = readdirSync(p);
      } catch {}
      for (const n of names) stack.push(join(p, n));
    } else {
      files += 1;
      bytes += st.size;
    }
    if (files >= 200000) {
      capped = true;
      break;
    }
  }
  return { files, bytes, capped };
}

export function formatBytes(n) {
  if (n < 1024) return `${n}B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)}KB`;
  if (n < 1024 ** 3) return `${(n / 1024 / 1024).toFixed(1)}MB`;
  return `${(n / 1024 ** 3).toFixed(2)}GB`;
}

export function isProtected(structure, rel) {
  return structure.protected.some((p) => p.re.test(rel) || p.src === rel);
}

