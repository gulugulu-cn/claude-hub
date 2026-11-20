import { strict as assert } from 'node:assert';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
const require = createRequire(import.meta.url);
import { check, judgeFile } from '../src/check.mjs';
import { classify } from '../src/classify.mjs';
import { ConfigError, loadConfig } from '../src/config.mjs';
import { merge, runExtensions } from '../src/extensions.mjs';
import { hookBash, hookStop, judgeWrite } from '../src/hook.mjs';
import { map } from '../src/map.mjs';
import { draft, writeDraft } from '../src/init.mjs';

const BIN = join(dirname(fileURLToPath(import.meta.url)), '..', 'bin', 'hubagents.mjs');
const temps = [];
after(() => temps.forEach((d) => rmSync(d, { recursive: true, force: true })));

/** 建一个临时 git 仓库：files = { 路径: 内容 }，内容为 { link: 目标 } 时建符号链接。 */
function repo(files, structure, extra = {}) {
  const root = mkdtempSync(join(tmpdir(), 'hubagents-'));
  temps.push(root);
  execFileSync('git', ['init', '-q'], { cwd: root });
  for (const [rel, body] of Object.entries(files)) {
    mkdirSync(dirname(join(root, rel)), { recursive: true });
    if (body && typeof body === 'object') symlinkSync(body.link, join(root, rel));
    else writeFileSync(join(root, rel), body);
  }
  mkdirSync(join(root, '.hubagents'), { recursive: true });
  writeFileSync(join(root, '.hubagents/structure.yaml'), structure);
  for (const [name, body] of Object.entries(extra)) writeFileSync(join(root, '.hubagents', name), body);
  return root;
}

const MODULE = `
version: 1
ignore:
  runtimeDirs: [runtime]
  buildDirs: [dist]
  junkFiles: ["*.log"]
  hints: { runtimeDirs: 运行时内容不进仓库, buildDirs: 别手写构建产物, junkFiles: 日志放系统临时目录 }
protected: [tools/guard/, AGENTS.md]
naming:
  appliesTo: ["src/**"]
  codeExtensions: [ts]
  stripBeforeCheck: [".test"]
  bannedStems: [utils]
  bannedSuffixes: ["v{n}", copy]
  suffixSeparators: ["-", "_", "."]
  hints: { bannedStem: 按职责命名, bannedSuffix: 直接改原文件 }
slots:
  - id: root
    pattern: ""
    title: 仓库根
    files: [AGENTS.md, package.json, .gitignore, "中文说明.md"]
    hint: 根目录是固定清单
  - id: src
    pattern: src/
    title: 装配层
    files: [app.ts]
    hint: 业务代码放进 src/mods/<名字>/
  - id: mod
    pattern: src/mods/{kebab}/
    title: 模块
    requires: [AGENTS.md]
    files: [AGENTS.md, index.ts]
    dirs: &dirs
      - pattern: "{services|repo|migrations}/"
        depth: 1
        files: ["{kebab}.ts"]
      - pattern: migrations/
        files: ["{n4}-{kebab}.sql"]
      - pattern: unit/{kebab}/
        files: ["{kebab}.test.ts"]
    create: npm run new:mod -- <名字>
    nodeDoc: AGENTS.md#职责
    hint: 模块里只允许 index.ts、AGENTS.md 和固定子目录
  - id: cfg
    pattern: config/
    title: 配置
    dirs:
      - pattern: ""
        depth: any
        files: ["{any}.{ext:yaml|json}"]
  - id: hooks
    pattern: scripts/
    title: 脚本
    files: ["{kebab}", "{kebab}.sh", skills]
limits:
  - kind: dir-files
    limit: 2
    appliesTo: ["src/**"]
    exclude: [AGENTS.md]
    title: 目录文件数
    advice: 按职责分子目录
  - kind: file-lines
    limit: 5
    warnAt: 3
    extensions: [ts]
    title: 单文件行数
    advice: 一个文件一件事
  - kind: index-exports
    limit: 3
    appliesTo: ["src/mods/{kebab}/index.ts"]
  - kind: module-lines
    limit: 100
    appliesTo: [mod]
    extensions: [ts]
  - kind: function-lines
    limit: 80
exempt: []
`;

const BASE_FILES = {
  'AGENTS.md': '# root\n',
  'package.json': '{}\n',
  'src/app.ts': 'export const app = 1;\n',
  'src/mods/memory/AGENTS.md': '# memory\n\n## 职责\n\n召回与遗忘。\n\n## 禁止\n\n不碰身份。\n',
  'src/mods/memory/index.ts': "export * from './services/recall.js';\nexport default defineModule({});\n",
  'src/mods/memory/services/recall.ts': 'export const recall = 1;\nexport function forget() {}\n',
};

