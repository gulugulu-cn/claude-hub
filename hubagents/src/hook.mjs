// Claude Code 钩子：写入（PreToolUse: Write/Edit/MultiEdit/NotebookEdit）、命令行（PreToolUse: Bash）、
// 收工（Stop）。拦截时把事件追加到事件流（规范检查协议 v1 的 events 格式）。
//
// 依赖没装（新克隆还没 npm ci）时，钩子入口必须拒绝而不是放行 —— 那一层由项目钩子配置里的
// 外壳命令负责（见 SPEC），这里是装好之后的逻辑。
import { randomUUID } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join, relative } from 'node:path';
import { classify, hintFor, instanceDir } from './classify.mjs';
import { check, isProtected, judgeFile } from './check.mjs';

const DEFAULT_EVENTS = 'runtime/hubagents/events.jsonl';

function eventsPath(config) {
  return join(config.root, config.project.events ?? DEFAULT_EVENTS);
}

/** 追加一条事件；超过 1000 行截到最近 500 行（协议 v1 约定）。 */
export function appendEvent(config, event) {
  const file = eventsPath(config);
  mkdirSync(dirname(file), { recursive: true });
  appendFileSync(file, `${JSON.stringify({ protocol: 1, id: randomUUID(), at: new Date().toISOString(), ...event })}\n`);
  const lines = readFileSync(file, 'utf8').split('\n').filter(Boolean);
  if (lines.length > 1000) {
    writeFileSync(`${file}.tmp`, `${lines.slice(-500).join('\n')}\n`);
    renameSync(`${file}.tmp`, file);
  }
}

function reasonText(v) {
  return [v.message, v.hint, v.create ? `新建用：${v.create}` : null].filter(Boolean).join('\n');
}

function pre(decision, reason) {
  return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: decision, permissionDecisionReason: reason } };
}

/** 编辑后的完整内容；替换目标找不到时返回 null（只判路径）。 */
function contentAfter(root, rel, input) {
  if (typeof input.content === 'string') return input.content;
  let text;
  try {
    text = readFileSync(join(root, rel), 'utf8');
  } catch {
    return null;
  }
  const edits = input.edits ?? (input.old_string !== undefined ? [input] : []);
  for (const e of edits) {
    if (!text.includes(e.old_string)) return null;
    text = e.replace_all ? text.split(e.old_string).join(e.new_string) : text.replace(e.old_string, e.new_string);
  }
  return text;
}

/**
 * 路径类判定（位置、命名、杂物、requires 的写入时语义）。explain 和写入钩子共用它，
 * 保证「这里能不能放」对人、对 AI、对钩子是同一个答案。
 */
export function judgePath(config, rel) {
  const { root, structure } = config;
  const found = judgeFile(structure, rel);
  // requires 的写入时语义：实例目录里还没有必需文件，往里写任何东西（包括手写必需文件本身）都拦。
  if (!found.length) {
    const slot = classify(structure, rel).slot;
    if (slot?.requires.length && rel.split('/').length > slot.segments.length) {
      const dir = instanceDir(slot, rel);
      const missing = slot.requires.filter((r) => !existsSync(join(root, dir, r)));
      if (missing.length) {
        const h = hintFor(slot);
        found.push({
          rule: 'HA-REQUIRES',
          severity: 'error',
          file: rel,
          message: `${dir}/ 还没有 ${missing.join('、')}（项目声明这类目录必须先有它）`,
          hint: h.hint,
          ...(h.create ? { create: h.create } : {}),
        });
      }
    }
  }
  return found;
}

/**
 * 写入的纯判定：不写事件、不碰磁盘以外的状态。返回 null（放行）或 { decision, rel, violations, reason }。
 * 一致性测试只调这个，保证验证别的项目时一个字节都不往人家仓库里写。
 */
