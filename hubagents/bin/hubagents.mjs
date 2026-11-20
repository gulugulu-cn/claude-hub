#!/usr/bin/env node
// hubagents —— .hubagents/ 声明的通用检查器。
//
// 退出码（规范检查协议 v1）：0 无违规；1 有违规（报告照常输出）；2 检查器或扩展自身出错 / 配置坏了。
// 钩子每次写入都起一个进程，启动开销直接算进 AI 的每一次写文件。所以：打开编译缓存，
// 并且按命令只加载用得到的模块（见下面的 await import）。
import module from 'node:module';
module.enableCompileCache?.();
import { readFileSync, writeSync } from 'node:fs';
import { resolve } from 'node:path';
import { ConfigError, loadConfig } from '../src/config.mjs';

const args = process.argv.slice(2);
const flag = (name) => {
  const i = args.indexOf(name);
  if (i < 0) return null;
  const v = args[i + 1];
  args.splice(i, 2);
  return v;
};
const has = (name) => {
  const i = args.indexOf(name);
  if (i < 0) return false;
  args.splice(i, 1);
  return true;
};

const root = resolve(flag('--root') ?? process.cwd());
const configDir = flag('--config');
const noExtensions = has('--no-extensions');
const staged = has('--staged');
const write = has('--write');
const [command, ...rest] = args;

// 同步写 stdout：输出接管道时（CI 里几乎总是），process.stdout.write 是异步的，
// 紧跟着的 process.exit() 会把还没写完的部分丢掉 —— 实测在 64KB 处截断，下游拿到半截 JSON。
function emit(text) {
  const buf = Buffer.from(text);
  let off = 0;
  while (off < buf.length) {
    try {
      off += writeSync(1, buf, off);
    } catch (e) {
      if (e.code !== 'EAGAIN') throw e;
    }
  }
}

function fail(message, code = 2) {
  process.stderr.write(`hubagents 自身出错：${message}\n`);
  process.exit(code);
}

// init 在「还没有声明」时运行，必须在读配置之前分流。
if (command === 'init') {
  const { InitError, draft, writeDraft } = await import('../src/init.mjs');
  try {
    emit(`${JSON.stringify(write ? writeDraft(root) : draft(root), null, 2)}\n`);
    process.exit(0);
  } catch (e) {
    fail(e instanceof InitError ? e.message : e.stack);
  }
}

let config;
try {
  config = loadConfig(root, configDir ? resolve(configDir) : undefined);
} catch (e) {
  if (command === 'hook') {
    // 配置坏了：写入一律拒绝（拿不准就拒绝），其他钩子放行但说明原因。
    const input = JSON.parse(readFileSync(0, 'utf8') || '{}');
    if (rest[0] === 'write' || rest[0] === 'bash') {
      emit(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: `.hubagents 配置有错，修好之前不允许写入：${e.message}` } }));
      process.exit(0);
    }
    void input;
  }
  fail(e instanceof ConfigError ? e.message : e.stack);
}
if (!config) fail(`${root} 没有 .hubagents/ 声明`);

try {
  switch (command) {
    case 'check': {
      const { check } = await import('../src/check.mjs');
      const { merge, runExtensions } = await import('../src/extensions.mjs');
      let report = check(config, { staged });
      if (!noExtensions) report = merge(report, runExtensions(root, config.project));
      emit(`${JSON.stringify(report, null, 2)}\n`);
      process.exit(report.summary.errors > 0 ? 1 : 0);
    }
    case 'explain': {
      const rel = rest[0];
      if (!rel) fail('用法：hubagents explain <仓库相对路径>');
      const { isProtected } = await import('../src/check.mjs');
      const { classify, hintFor } = await import('../src/classify.mjs');
      const { judgePath } = await import('../src/hook.mjs');
      const found = judgePath(config, rel);
      const verdict = classify(config.structure, rel);
      const h = hintFor(verdict.slot);
      const out = {
        path: rel,
        ok: found.length === 0,
        slot: verdict.slot ? { id: verdict.slot.id, pattern: verdict.slot.pattern, title: verdict.slot.title ?? null } : null,
        violations: found,
        protected: isProtected(config.structure, rel),
        hint: h?.hint ?? null,
        create: h?.create ?? null,
        source: h?.source ?? null,
      };
      emit(`${JSON.stringify(out, null, 2)}\n`);
      process.exit(out.ok ? 0 : 1);
    }
    case 'map': {
      const { map } = await import('../src/map.mjs');
      try {
        emit(`${map(config, rest[0] ?? '')}\n`);
        process.exit(0);
      } catch (e) {
        if (e.code === 'NO_PATH') {
          process.stderr.write(`${e.message}\n`);
          process.exit(1);
        }
        throw e;
      }
    }
    case 'hook': {
      const input = JSON.parse(readFileSync(0, 'utf8') || '{}');
      const kind = rest[0];
      const { hookBash, hookStop, hookWrite } = await import('../src/hook.mjs');
      const out =
        kind === 'write' ? hookWrite(config, input) : kind === 'bash' ? hookBash(config, input) : kind === 'stop' ? hookStop(config, input) : fail(`不认识的钩子：${kind}`);
      if (out) emit(JSON.stringify(out));
      process.exit(0);
    }
    default:
      fail('用法：hubagents <init [--write]|check [--staged]|explain <路径>|map [路径]|hook <write|bash|stop>> [--root 目录] [--config 声明目录] [--no-extensions]');
  }
} catch (e) {
  fail(e.name === 'ExtensionError' ? e.message : e.stack);
}