describe('槽位选择与位置判定', () => {
  const root = repo(BASE_FILES, MODULE);
  const s = loadConfig(root).structure;

  it('段数多者胜：模块目录不会落到装配层槽位上（G2）', () => {
    assert.equal(classify(s, 'src/mods/memory/index.ts').slot.id, 'mod');
    assert.equal(classify(s, 'src/app.ts').slot.id, 'src');
  });
  it('不回落：装配层拒绝后不会被更宽的根槽位放行', () => {
    const v = classify(s, 'src/other.ts');
    assert.equal(v.ok, false);
    assert.equal(v.slot.id, 'src');
  });
  it('子目录可再分层、层数超了就拒', () => {
    assert.equal(classify(s, 'src/mods/memory/services/rank/score.ts').ok, true);
    assert.equal(classify(s, 'src/mods/memory/services/a/b/score.ts').ok, false);
  });
  it('再分的那层目录名默认 {kebab}（G1）', () => {
    assert.equal(classify(s, 'src/mods/memory/services/Rank/score.ts').ok, false);
  });
  it('两条子目录规则同时匹配取并集（G11）', () => {
    assert.equal(classify(s, 'src/mods/memory/migrations/0001-init.sql').ok, true);
    assert.equal(classify(s, 'src/mods/memory/migrations/seed.ts').ok, true);
    assert.equal(classify(s, 'src/mods/memory/migrations/init.sql').ok, false);
  });
  it('子目录模式可以多段（G9）', () => {
    assert.equal(classify(s, 'src/mods/memory/unit/recall/recall.test.ts').ok, true);
    assert.equal(classify(s, 'src/mods/memory/unit/recall.test.ts').ok, false);
  });
  it('空串子目录 = 本目录任意深度（G8），{any} 含点开头', () => {
    assert.equal(classify(s, 'config/a/b/c/x.yaml').ok, true);
    assert.equal(classify(s, 'config/.hidden.json').ok, true);
    assert.equal(classify(s, 'config/a/x.txt').ok, false);
  });
  it('{kebab} 不含点：测试文件放不进源码目录', () => {
    assert.equal(classify(s, 'src/mods/memory/services/recall.test.ts').ok, false);
  });
  it('无扩展名文件与中文文件名照常按字面量判', () => {
    assert.equal(classify(s, 'scripts/pre-commit').ok, true);
    assert.equal(classify(s, '中文说明.md').ok, true);
  });
});

describe('命名与杂物', () => {
  const root = repo(BASE_FILES, MODULE);
  const s = loadConfig(root).structure;
  for (const name of ['recall-copy', 'recall_copy', 'recall.copy', 'recall-v2', 'recall.v3']) {
    it(`禁用后缀三种分隔符：${name}.ts`, () => {
      const v = judgeFile(s, `src/mods/memory/services/${name}.ts`);
      assert.equal(v[0]?.rule, 'HA-NAMING');
      assert.equal(v[0].hint, '直接改原文件');
    });
  }
  it('判断前去掉 .test：utils.test.ts 按 utils 判', () => {
    assert.equal(judgeFile(s, 'src/mods/memory/unit/x/utils.test.ts')[0]?.rule, 'HA-NAMING');
  });
  it('杂物三类都带项目写的提示（N1）', () => {
    assert.equal(judgeFile(s, 'runtime/x.json')[0].hint, '运行时内容不进仓库');
    assert.equal(judgeFile(s, 'src/dist/x.js')[0].hint, '别手写构建产物');
    assert.equal(judgeFile(s, 'debug.log')[0].hint, '日志放系统临时目录');
  });
});

