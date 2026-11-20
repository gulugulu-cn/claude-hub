// 读取、校验、规整 .hubagents/ 下的声明。缺哪份就不做哪类检查。
//
// **不认识的字段一律报错，不忽略**：拼错一个键名（fiels）时规则会静默失效，
// 而外观上一切正常 —— 这是声明式配置最隐蔽的坑。报错带文件和行号。
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { compileDir, globRegex, segmentRegex } from './pattern.mjs';

// YAML 库按需加载：钩子每次写入都要起一个进程，加载解析库 + 解析 + 校验要 200ms 以上，
// 远超 100ms 的预算。配置没变时走下面的缓存，连这个库都不加载。
const require = createRequire(import.meta.url);
let yamlLib = null;
const yaml = () => (yamlLib ??= require('yaml'));

export const CONFIG_DIR = '.hubagents';

export class ConfigError extends Error {}

const SCHEMA = {
  project: { version: 1, name: 1, framework: 1, languages: 1, commands: 1, extensions: 1, events: 1 },
  extension: { report: 1, events: 1 },
  structure: { version: 1, ignore: 1, protected: 1, naming: 1, links: 1, slots: 1, limits: 1, exempt: 1, nodes: 1, outside: 1 },
  outside: { blocked: 1, hint: 1 },
  outsideItem: { pattern: 1, why: 1 },
  ignore: { runtimeDirs: 1, buildDirs: 1, junkFiles: 1, localOnly: 1, hints: 1, undeclaredSeverity: 1 },
  ignoreHints: { runtimeDirs: 1, buildDirs: 1, junkFiles: 1, undeclared: 1 },
  naming: { appliesTo: 1, codeExtensions: 1, stripBeforeCheck: 1, bannedStems: 1, bannedSuffixes: 1, suffixSeparators: 1, hints: 1 },
  slot: { id: 1, pattern: 1, title: 1, doc: 1, files: 1, dirs: 1, requires: 1, create: 1, source: 1, hint: 1, nodeDoc: 1, label: 1, kind: 1 },
  dir: { pattern: 1, depth: 1, subdirs: 1, files: 1 },
  limit: { kind: 1, limit: 1, warnAt: 1, severity: 1, appliesTo: 1, exclude: 1, extensions: 1, title: 1, why: 1, advice: 1 },
  exempt: { path: 1, kinds: 1, reason: 1 },
  node: { path: 1, title: 1, doc: 1, docFrom: 1 },
  rules: { version: 1, duplication: 1, reuse: 1, srp: 1, review: 1, commands: 1, dependencies: 1 },
};
const LIMIT_KINDS = ['dir-files', 'file-lines', 'function-lines', 'index-exports', 'module-lines'];

function readYaml(file, label, text) {
  if (text === null) return null;
  const { LineCounter } = yaml();
  const lc = new LineCounter();
  const doc = yaml().parseDocument(text, { lineCounter: lc, merge: true });
  if (doc.errors.length) {
    const e = doc.errors[0];
    throw new ConfigError(`${label}:${e.linePos?.[0]?.line ?? '?'} YAML 语法错误：${e.message.split('\n')[0]}`);
  }
  return { value: doc.toJS() ?? {}, doc, lc, label };
}

/** 校验一个映射节点的键；返回出错信息（含行号）或 null。 */
function checkKeys(src, path, allowed, kind) {
  const node = src.doc.getIn(path, true);
  if (!yaml().isMap(node)) return;
  for (const pair of node.items) {
    const key = pair.key?.value ?? String(pair.key);
    if (key === '<<') continue; // YAML 合并键
    if (!allowed[key]) {
      const line = pair.key?.range ? src.lc.linePos(pair.key.range[0]).line : '?';
      throw new ConfigError(`${src.label}:${line} 「${kind}」里不认识的字段 ${key}（拼错了？允许的有：${Object.keys(allowed).join('、')}）`);
    }
  }
}

function eachSeq(src, path, fn) {
  const node = src.doc.getIn(path, true);
  if (!yaml().isSeq(node)) return;
  node.items.forEach((_, i) => fn([...path, i], i));
}

function lineOf(src, path) {
  const node = src.doc.getIn(path, true);
  return node?.range ? src.lc.linePos(node.range[0]).line : '?';
}

