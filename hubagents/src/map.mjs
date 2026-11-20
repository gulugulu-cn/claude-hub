// 给 AI 读的目录树（Markdown）。这是正本：Hub 的「复制给 AI」直接用它，不自己拼。
//
// 内容只有两类：项目声明原文（槽位的 title/doc/hint/create、上限的 why/advice）和
// nodeDoc 指向的目录说明原文。检查器不添加任何自己的建议。
import { instanceDir, selectSlot } from './classify.mjs';
import { listFiles } from './files.mjs';
import { readNodeDoc } from './docs.mjs';

function under(path, prefix) {
  return !prefix || path === prefix || path.startsWith(`${prefix}/`) || prefix.startsWith(`${path}/`);
}

export function map(config, subpath = '') {
  const { root, structure } = config;
  if (!structure) throw new Error('没有 .hubagents/structure.yaml');
  const prefix = subpath.replace(/\/+$/, '');
  const files = listFiles(root, structure.ignore.buildDirs);
  if (prefix && !files.some((f) => under(f, prefix))) {
    const e = new Error(`仓库里没有 ${prefix}`);
    e.code = 'NO_PATH';
    throw e;
  }

  // 现有实例：带 requires 或 nodeDoc 的槽位，列出每个实际存在的目录。
  const instances = new Map();
  for (const rel of files) {
    const slot = selectSlot(structure, rel);
    if (!slot || (!slot.requires.length && !slot.nodeDoc)) continue;
    if (rel.split('/').length <= slot.segments.length) continue;
    const dir = instanceDir(slot, rel);
    if (!instances.has(slot.id)) instances.set(slot.id, new Set());
    instances.get(slot.id).add(dir);
  }

  const out = [];
  out.push(`# ${config.project.name ?? 'project'} 目录结构${prefix ? `：${prefix}/` : ''}`);
  out.push('');
  out.push('> 来源：.hubagents/structure.yaml 与各目录的说明文件。');
  out.push('');

  for (const slot of structure.slots) {
    const shown = slot.pattern.replace(/\/+$/, '') || '（仓库根）';
    if (prefix && !under(slot.pattern.replace(/\/+$/, '').split('{')[0].replace(/\/$/, ''), prefix)) {
      const inst = [...(instances.get(slot.id) ?? [])].filter((d) => under(d, prefix));
      if (!inst.length) continue;
    }
    out.push(`## ${shown}/ — ${slot.title ?? slot.id}`);
    if (slot.doc) out.push('', slot.doc);
    const allow = [];
    if (slot.files?.length) allow.push(`本层文件：${slot.files.join('、')}`);
    for (const d of slot.dirs ?? []) {
      const depth = d.depth === 'any' ? '任意深度' : d.depth ? `可再分 ${d.depth} 层` : '';
      allow.push(`子目录 ${d.pattern || '（任意）'}${depth ? `（${depth}）` : ''}：${(d.files ?? []).join('、')}`);
    }
    if (slot.requires?.length) allow.push(`必须先有：${slot.requires.join('、')}`);
    if (allow.length) out.push('', ...allow.map((a) => `- ${a}`));
    if (slot.create) out.push(`- 新建：\`${slot.create}\``);
    if (slot.source) out.push(`- 依据：${slot.source}`);
    const inst = [...(instances.get(slot.id) ?? [])].filter((d) => under(d, prefix)).sort();
    if (inst.length) {
      out.push('', '现有：');
      for (const dir of inst) {
        const nd = readNodeDoc(root, dir, slot, structure);
        out.push(`- ${dir}${nd?.title ? ` — ${nd.title}` : ''}`);
      }
    }
    out.push('');
  }

  const n = structure.naming;
  if (n) {
    out.push('## 命名');
    if (n.bannedStems.length) out.push(`- 禁用文件名：${n.bannedStems.join('、')}${n.hints.bannedStem ? `。${n.hints.bannedStem}` : ''}`);
    if (n.bannedSuffixes.length) out.push(`- 禁用后缀（分隔符 ${n.suffixSeparators.join(' ')}）：${n.bannedSuffixes.join('、')}${n.hints.bannedSuffix ? `。${n.hints.bannedSuffix}` : ''}`);
    out.push('');
  }
  if (structure.limits.length) {
    out.push('## 体量上限');
    for (const l of structure.limits) {
      const extra = [l.why, l.advice].filter(Boolean).join('；');
      out.push(`- ${l.title ?? l.kind}：${l.warnAt ? `${l.warnAt} 提醒，` : ''}${l.limit} 为上限${extra ? `。${extra}` : ''}`);
    }
    out.push('');
  }
  if (structure.protected.length) {
    out.push('## 受保护路径（改动需人确认）');
    out.push(...structure.protected.map((p) => `- ${p.src}`), '');
  }
  return out.join('\n');
}