describe('全仓检查', () => {
  it('被 .gitignore 忽略的不查；未忽略的杂物照查', () => {
    const root = repo({ ...BASE_FILES, '.gitignore': 'ignored.log\n', 'ignored.log': 'x', 'kept.log': 'x' }, MODULE);
    const r = check(loadConfig(root));
    assert.ok(r.violations.some((v) => v.file === 'kept.log' && v.rule === 'HA-JUNK'));
    assert.ok(!r.violations.some((v) => v.file === 'ignored.log'));
  });
  it('requires：模块目录缺说明文件', () => {
    const root = repo({ ...BASE_FILES, 'src/mods/billing/index.ts': 'export {};\n' }, MODULE);
    const r = check(loadConfig(root));
    assert.ok(r.violations.some((v) => v.rule === 'HA-REQUIRES' && v.file === 'src/mods/billing' && v.create));
  });
  it('符号链接算一个条目，不跟进去', () => {
    const root = repo({ ...BASE_FILES, 'scripts/skills': { link: '../src' } }, MODULE);
    const r = check(loadConfig(root));
    assert.ok(!r.violations.some((v) => v.file.startsWith('scripts/skills/')));
    assert.ok(!r.violations.some((v) => v.file === 'scripts/skills'));
  });
  it('体量：export * 展开 + export default；行数按编辑器口径；未实现的如实列为未检查', () => {
    const r = check(loadConfig(repo(BASE_FILES, MODULE)));
    const exp = r.budgets.find((b) => b.kind === 'index-exports');
    assert.equal(exp.value, 3); // recall + forget（展开）+ default
    const mod = r.budgets.find((b) => b.kind === 'module-lines' && b.target === 'src/mods/memory');
    assert.equal(mod.value, 4); // index.ts 2 行 + recall.ts 2 行
    assert.deepEqual(r.unchecked.map((u) => u.kind), ['function-lines']);
  });
  it('tree：files 与 lines 同一种归属（最深模块）；layer 取槽位 label，没声明为空', () => {
    const r = check(loadConfig(repo(BASE_FILES, MODULE.replace('    title: 模块\n', '    title: 模块\n    label: domain\n    kind: module\n'))));
    const mem = r.tree.find((t) => t.path === 'src/mods/memory');
    assert.equal(mem.layer, 'domain');
    assert.equal(mem.slot, 'mod');
    assert.equal(mem.files, 3);
    const plain = check(loadConfig(repo(BASE_FILES, MODULE))).tree.find((t) => t.path === 'src/mods/memory');
    assert.equal(plain.layer, '');
  });
  it('超限违规带项目的 advice 作为提示', () => {
    const root = repo({ ...BASE_FILES, 'src/mods/memory/services/a.ts': '1\n', 'src/mods/memory/services/b.ts': '1\n' }, MODULE);
    const v = check(loadConfig(root)).violations.find((x) => x.rule === 'HA-BUDGET-DIR-FILES');
    assert.equal(v.hint, '按职责分子目录');
  });
  it('输出确定：两次检查除 generatedAt 外逐字节一致（D10）', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE));
    const strip = (r) => JSON.stringify({ ...r, generatedAt: null });
    assert.equal(strip(check(cfg)), strip(check(cfg)));
    assert.equal(map(cfg), map(cfg));
  });
  it('map 只用项目原文：目录说明取自 AGENTS.md 的「职责」一节', () => {
    const text = map(loadConfig(repo(BASE_FILES, MODULE)));
    assert.match(text, /src\/mods\/memory — 召回与遗忘。/);
    assert.match(text, /新建：`npm run new:mod -- <名字>`/);
    assert.doesNotMatch(text, /不碰身份/); // 只取「职责」，不串到下一节
  });
});

describe('行数口径（N4）：按换行符计，末行无换行 +1，空文件 0', () => {
  const yaml = MODULE.replace('    limit: 5\n    warnAt: 3\n    extensions: [ts]', '    limit: 800\n    warnAt: 400\n    extensions: [ts]');
  const cases = [[800, false, 'warn'], [801, true, 'error'], [400, false, null], [401, false, 'warn']];
  for (const [n, blocked, sev] of cases) {
    it(`${n} 行：${blocked ? '违规' : sev === 'warn' ? '只提醒' : '不提醒'}`, () => {
      const body = 'x\n'.repeat(n);
      const root = repo({ ...BASE_FILES, 'src/mods/memory/services/big.ts': body }, yaml);
      const cfg = loadConfig(root);
      const v = check(cfg).violations.find((x) => x.rule === 'HA-BUDGET-FILE-LINES');
      assert.equal(v?.severity ?? null, sev);
      assert.equal(!!judgeWrite(cfg, 'src/mods/memory/services/big.ts', { content: body }), blocked);
    });
  }
  it('末行无换行 +1；空文件 0', () => {
    const root = repo({ ...BASE_FILES, 'src/mods/memory/services/a.ts': 'x\ny', 'src/mods/memory/repo/b.ts': '' }, yaml);
    const r = check(loadConfig(root));
    assert.equal(r.budgets.find((b) => b.kind === 'module-lines' && b.target === 'src/mods/memory').value, 6);
  });
});

