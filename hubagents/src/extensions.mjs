// 项目自带规则（project.yaml 的 extensions）：跑它们的 report 命令，并入声明式检查的结果。
//
// **任何一个扩展出错，整体就是出错**（退出码 2）：扩展管的是必须读代码的规则（引用方向、
// 环境变量……），它没跑成时把声明式那半边的「通过」当成全部通过，就是在骗人。
//
// 安全：report 是一条会被执行的命令，来自项目仓库。命令行里由用户自己执行，责任在用户；
// Hub 对新接入项目第一次执行前要人确认（见 SPEC「信任」）。
import { spawnSync } from 'node:child_process';

export class ExtensionError extends Error {
  name = 'ExtensionError';
}

export function runExtensions(root, project) {
  const results = [];
  for (const ext of project.extensions ?? []) {
    const run = spawnSync('/bin/sh', ['-c', ext.report], { cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
    if (run.error) throw new ExtensionError(`扩展命令没跑起来：${ext.report}（${run.error.message}）`);
    if (run.status !== 0 && run.status !== 1) {
      throw new ExtensionError(`扩展 ${ext.report} 以退出码 ${run.status} 结束：\n${(run.stderr || '').trim().split('\n').slice(-8).join('\n')}`);
    }
    let report;
    try {
      report = JSON.parse(run.stdout);
    } catch {
      throw new ExtensionError(`扩展 ${ext.report} 的输出不是 JSON（退出码 ${run.status}）`);
    }
    if (report.protocol !== 1) throw new ExtensionError(`扩展 ${ext.report} 的协议版本是 ${report.protocol}，只认 1`);
    if ((report.rules ?? []).some((r) => String(r.id).startsWith('HA-'))) {
      throw new ExtensionError(`扩展 ${ext.report} 用了 HA- 开头的规则编号，那是声明式检查保留的前缀`);
    }
    results.push(report);
  }
  return results;
}

/**
 * 合并（规范条文）：扩展只贡献 violations 和 rules；budgets、tree、directories 只取 hubagents 自己算的 ——
 * 并行期旧引擎也会输出 dir-files 等，并进来每项会出现两次。
 * 扩展的违规按 file 计入：tree 归到包含它的最深模块（和 files、lines 同一种归属），directories 逐级计入。
 * 不计的话，内容类违规（引用方向、环境变量）只在列表里有，目录图上永远是绿的。
 */
export function merge(base, extensions) {
  if (!extensions.length) return base;
  const out = structuredClone(base);
  const deepest = [...out.tree].sort((a, b) => b.path.length - a.path.length);
  const dirs = new Map((out.directories ?? []).map((d) => [d.path, d]));
  for (const ext of extensions) {
    for (const v of ext.violations ?? []) {
      out.violations.push(v);
      const key = v.severity === 'warn' ? 'warnings' : 'errors';
      const file = v.file ?? '';
      const owner = deepest.find((t) => file === t.path || file.startsWith(`${t.path}/`));
      if (owner) owner[key] += 1;
      const parts = file.split('/');
      for (let i = 1; i <= parts.length; i++) {
        const d = dirs.get(parts.slice(0, i).join('/'));
        if (d) d[key] += 1;
      }
    }
    out.rules.push(...(ext.rules ?? []));
    out.protected = [...new Set([...out.protected, ...(ext.protected ?? [])])];
  }
  out.violations.sort((a, b) => (a.file ?? '').localeCompare(b.file ?? '') || a.rule.localeCompare(b.rule) || a.message.localeCompare(b.message));
  out.summary.errors = out.violations.filter((v) => v.severity !== 'warn').length;
  out.summary.warnings = out.violations.filter((v) => v.severity === 'warn').length;
  return out;
}
