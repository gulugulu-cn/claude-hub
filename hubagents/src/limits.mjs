// 体量上限：dir-files / file-lines / index-exports / module-lines / function-lines。
// 阈值、范围、豁免全部来自 limits 声明；检查器只负责数。
import { readFileSync } from 'node:fs';
import { dirname, join, posix } from 'node:path';
import { instanceDir, selectSlot } from './classify.mjs';

const CODE_EXT = /\.(ts|tsx|js|jsx|mjs|cjs|vue|go|py|swift|kt|java|rb|php|rs|c|cc|cpp|h|hpp|cs)$/;

function hasExt(limit, rel) {
  if (!limit.extensions) return CODE_EXT.test(rel);
  const i = rel.lastIndexOf('.');
  return i > 0 && limit.extensions.includes(rel.slice(i + 1));
}

const unreadable = new Set();

function lines(root, rel, cache) {
  if (cache.has(rel)) return cache.get(rel);
  let n = 0;
  try {
    const text = readFileSync(join(root, rel), 'utf8');
    n = text.length === 0 ? 0 : text.split('\n').length - (text.endsWith('\n') ? 1 : 0);
  } catch (e) {
    // 读不了（权限 000、被占用……）：记下来报为「未检查」，不当作 0 行通过。悬空链接不算。
    if (e.code !== 'ENOENT') unreadable.add(rel);
    n = 0;
  }
  cache.set(rel, n);
  return n;
}

function applies(limit, rel, structure) {
  if (!limit.appliesRes.length && !limit.appliesSlots.length) return true;
  if (limit.appliesRes.some((re) => re.test(rel))) return true;
  if (limit.appliesSlots.length) {
    const slot = selectSlot(structure, rel);
    return !!slot && limit.appliesSlots.includes(slot.id);
  }
  return false;
}

function exempted(structure, kind, target) {
  return structure.exempt.find((e) => e.path === target && (e.kinds ?? []).includes(kind));
}

/** TS/JS 出口导出数：export * 展开到被转出的文件再数。 */
function countExports(root, rel, seen = new Set()) {
  if (seen.has(rel)) return 0;
  seen.add(rel);
  let text;
  try {
    text = readFileSync(join(root, rel), 'utf8');
  } catch {
    return 0;
  }
  let n = 0;
  const body = text.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
  for (const m of body.matchAll(/export\s+\*\s+from\s+['"]([^'"]+)['"]/g)) {
    const target = resolveModule(root, rel, m[1]);
    if (target) n += countExports(root, target, seen);
  }
  n += [...body.matchAll(/export\s+\*\s+as\s+\w+\s+from/g)].length;
  for (const m of body.matchAll(/export\s+(?:type\s+)?\{([^}]*)\}/g)) {
    n += m[1].split(',').map((s) => s.trim()).filter(Boolean).length;
  }
  n += [
    ...body.matchAll(
      /export\s+(?:declare\s+)?(?:async\s+)?(?:const|let|var|function\*?|class|interface|type|enum|abstract\s+class)\s+\w+/g,
    ),
  ].length;
  // export default 不论后面跟什么（函数、类、任意表达式），都是一个导出。
  n += [...body.matchAll(/export\s+default\b/g)].length;
  return n;
}

function resolveModule(root, from, spec) {
  if (!spec.startsWith('.')) return null;
  const base = posix.normalize(posix.join(posix.dirname(from), spec)).replace(/\.js$/, '');
  for (const cand of [`${base}.ts`, `${base}.tsx`, `${base}/index.ts`, `${base}.js`, `${base}.mjs`]) {
    try {
      readFileSync(join(root, cand));
      return cand;
    } catch {}
  }
  return null;
}

/**
 * @returns {{ budgets: object[], violations: object[], unchecked: object[] }}
 */