describe('explain 与写入钩子同一结论', () => {
  it('未经脚手架的模块目录：explain 也说不允许', () => {
    const root = repo(BASE_FILES, MODULE);
    const run = spawnSync('node', [BIN, 'explain', 'src/mods/billing/index.ts', '--root', root], { encoding: 'utf8' });
    assert.equal(run.status, 1);
    assert.equal(JSON.parse(run.stdout).violations[0].rule, 'HA-REQUIRES');
  });
  it('{name} 匹配点开头的名字，不匹配空格', () => {
    const root = repo(BASE_FILES, MODULE.replace('files: ["{any}.{ext:yaml|json}"]', 'files: ["{name}"]'));
    const s = loadConfig(root).structure;
    assert.equal(classify(s, 'config/.gitkeep').ok, true);
    assert.equal(classify(s, 'config/a b.txt').ok, false);
    assert.equal(classify(s, 'config/01-开发规范.md').ok, true, '中文文件名');
  });
});

describe('真实目录树：AI 随手建的东西要看得见', () => {
  it('未登记目录标 stray，未提交文件计数', () => {
    const root = repo({ ...BASE_FILES, 'scratch/notes.md': 'x', 'src/mods/memory/tmp/a.ts': '1\n', 'src/mods/memory/unit/x/a.test.ts': '1\n' }, MODULE);
    execFileSync('git', ['add', 'AGENTS.md'], { cwd: root });
    const r = check(loadConfig(root));
    const dir = (p) => r.directories.find((d) => d.path === p);
    assert.equal(dir('scratch').status, 'stray');
    assert.equal(dir('src/mods/memory/tmp').status, 'stray');
    assert.equal(dir('src/mods').status, 'ok', '槽位模式的中间层不是 stray');
    assert.equal(dir('src/mods/memory/unit').status, 'ok', '多段子目录规则的中间层不是 stray');
    assert.equal(dir('src/mods/memory/services').status, 'ok');
    assert.ok(dir('src/mods/memory').untracked >= 2, '还没 git add 的文件计为未提交');
  });
  it('被 .gitignore 忽略但没声明的目录/文件：提醒；声明过的（运行时、构建、本地文件）不提醒', () => {
    const yaml = MODULE.replace('  junkFiles: ["*.log"]', '  junkFiles: ["*.log"]\n  localOnly: [".env"]');
    const root = repo({ ...BASE_FILES, '.gitignore': 'scratch/\nruntime/\nsrc/dist/\n.env\nnotes.txt\n', 'scratch/a.md': 'x', 'runtime/x.json': '{}', 'src/dist/a.js': 'x', '.env': 'A=1', 'notes.txt': 'x' }, yaml);
    const r = check(loadConfig(root));
    const warned = r.violations.filter((v) => v.rule === 'HA-UNDECLARED-IGNORED').map((v) => v.file).sort();
    assert.deepEqual(warned, ['notes.txt', 'scratch']);
    assert.equal(r.directories.find((d) => d.path === 'scratch').status, 'ignored-undeclared');
    assert.equal(r.directories.find((d) => d.path === 'runtime').status, 'ignored');
  });
  it('被忽略的目录里有自己的 .gitignore 时，只报目录一次，不逐个报里面的文件', () => {
    const root = repo({ ...BASE_FILES, '.gitignore': 'cache/\n', 'cache/.gitignore': '*\n', 'cache/a.bin': 'x', 'cache/b.bin': 'x' }, MODULE);
    const warned = check(loadConfig(root)).violations.filter((v) => v.rule === 'HA-UNDECLARED-IGNORED').map((v) => v.file);
    assert.deepEqual(warned, ['cache']);
  });
});

describe('D 轮补充', () => {
  it('.hubagents 目录本身不是 stray', () => {
    const r = check(loadConfig(repo(BASE_FILES, MODULE)));
    assert.equal(r.directories.find((d) => d.path === '.hubagents').status, 'ok');
  });
  it('改了没提交的已跟踪文件计入 modified', () => {
    const root = repo(BASE_FILES, MODULE);
    execFileSync('git', ['add', '-A'], { cwd: root });
    execFileSync('git', ['-c', 'user.email=a@b', '-c', 'user.name=t', 'commit', '-qm', 'x'], { cwd: root });
    writeFileSync(join(root, 'src/mods/memory/services/recall.ts'), 'export const recall = 2;\n');
    const d = check(loadConfig(root)).directories.find((x) => x.path === 'src/mods/memory/services');
    assert.equal(d.modified, 1);
    assert.equal(d.untracked, 0);
  });
  it('读不了的文件列进 unchecked', { skip: process.getuid?.() === 0 }, () => {
    const root = repo({ ...BASE_FILES, 'src/mods/memory/services/locked.ts': 'x\n' }, MODULE);
    execFileSync('chmod', ['000', join(root, 'src/mods/memory/services/locked.ts')]);
    const r = check(loadConfig(root));
    execFileSync('chmod', ['644', join(root, 'src/mods/memory/services/locked.ts')]);
    assert.ok(r.unchecked.some((u) => u.kind === 'unreadable' && u.file.endsWith('locked.ts')));
  });
  it('不是 git 仓库：三类本地声明一视同仁跳过，并注明忽略规则未生效', () => {
    const root = mkdtempSync(join(tmpdir(), 'hubagents-nogit-'));
    temps.push(root);
    for (const [rel, body] of Object.entries({ ...BASE_FILES, 'runtime/r.json': '{}', 'src/dist/a.js': 'x', '.env': 'A=1' })) {
      mkdirSync(dirname(join(root, rel)), { recursive: true });
      writeFileSync(join(root, rel), body);
    }
    mkdirSync(join(root, '.hubagents'));
    writeFileSync(join(root, '.hubagents/structure.yaml'), MODULE.replace('  junkFiles: ["*.log"]', '  junkFiles: ["*.log"]\n  localOnly: [".env"]'));
    const r = check(loadConfig(root));
    assert.ok(!r.violations.some((v) => ['runtime/r.json', 'src/dist/a.js', '.env'].includes(v.file)), JSON.stringify(r.violations));
    assert.equal(r.unchecked[0].kind, 'gitignore');
  });
});

