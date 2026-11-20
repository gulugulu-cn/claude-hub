// 一个路径归哪个槽位、能不能放。
//
// 槽位选择（SPEC 规范条文）：在所有「目录段能匹配路径前缀」的槽位里，
//   1. 段数多者胜；2. 段数相同，字面段（不含占位符的段）多者胜。
// 只按选中的那个槽位判，**不回落**到更宽的槽位。
//   例：apps/api/src/kernel/identity/index.ts 同时匹配 apps/api/src/（3 段）与
//   apps/api/src/kernel/{kebab}/（5 段），后者胜；apps/api/src/foo.ts 只匹配前者，被它拒绝后
//   不会再落到更宽的 apps/{kebab}/ 去放行。

function prefixMatch(slot, dirParts) {
  if (slot.segments.length > dirParts.length) return false;
  return slot.segments.every((re, i) => re.test(dirParts[i]));
}

export function selectSlot(structure, rel) {
  const dirParts = rel.split('/').slice(0, -1);
  let best = null;
  for (const slot of structure.slots) {
    if (!prefixMatch(slot, dirParts)) continue;
    if (
      !best ||
      slot.segments.length > best.segments.length ||
      (slot.segments.length === best.segments.length && slot.literalSegments > best.literalSegments)
    ) {
      best = slot;
    }
  }
  return best;
}

/** 一条子目录规则能否接住 rest（槽位之下的目录段）里的文件名 file。 */
function dirRuleAccepts(rule, rest, file) {
  if (rule.any) {
    const ok = rest.every((d) => rule.subdirRe.test(d));
    return ok ? (rule.fileRes.some((f) => f.re.test(file)) ? 'ok' : 'file') : 'subdir';
  }
  if (rest.length < rule.segments.length) return null;
  if (!rule.segments.every((re, i) => re.test(rest[i]))) return null;
  const deeper = rest.slice(rule.segments.length);
  if (deeper.length > rule.depth) return 'depth';
  if (!deeper.every((d) => rule.subdirRe.test(d))) return 'subdir';
  return rule.fileRes.some((f) => f.re.test(file)) ? 'ok' : 'file';
}

/**
 * 判一个仓库相对路径（只判位置，命名和杂物另判）。
 * @returns {{ ok: true, slot } | { ok: false, slot, rule, why }}
 */
export function classify(structure, rel) {
  const parts = rel.split('/');
  const file = parts[parts.length - 1];
  const slot = selectSlot(structure, rel);
  if (!slot) return { ok: false, slot: null, rule: 'HA-LAYOUT', kind: 'slot', why: '这个位置不属于任何槽位' };
  const name = slot.title ?? slot.id;
  const rest = parts.slice(slot.segments.length, -1);
  if (rest.length === 0) {
    if (slot.fileRes.some((f) => f.re.test(file))) return { ok: true, slot };
    // 「本目录任意深度」（dirs 里 pattern 为 "" 或 "**"）包括本目录这一层本身。
    if (slot.dirRules.some((r) => r.any && r.fileRes.some((f) => f.re.test(file)))) return { ok: true, slot };
    return { ok: false, slot, rule: 'HA-LAYOUT', kind: 'file', why: `「${name}」这一层不允许 ${file}` };
  }
  // 多条子目录规则同时匹配时取并集：任何一条接住就算允许。
  const results = slot.dirRules.map((r) => ({ r, v: dirRuleAccepts(r, rest, file) })).filter((x) => x.v);
  if (results.some((x) => x.v === 'ok')) return { ok: true, slot };
  if (!results.length) {
    return { ok: false, slot, rule: 'HA-LAYOUT', kind: 'dir', why: `「${name}」下不允许子目录 ${rest[0]}/` };
  }
  const { r, v } = results[0];
  const why =
    v === 'depth'
      ? `${r.src} 下最多再分 ${r.depth} 层`
      : v === 'subdir'
        ? `${rest.join('/')}/ 里有目录名不符合 ${r.subdirSrc}`
        : `${rest.join('/')}/ 里不允许 ${file}`;
  return { ok: false, slot, rule: 'HA-LAYOUT', kind: v, why };
}

/**
 * 一个目录本身该不该存在（不管里面放了什么文件）。
 *   - 它是某个槽位模式的前缀（apps/、apps/api/src/kernel/）→ 中间层，存在合理；
 *   - 或者某个槽位 / 子目录规则接得住它 → 合理；
 *   - 否则是「未登记目录」：这个位置在声明里根本没有。
 */
export function dirAllowed(structure, dir) {
  if (dir === '' || dir === '.hubagents') return true; // 检查器自己的声明目录，位置由格式规定
  const parts = dir.split('/');
  for (const slot of structure.slots) {
    if (parts.length <= slot.segments.length && parts.every((p, i) => slot.segments[i].test(p))) return true;
  }
  const probe = classify(structure, `${dir}/\u0000probe`);
  if (probe.ok || probe.kind === 'file') return true;
  // 多段子目录规则（unit/{kebab}/）的中间层：tests/unit 本身也是合理的。
  const slot = probe.slot;
  if (!slot) return false;
  const rest = parts.slice(slot.segments.length);
  return slot.dirRules.some(
    (r) => !r.any && rest.length < r.segments.length && rest.every((p, i) => r.segments[i].test(p)),
  );
}

/** 一个路径所在的槽位实例目录（槽位模式匹配到的那几段）。 */
export function instanceDir(slot, rel) {
  return rel.split('/').slice(0, slot.segments.length).join('/');
}

/** 拦截提示：全部取自项目声明，检查器不代写。 */
export function hintFor(slot) {
  if (!slot) return null;
  return { hint: slot.hint ?? null, create: slot.create ?? null, source: slot.source ?? null };
}