function validate(project, structure, rules) {
  if (project) {
    checkKeys(project, [], SCHEMA.project, 'project.yaml');
    eachSeq(project, ['extensions'], (p) => checkKeys(project, p, SCHEMA.extension, 'extensions[]'));
  }
  if (rules) checkKeys(rules, [], SCHEMA.rules, 'rules.yaml');
  if (!structure) return;
  const s = structure;
  checkKeys(s, [], SCHEMA.structure, 'structure.yaml');
  checkKeys(s, ['ignore'], SCHEMA.ignore, 'ignore');
  checkKeys(s, ['ignore', 'hints'], SCHEMA.ignoreHints, 'ignore.hints');
  const sev = s.value.ignore?.undeclaredSeverity;
  if (sev !== undefined && sev !== 'warn' && sev !== 'error') {
    throw new ConfigError(`${s.label}:${lineOf(s, ['ignore', 'undeclaredSeverity'])} ignore.undeclaredSeverity 只能是 warn 或 error，写的是 ${JSON.stringify(sev)}`);
  }
  checkKeys(s, ['naming'], SCHEMA.naming, 'naming');
  checkKeys(s, ['outside'], SCHEMA.outside, 'outside');
  eachSeq(s, ['outside', 'blocked'], (p, i) => checkKeys(s, p, SCHEMA.outsideItem, `outside.blocked[${i}]`));
  const ids = new Map();
  eachSeq(s, ['slots'], (p, i) => {
    checkKeys(s, p, SCHEMA.slot, `slots[${i}]`);
    const id = s.value.slots[i].id;
    if (!id) throw new ConfigError(`${s.label}:${lineOf(s, p)} slots[${i}] 缺少 id`);
    if (s.value.slots[i].pattern === undefined) throw new ConfigError(`${s.label}:${lineOf(s, p)} 槽位 ${id} 缺少 pattern`);
    if (ids.has(id)) throw new ConfigError(`${s.label}:${lineOf(s, p)} 槽位 id 重复：${id}（第一次在第 ${ids.get(id)} 行）`);
    ids.set(id, lineOf(s, p));
    eachSeq(s, [...p, 'dirs'], (dp, j) => checkKeys(s, dp, SCHEMA.dir, `slots[${i}].dirs[${j}]`));
  });
  eachSeq(s, ['limits'], (p, i) => {
    checkKeys(s, p, SCHEMA.limit, `limits[${i}]`);
    const l = s.value.limits[i];
    if (!LIMIT_KINDS.includes(l.kind)) {
      throw new ConfigError(`${s.label}:${lineOf(s, p)} limits[${i}] 不认识的 kind：${l.kind}（允许：${LIMIT_KINDS.join('、')}）`);
    }
    for (const a of l.appliesTo ?? []) {
      if (!a.includes('/') && !a.includes('*') && !ids.has(a)) {
        throw new ConfigError(`${s.label}:${lineOf(s, p)} limits[${i}].appliesTo 引用了不存在的槽位：${a}`);
      }
    }
  });
  eachSeq(s, ['exempt'], (p, i) => {
    checkKeys(s, p, SCHEMA.exempt, `exempt[${i}]`);
    if (!s.value.exempt[i].reason) throw new ConfigError(`${s.label}:${lineOf(s, p)} exempt[${i}] 缺少 reason（豁免必须写理由）`);
  });
  eachSeq(s, ['nodes'], (p, i) => checkKeys(s, p, SCHEMA.node, `nodes[${i}]`));
}

/**
 * @param root 项目根
 * @param configDir 声明目录；默认 `<root>/.hubagents`。验证别的项目时可以指到外部，不往项目里写东西。
 */
export function loadConfig(root, configDir = join(root, CONFIG_DIR)) {
  const names = ['project.yaml', 'structure.yaml', 'rules.yaml'];
  const texts = names.map((n) => {
    const f = join(configDir, n);
    return existsSync(f) ? readFileSync(f, 'utf8') : null;
  });
  if (texts.every((t) => t === null)) return null;

  // 缓存：以三份文件的内容哈希为键，存「已校验、已转成普通对象」的结果。放系统临时目录，不往项目里写。
  // 键里带上校验规则本身：检查器升级、校验变严之后，旧缓存不能让坏配置绕过新校验。
  const hash = createHash('sha1').update(JSON.stringify([SCHEMA, texts])).digest('hex');
  const cacheFile = join(tmpdir(), 'hubagents-cache', `${createHash('sha1').update(configDir).digest('hex')}.json`);
  let plain = null;
  try {
    const cached = JSON.parse(readFileSync(cacheFile, 'utf8'));
    if (cached.hash === hash) plain = cached;
  } catch {}
  if (!plain) {
    const [project, structure, rules] = names.map((n, i) => readYaml(join(configDir, n), n, texts[i]));
    validate(project, structure, rules);
    plain = { hash, project: project?.value ?? {}, structure: structure?.value ?? null, rules: rules?.value ?? {} };
    try {
      mkdirSync(join(tmpdir(), 'hubagents-cache'), { recursive: true });
      writeFileSync(`${cacheFile}.tmp`, JSON.stringify(plain));
      renameSync(`${cacheFile}.tmp`, cacheFile);
    } catch {}
  }
  return {
    root,
    configDir,
    project: plain.project,
    structure: plain.structure ? normalizeOrExplain(plain.structure) : null,
    rules: plain.rules,
  };
}