describe('erp-admin 试用反馈', () => {
  it('未登记目录只在最上层报一条，写明文件数', () => {
    const many = {};
    for (let i = 0; i < 30; i++) many[`web-proto/pages/p${i}.html`] = 'x';
    const r = check(loadConfig(repo({ ...BASE_FILES, ...many }, MODULE)));
    const hits = r.violations.filter((v) => v.file.startsWith('web-proto'));
    assert.equal(hits.length, 1);
    assert.equal(hits[0].file, 'web-proto');
    assert.match(hits[0].message, /里面 30 个文件/);
  });
  it('被忽略但未声明的条目带文件数和大小，文案只有路径和大小', () => {
    const root = repo({ ...BASE_FILES, '.gitignore': 'out/\n', 'out/a.bin': 'x'.repeat(2048), 'out/b.bin': 'y' }, MODULE);
    const r = check(loadConfig(root));
    const v = r.violations.find((x) => x.rule === 'HA-UNDECLARED-IGNORED');
    assert.equal(v.message, 'out/（2 个文件，2.0KB）');
    const d = r.directories.find((x) => x.path === 'out');
    assert.equal(d.files, 2);
    assert.equal(d.bytes, 2049);
    assert.match(r.rules.find((x) => x.id === 'HA-UNDECLARED-IGNORED').title, /不属于运行时目录/);
  });
});

describe('被忽略但未声明：严重程度由项目定', () => {
  const files = { ...BASE_FILES, '.gitignore': '2026-*/\n', '2026-09-04/info.log': 'x', '2026-09-14/warn.log': 'y' };
  it('默认是提醒，退出码 0', () => {
    const root = repo(files, MODULE);
    const r = check(loadConfig(root));
    const hits = r.violations.filter((v) => v.rule === 'HA-UNDECLARED-IGNORED');
    assert.equal(hits.length, 2);
    assert.ok(hits.every((v) => v.severity === 'warn'));
    assert.equal(r.directories.find((d) => d.path === '2026-09-04').warnings, 1);
  });
  it('undeclaredSeverity: error → 违规，目录计入 errors，check 退出码 1', () => {
    const yaml = MODULE.replace('  junkFiles: ["*.log"]', '  junkFiles: ["*.log"]\n  undeclaredSeverity: error');
    const root = repo(files, yaml);
    const r = check(loadConfig(root));
    assert.ok(r.violations.filter((v) => v.rule === 'HA-UNDECLARED-IGNORED').every((v) => v.severity === 'error'));
    const d = r.directories.find((x) => x.path === '2026-09-04');
    assert.equal(d.errors, 1);
    assert.equal(d.warnings, 0);
    const run = spawnSync('node', [BIN, 'check', '--root', root, '--no-extensions'], { encoding: 'utf8' });
    assert.equal(run.status, 1);
  });
  it('只接受 warn / error', () => {
    const root = repo(BASE_FILES, MODULE.replace('  junkFiles: ["*.log"]', '  junkFiles: ["*.log"]\n  undeclaredSeverity: fatal'));
    assert.throws(() => loadConfig(root), (e) => e instanceof ConfigError && /undeclaredSeverity 只能是 warn 或 error/.test(e.message));
  });
});