export function judgeWrite(config, rel, toolInput = {}) {
  const { root, structure } = config;
  if (isProtected(structure, rel)) {
    return { decision: 'ask', rel, violations: [], reason: `${rel} 是项目声明的受保护路径，改动需要人确认` };
  }
  const found = judgePath(config, rel);

  // 单文件行数：用编辑后的内容算。
  if (!found.length) {
    const after = contentAfter(root, rel, toolInput);
    if (after !== null) {
      for (const limit of structure.limits.filter((l) => l.kind === 'file-lines')) {
        const ext = rel.slice(rel.lastIndexOf('.') + 1);
        if (limit.extensions && !limit.extensions.includes(ext)) continue;
        const n = after.split('\n').length - (after.endsWith('\n') ? 1 : 0);
        if (n > limit.limit && limit.severity !== 'warn') {
          found.push({
            rule: 'HA-BUDGET-FILE-LINES',
            severity: 'error',
            file: rel,
            message: `${limit.title ?? '单文件行数'}：写入后 ${n} 行，超过上限 ${limit.limit}`,
            hint: limit.advice ?? null,
          });
        }
      }
    }
  }

  const errors = found.filter((v) => v.severity === 'error');
  if (!errors.length) return null;
  return { decision: 'deny', rel, violations: errors, reason: errors.map(reasonText).join('\n\n') };
}

/** 仓库外路径的纯判定。没声明 outside 就全部放行。 */
export function judgeOutside(config, abs) {
  const { blocked, hint } = config.structure.outside;
  const hit = blocked.find((b) => b.re.test(abs.replace(/^\//, '')));
  if (!hit) return null;
  const v = { rule: 'HA-OUTSIDE', severity: 'error', file: abs, message: hit.why ?? `${abs} 在项目声明的仓库外禁止写入位置（${hit.src}）`, hint };
  return { decision: 'deny', violations: [v], reason: reasonText(v) };
}

export function hookWrite(config, input) {
  const target = input.tool_input?.file_path ?? input.tool_input?.notebook_path;
  if (!target || !config.structure) return null;
  const abs = isAbsolute(target) ? target : join(input.cwd ?? config.root, target);
  const rel = relative(config.root, abs);
  if (rel.startsWith('..') || isAbsolute(rel)) {
    // 仓库外：只管项目声明的 outside.blocked（例如项目的记忆、技能不许写进 ~/.claude，会污染其他项目）。
    const verdict = judgeOutside(config, abs);
    if (!verdict) return null;
    appendEvent(config, { gate: 'write', action: 'blocked', file: abs, session: input.session_id, violations: verdict.violations });
    return pre('deny', verdict.reason);
  }
  const verdict = judgeWrite(config, rel, input.tool_input ?? {});
  if (!verdict) return null;
  appendEvent(config, {
    gate: 'write',
    action: verdict.decision === 'ask' ? 'asked' : 'blocked',
    file: rel,
    session: input.session_id,
    violations: verdict.violations,
  });
  return pre(verdict.decision, verdict.reason);
}

export function hookBash(config, input) {
  const command = input.tool_input?.command;
  const blocked = config.rules?.commands?.blocked ?? [];
  if (!command) return null;
  for (const b of blocked) {
    if (new RegExp(b.pattern).test(command)) {
      const v = { rule: 'COMMAND', severity: 'error', file: null, message: b.why ?? `命令匹配了禁止规则 ${b.pattern}`, hint: b.hint ?? null };
      appendEvent(config, { gate: 'bash', action: 'blocked', command: command.slice(0, 200), session: input.session_id, violations: [v] });
      return pre('deny', reasonText(v));
    }
  }
  return null;
}

/**
 * 收工：有违规就拦一次；第二次（stop_hook_active）放行，只提示，且**不写事件**
 * （放行那次写 blocked 事件会让 Hub 多报一次并不存在的拦截 —— artux-v2 修过的缺陷）。
 */
export function hookStop(config, input) {
  const report = check(config);
  const errors = report.violations.filter((v) => v.severity === 'error');
  if (!errors.length) return null;
  const text = errors.slice(0, 10).map((v) => `${v.file}：${reasonText(v)}`).join('\n\n');
  if (input.stop_hook_active) return { systemMessage: `规范检查仍有 ${errors.length} 条违规，未再拦截：\n${text}` };
  appendEvent(config, { gate: 'stop', action: 'blocked', session: input.session_id, violations: errors });
  return { decision: 'block', reason: `规范检查有 ${errors.length} 条违规（来自项目声明的规则）：\n\n${text}` };
}