function compileDirRule(d) {
  const src = Array.isArray(d.pattern) ? d.pattern.join(' | ') : String(d.pattern ?? '');
  const any = src === '' || src === '**' || src === '**/';
  const depth = d.depth === 'any' ? Infinity : Number(d.depth ?? 0);
  const subdirSrc = d.subdirs ?? (depth === Infinity ? '{any}' : '{kebab}');
  return {
    src: src || '（本目录任意深度）',
    any,
    segments: any ? [] : compileDir(Array.isArray(d.pattern) ? d.pattern : src),
    depth,
    subdirSrc: Array.isArray(subdirSrc) ? subdirSrc.join(' | ') : subdirSrc,
    subdirRe: segmentRegex(subdirSrc),
    fileRes: (d.files ?? []).map((f) => ({ src: f, re: segmentRegex(String(f)) })),
  };
}

/** 模式写错（占位符不认识、括号不闭合）时报告是哪个槽位，而不是吐一段堆栈。 */
function normalizeOrExplain(s) {
  for (const slot of s.slots ?? []) {
    try {
      normalizeStructure({ ...s, slots: [slot], limits: [] });
    } catch (e) {
      throw new ConfigError(`structure.yaml 槽位 ${slot.id} 的模式写错了：${e.message}`);
    }
  }
  try {
    return normalizeStructure(s);
  } catch (e) {
    throw new ConfigError(`structure.yaml 的模式写错了：${e.message}`);
  }
}

function normalizeStructure(s) {
  const slots = (s.slots ?? []).map((slot) => {
    const pattern = String(slot.pattern);
    const segments = compileDir(pattern);
    const rawSegs = pattern.replace(/\/+$/, '') === '' ? [] : pattern.replace(/\/+$/, '').split('/');
    return {
      ...slot,
      pattern,
      segments,
      literalSegments: rawSegs.filter((x) => !x.includes('{')).length,
      fileRes: (slot.files ?? []).map((f) => ({ src: f, re: segmentRegex(String(f)) })),
      dirRules: (slot.dirs ?? []).map(compileDirRule),
      requires: slot.requires ?? [],
    };
  });
  const naming = s.naming ?? null;
  return {
    raw: s,
    slots,
    ignore: {
      runtimeDirs: s.ignore?.runtimeDirs ?? [],
      buildDirs: (s.ignore?.buildDirs ?? []).filter((d) => !String(d).includes('/')),
      // 多段的（build/bin）按路径前缀匹配；单段的（node_modules）在任意层级按目录名匹配。
      buildPathRes: (s.ignore?.buildDirs ?? []).filter((d) => String(d).includes('/')).map((d) => globRegex(`${String(d).replace(/\/+$/, '')}/`)),
      junkRes: (s.ignore?.junkFiles ?? []).map((g) => globRegex(String(g))),
      hints: s.ignore?.hints ?? {},
      // 被忽略但没声明的东西算提醒还是违规，由项目定。运行时写错位置的日志、产物，钩子拦不住，
      // 设成 error 后收工检查就会当违规报出来。
      undeclaredSeverity: s.ignore?.undeclaredSeverity ?? 'warn',
      localOnlyRes: (s.ignore?.localOnly ?? []).map((g) => globRegex(String(g))),
    },
    // .hubagents/ 自身默认受保护：改规则要人确认，不需要项目再写一遍。
    protected: [...new Set(['.hubagents/', ...(s.protected ?? [])])].map((p) => ({ src: p, re: globRegex(p) })),
    // 仓库外不许写的位置（只在写入钩子里生效）。`~` 展开为当前用户主目录。
    outside: {
      blocked: (s.outside?.blocked ?? []).map((b) => {
        const pattern = String(b.pattern).replace(/^~(?=\/|$)/, homedir());
        return { src: b.pattern, why: b.why ?? null, re: globRegex(pattern.replace(/^\//, '')) };
      }),
      hint: s.outside?.hint ?? null,
    },
    naming: naming && {
      ...naming,
      appliesRes: (naming.appliesTo ?? ['**']).map(globRegex),
      codeExtensions: naming.codeExtensions ?? [],
      stripBeforeCheck: naming.stripBeforeCheck ?? [],
      bannedStems: (naming.bannedStems ?? []).map(String),
      bannedSuffixes: (naming.bannedSuffixes ?? []).map(String),
      suffixSeparators: naming.suffixSeparators ?? ['-'],
      hints: naming.hints ?? {},
    },
    links: s.links ?? {},
    limits: (s.limits ?? []).map((l) => ({
      ...l,
      severity: l.severity ?? 'error',
      appliesRes: (l.appliesTo ?? []).filter((a) => a.includes('/') || a.includes('*')).map(globRegex),
      appliesSlots: (l.appliesTo ?? []).filter((a) => !a.includes('/') && !a.includes('*')),
      exclude: l.exclude ?? [],
      extensions: l.extensions ?? null,
    })),
    exempt: s.exempt ?? [],
    nodes: s.nodes ?? [],
  };
}