describe('配置校验（B9）', () => {
  const bad = (yaml, re) => {
    const root = repo(BASE_FILES, yaml);
    assert.throws(() => loadConfig(root), (e) => e instanceof ConfigError && re.test(e.message));
  };
  it('不认识的字段报错并带行号', () => bad(MODULE.replace('    files: [app.ts]', '    fiels: [app.ts]'), /structure\.yaml:\d+ .*不认识的字段 fiels/));
  it('槽位 id 重复', () => bad(MODULE.replace('  - id: cfg', '  - id: src'), /槽位 id 重复：src/));
  it('appliesTo 引用不存在的槽位', () => bad(MODULE.replace('appliesTo: [mod]', 'appliesTo: [modd]'), /不存在的槽位：modd/));
  it('YAML 语法错误', () => bad(`${MODULE}\n  - : [`, /YAML 语法错误/));
  it('占位符拼错（{kebap}）报错，而不是当字面值', () => bad(MODULE.replace('pattern: src/mods/{kebab}/', 'pattern: src/mods/{kebap}/'), /槽位 mod 的模式写错了.*\{kebap\}/));
  it('豁免必须写理由', () => bad(MODULE.replace('exempt: []', 'exempt:\n  - path: a\n    kinds: [dir-files]'), /缺少 reason/));
  it('配置坏了时写入钩子拒绝', () => {
    const root = repo(BASE_FILES, MODULE.replace('    files: [app.ts]', '    fiels: [app.ts]'));
    const run = spawnSync('node', [BIN, 'hook', 'write', '--root', root], { input: JSON.stringify({ tool_input: { file_path: join(root, 'src/app.ts') } }), encoding: 'utf8' });
    assert.equal(JSON.parse(run.stdout).hookSpecificOutput.permissionDecision, 'deny');
  });
});

describe('钩子', () => {
  it('写入：拒绝时带项目的 hint 和 create；受保护路径是「询问」', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE));
    const v = judgeWrite(cfg, 'src/mods/memory/lib/x.ts');
    assert.equal(v.decision, 'deny');
    assert.match(v.reason, /模块里只允许/);
    assert.match(v.reason, /npm run new:mod/);
    assert.equal(judgeWrite(cfg, 'tools/guard/x.mjs').decision, 'ask');
  });
  it('requires 写入时：目录不存在时连手写说明文件也拦（B2）', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE));
    assert.equal(judgeWrite(cfg, 'src/mods/billing/AGENTS.md').violations[0].rule, 'HA-REQUIRES');
    assert.equal(judgeWrite(cfg, 'src/mods/memory/services/x.ts'), null);
  });
  it('Edit 用编辑后的内容算行数；替换目标找不到时只判路径（B6）', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE));
    const grow = { old_string: 'export const recall = 1;', new_string: 'a\nb\nc\nd\ne' };
    assert.equal(judgeWrite(cfg, 'src/mods/memory/services/recall.ts', grow).violations[0].rule, 'HA-BUDGET-FILE-LINES');
    assert.equal(judgeWrite(cfg, 'src/mods/memory/services/recall.ts', { old_string: '不存在', new_string: 'x\n'.repeat(99) }), null);
  });
  it('命令行：命中禁止规则就拒，正常命令放行（B5）', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE, { 'rules.yaml': 'version: 1\ncommands:\n  blocked:\n    - pattern: "git commit .*--no-verify"\n      why: 不许跳过提交钩子\n' }));
    assert.equal(hookBash(cfg, { tool_input: { command: 'git commit -m x --no-verify' } }).hookSpecificOutput.permissionDecision, 'deny');
    assert.equal(hookBash(cfg, { tool_input: { command: 'git commit -m x' } }), null);
  });
  it('收工：第一次拦并写事件；第二次（stop_hook_active）放行且不写事件（B7）', () => {
    const root = repo({ ...BASE_FILES, 'PLAN.md': 'x' }, MODULE);
    const cfg = loadConfig(root);
    const events = join(root, 'runtime/hubagents/events.jsonl');
    assert.equal(hookStop(cfg, {}).decision, 'block');
    assert.equal(readFileSync(events, 'utf8').trim().split('\n').length, 1);
    assert.ok(hookStop(cfg, { stop_hook_active: true }).systemMessage);
    assert.equal(readFileSync(events, 'utf8').trim().split('\n').length, 1);
  });
});

