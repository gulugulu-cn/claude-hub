// 目录说明：nodes 里的个别覆盖优先，否则按槽位 nodeDoc（`文件#章节`）从目录自己的文件里取原文。
// 只取不改、只取不编：取不到就是没有，不拿通用文案填空。
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

export function readSection(text, heading) {
  const lines = text.split('\n');
  let start = -1;
  let level = 0;
  for (let i = 0; i < lines.length; i++) {
    const m = /^(#{1,6})\s+(.*?)\s*$/.exec(lines[i]);
    if (!m) continue;
    if (start < 0 && m[2] === heading) {
      start = i + 1;
      level = m[1].length;
    } else if (start >= 0 && m[1].length <= level) {
      return lines.slice(start, i).join('\n').trim();
    }
  }
  return start < 0 ? null : lines.slice(start).join('\n').trim();
}

/** @returns {null | { title: string, doc: string, source: string }} */
export function readNodeDoc(root, dir, slot, structure) {
  const override = structure.nodes.find((n) => n.path === dir);
  const ref = override?.docFrom ?? (slot.nodeDoc ? `${dir}/${slot.nodeDoc}` : null);
  let doc = override?.doc ?? null;
  let source = override?.doc ? '.hubagents/structure.yaml' : null;
  if (!doc && ref) {
    const [file, heading] = ref.split('#');
    try {
      const text = readFileSync(join(root, file), 'utf8');
      doc = heading ? readSection(text, heading) : text.trim();
      source = ref;
    } catch {
      doc = null;
    }
  }
  if (!doc && !override?.title) return null;
  const title = override?.title ?? doc.split('\n').find((l) => l.trim())?.replace(/^[-*]\s*/, '').trim() ?? '';
  return { title, doc: doc ?? '', source };
}