export function measure(root, structure, files) {
  const cache = new Map();
  unreadable.clear();
  const budgets = [];
  const violations = [];
  const unchecked = [];

  const push = (limit, target, value, file) => {
    const ex = exempted(structure, limit.kind, target);
    budgets.push({
      kind: limit.kind,
      target,
      value,
      limit: limit.limit,
      ...(limit.warnAt ? { warnAt: limit.warnAt } : {}),
      ...(limit.title ? { title: limit.title } : {}),
      ...(limit.why ? { why: limit.why } : {}),
      ...(limit.advice ? { advice: limit.advice } : {}),
      ...(ex ? { exempt: ex.reason } : {}),
    });
    if (ex) return;
    const over = value > limit.limit;
    const warn = !over && limit.warnAt && value > limit.warnAt;
    if (!over && !warn) return;
    const severity = over ? (limit.severity === 'warn' ? 'warn' : 'error') : 'warn';
    violations.push({
      rule: `HA-BUDGET-${limit.kind.toUpperCase()}`,
      severity,
      file: file ?? target,
      message: `${limit.title ?? limit.kind}：${value}，${over ? `超过上限 ${limit.limit}` : `超过提醒线 ${limit.warnAt}`}`,
      hint: limit.advice ?? null,
    });
  };

  for (const limit of structure.limits) {
    if (limit.kind === 'dir-files') {
      const byDir = new Map();
      for (const rel of files) {
        const dir = dirname(rel) === '.' ? '' : dirname(rel);
        const name = rel.split('/').pop();
        if (limit.exclude.includes(name)) continue;
        if (!applies(limit, `${dir}/`, structure) && !applies(limit, rel, structure)) continue;
        byDir.set(dir, (byDir.get(dir) ?? 0) + 1);
      }
      for (const [dir, n] of byDir) push(limit, dir || '.', n, dir || '.');
    } else if (limit.kind === 'file-lines') {
      for (const rel of files) {
        if (!hasExt(limit, rel) || !applies(limit, rel, structure)) continue;
        const n = lines(root, rel, cache);
        // 协议约定：单文件行数只列 200 行以上的，避免几千行流水账。
        if (n >= Math.min(200, limit.warnAt ?? limit.limit)) push(limit, rel, n, rel);
      }
    } else if (limit.kind === 'index-exports') {
      for (const rel of files) {
        if (!/\.(ts|tsx|js|mjs)$/.test(rel) || !applies(limit, rel, structure)) continue;
        push(limit, rel, countExports(root, rel), rel);
      }
    } else if (limit.kind === 'module-lines') {
      // 模块 = appliesTo 里那些槽位的实例目录。每个代码文件归到**包含它的最深**那个实例：
      // apps/api/src/app.ts 选中的槽位是「api 装配层」，但它属于 apps/api 这个应用实例；
      // 而 apps/api/src/domains/memory/x.ts 归 memory，不重复算进 apps/api。
      const insts = new Set();
      for (const rel of files) {
        const slot = selectSlot(structure, rel);
        if (slot && limit.appliesSlots.includes(slot.id) && rel.split('/').length > slot.segments.length) {
          insts.add(instanceDir(slot, rel));
        }
      }
      const sorted = [...insts].sort((a, b) => b.length - a.length);
      const byInst = new Map();
      for (const rel of files) {
        if (!hasExt(limit, rel)) continue;
        const inst = sorted.find((d) => rel.startsWith(`${d}/`));
        if (!inst) continue;
        byInst.set(inst, (byInst.get(inst) ?? 0) + lines(root, rel, cache));
      }
      for (const [inst, n] of byInst) push(limit, inst, n, inst);
    } else {
      // function-lines 等需要语法解析的，第一版不做：如实报告「未检查」，不当作通过。
      unchecked.push({ kind: limit.kind, reason: '这个检查器版本还不支持，未检查' });
    }
  }
  for (const rel of [...unreadable].sort()) unchecked.push({ kind: 'unreadable', file: rel, reason: '文件读不了，行数类上限未检查' });
  // 排序固定（比值降序，同比值按 kind、target），保证同一份代码的输出逐字节一致。
  budgets.sort((a, b) => b.value / b.limit - a.value / a.limit || a.kind.localeCompare(b.kind) || a.target.localeCompare(b.target));
  return { budgets, violations, unchecked };
}