describe('命令行输出', () => {
  it('大报告接管道时不被截断（实测曾在 64KB 处截断）', () => {
    const many = {};
    for (let i = 0; i < 1500; i++) many[`stray${i}/x.md`] = 'x';
    const root = repo({ ...BASE_FILES, ...many }, MODULE);
    const run = spawnSync('node', [BIN, 'check', '--root', root, '--no-extensions'], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
    assert.ok(run.stdout.length > 65536);
    assert.doesNotThrow(() => JSON.parse(run.stdout));
  });
});

describe('提交闸（B8）', () => {
  it('--staged：位置只判暂存区文件，体量照样全仓', () => {
    const root = repo({ ...BASE_FILES, 'PLAN.md': 'x', 'src/mods/memory/services/a.ts': '1\n', 'src/mods/memory/services/b.ts': '1\n' }, MODULE);
    execFileSync('git', ['add', 'src/app.ts'], { cwd: root });
    const r = check(loadConfig(root), { staged: true });
    assert.ok(!r.violations.some((v) => v.file === 'PLAN.md'), '没暂存的 PLAN.md 不判位置');
    assert.ok(r.violations.some((v) => v.rule === 'HA-BUDGET-DIR-FILES'), '体量仍全仓');
    execFileSync('git', ['add', 'PLAN.md'], { cwd: root });
    assert.ok(check(loadConfig(root), { staged: true }).violations.some((v) => v.file === 'PLAN.md'));
  });
});

describe('仓库外与自保', () => {
  it('outside.blocked：写进 ~/.claude 的记忆/技能被拒，带项目提示；其他仓库外路径放行', () => {
    const yaml = `${MODULE}\noutside:\n  blocked:\n    - pattern: "~/.claude/projects/*/memory/**"\n    - pattern: "~/.claude/skills/**"\n  hint: 项目的记忆、技能放本仓库\n`;
    const root = repo(BASE_FILES, yaml);
    const home = process.env.HOME;
    const input = (p) => JSON.stringify({ tool_input: { file_path: p, content: 'x' } });
    const run = (p) => spawnSync('node', [BIN, 'hook', 'write', '--root', root], { input: input(p), encoding: 'utf8' }).stdout;
    assert.equal(JSON.parse(run(`${home}/.claude/projects/x/memory/a.md`)).hookSpecificOutput.permissionDecision, 'deny');
    assert.match(JSON.parse(run(`${home}/.claude/skills/a/SKILL.md`)).hookSpecificOutput.permissionDecisionReason, /项目的记忆、技能放本仓库/);
    assert.equal(run('/tmp/somewhere/else.md'), '');
  });
  it('.hubagents/ 默认受保护（改规则要人确认）', () => {
    const cfg = loadConfig(repo(BASE_FILES, MODULE));
    assert.equal(judgeWrite(cfg, '.hubagents/structure.yaml').decision, 'ask');
  });
  it('配置缓存损坏时重新解析，不报错也不放行', () => {
    const root = repo(BASE_FILES, MODULE);
    loadConfig(root); // 写缓存
    const { createHash } = require('node:crypto');
    const cacheDir = join(tmpdir(), 'hubagents-cache');
    const file = join(cacheDir, `${createHash('sha1').update(join(root, '.hubagents')).digest('hex')}.json`);
    writeFileSync(file, '{坏掉的');
    const cfg = loadConfig(root);
    assert.equal(judgeWrite(cfg, 'src/mods/memory/lib/x.ts').decision, 'deny');
  });
});

describe('扩展合并（A6）', () => {
  const ext = (cmd) => ({ name: 'x', extensions: [{ report: cmd }] });
  const root = repo(BASE_FILES, MODULE);
  const ok = `echo '{"protocol":1,"summary":{"errors":1,"warnings":0,"files":1},"violations":[{"rule":"R7","severity":"error","file":"a.ts","message":"m","hint":"h"}],"rules":[{"id":"R7","title":"t","errors":1,"warnings":0}],"budgets":[],"tree":[],"protected":[]}'; exit 1`;
  it('扩展有违规：并入违规与规则，总数跟着变', () => {
    const merged = merge(check(loadConfig(root)), runExtensions(root, ext(ok)));
    assert.ok(merged.violations.some((v) => v.rule === 'R7'));
    assert.equal(merged.summary.errors, 1);
  });
  it('扩展违规计入 tree（最深模块）和 directories；budgets 不并入扩展的', () => {
    const mod = `echo '{"protocol":1,"summary":{"errors":1,"warnings":0,"files":1},"violations":[{"rule":"R4","severity":"error","file":"src/mods/memory/services/recall.ts","message":"m","hint":"h"}],"rules":[],"budgets":[{"kind":"dir-files","target":"src","value":99,"limit":15}],"tree":[],"protected":[]}'; exit 1`;
    const root2 = repo(BASE_FILES, MODULE);
    const merged = merge(check(loadConfig(root2)), runExtensions(root2, ext(mod)));
    assert.equal(merged.tree.find((t) => t.path === 'src/mods/memory').errors, 1);
    assert.equal(merged.directories.find((d) => d.path === 'src/mods/memory/services').errors, 1);
    assert.equal(merged.directories.find((d) => d.path === 'src').errors, 1);
    assert.ok(!merged.budgets.some((b) => b.value === 99), '扩展的 budgets 不并入');
  });
  it('扩展出错（退出码 2）：整体出错，不能显示成通过', () => {
    assert.throws(() => runExtensions(root, ext("echo '引擎坏了' >&2; exit 2")), /退出码 2/);
  });
  it('扩展退出码 1 但输出不是 JSON：出错', () => {
    assert.throws(() => runExtensions(root, ext('exit 1')), /不是 JSON/);
  });
  it('扩展占用 HA- 前缀：出错', () => {
    assert.throws(() => runExtensions(root, ext(ok.replace(/R7/g, 'HA-X'))), /HA- 开头/);
  });
  it('命令行 check：扩展出错时退出码 2', () => {
    const r2 = repo(BASE_FILES, MODULE, { 'project.yaml': "version: 1\nextensions:\n  - report: \"exit 2\"\n" });
    const run = spawnSync('node', [BIN, 'check', '--root', r2], { encoding: 'utf8' });
    assert.equal(run.status, 2);
    assert.equal(run.stdout, '');
  });
});

void existsSync;

describe('init：按现状生成初稿', () => {
  const bare = (files) => {
    const root = mkdtempSync(join(tmpdir(), 'hubagents-init-'));
    temps.push(root);
    execFileSync('git', ['init', '-q'], { cwd: root });
    for (const [rel, body] of Object.entries(files)) {
      mkdirSync(dirname(join(root, rel)), { recursive: true });
      writeFileSync(join(root, rel), body);
    }
    return root;
  };
  const cli = (args) => spawnSync(process.execPath, [join(dirname(fileURLToPath(import.meta.url)), '../bin/hubagents.mjs'), ...args], { encoding: 'utf8' });

  it('写入后检查是 0 违规；构建产物和系统杂物已声明，其余被忽略的照常提醒', () => {
    const root = bare({
      'package.json': JSON.stringify({ dependencies: { next: '15' } }),
      'README.md': '',
      '.gitignore': 'node_modules/\n.DS_Store\nlogs/\n',
      'src/app/page.tsx': '',
      'src/Weird Name (1).tsx': '',
      'node_modules/x/index.js': '',
      '.DS_Store': '',
      'logs/2026-11-20/info.log': 'x',
    });
    const result = writeDraft(root);
    assert.equal(result.framework, 'nextjs');
    assert.deepEqual(result.facts.buildDirs, ['node_modules']);
    assert.deepEqual(result.facts.junkFiles, ['.DS_Store']);
    assert.deepEqual(result.facts.undeclaredIgnored, ['logs/']);
    const report = check(loadConfig(root));
    assert.equal(report.summary.errors, 0, JSON.stringify(report.violations));
    assert.deepEqual(report.violations.map((v) => `${v.rule}:${v.file}`), ['HA-UNDECLARED-IGNORED:logs']);
  });

  it('默认只预览不写盘；已有 .hubagents/ 时拒绝覆盖（退出码 2）', () => {
    const root = bare({ 'go.mod': 'module x', 'main.go': '' });
    const dry = cli(['init', '--root', root]);
    assert.equal(dry.status, 0);
    assert.equal(JSON.parse(dry.stdout).framework, 'go');
    assert.equal(existsSync(join(root, '.hubagents')), false);
    assert.equal(cli(['init', '--write', '--root', root]).status, 0);
    assert.ok(existsSync(join(root, '.hubagents/structure.yaml')));
    const again = cli(['init', '--write', '--root', root]);
    assert.equal(again.status, 2);
    assert.match(again.stderr, /已存在，不覆盖/);
  });

  it('框架只按标志文件识别；根目录认不出时看一层子目录', () => {
    const cases = [
      [{ 'Package.swift': '' }, 'swiftpm'],
      [{ 'package.json': JSON.stringify({ workspaces: ['apps/*'] }) }, 'node-monorepo'],
      [{ 'package.json': JSON.stringify({ dependencies: { vue: '3' } }) }, 'vue'],
      [{ 'pyproject.toml': '' }, 'python'],
      [{ 'settings.gradle': '' }, 'android'],
      [{ 'server/go.mod': '', 'web/package.json': JSON.stringify({ dependencies: { vue: '3' } }) }, 'go+vue'],
      [{ 'notes.txt': '' }, 'unknown'],
    ];
    for (const [files, expected] of cases) assert.equal(draft(bare(files)).framework, expected, JSON.stringify(files));
  });
});
