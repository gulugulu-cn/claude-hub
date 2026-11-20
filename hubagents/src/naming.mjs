// 命名检查：禁用名（杂物筐名）与禁用后缀（版本/副本后缀）。规则全部来自 naming 声明。
import { segmentRegex } from './pattern.mjs';

function extOf(file) {
  const i = file.lastIndexOf('.');
  return i > 0 ? file.slice(i + 1) : '';
}

/** @returns {null | { kind: 'stem'|'suffix', why: string, hint: string|null }} */
export function checkNaming(naming, rel) {
  if (!naming) return null;
  if (!naming.appliesRes.some((re) => re.test(rel))) return null;
  const file = rel.split('/').pop();
  const ext = extOf(file);
  if (naming.codeExtensions.length && !naming.codeExtensions.includes(ext)) return null;

  let stem = ext ? file.slice(0, -(ext.length + 1)) : file;
  for (const strip of naming.stripBeforeCheck) {
    if (stem.endsWith(strip)) stem = stem.slice(0, -strip.length);
  }

  if (naming.bannedStems.includes(stem)) {
    return { kind: 'stem', why: `文件名 ${file} 用了禁用名「${stem}」`, hint: naming.hints.bannedStem ?? null };
  }
  for (const suffix of naming.bannedSuffixes) {
    const re = segmentRegex(String(suffix).replace(/\{n\}/g, '{n}'));
    for (const sep of naming.suffixSeparators) {
      const i = stem.lastIndexOf(sep);
      if (i <= 0) continue;
      if (re.test(stem.slice(i + sep.length))) {
        return {
          kind: 'suffix',
          why: `文件名 ${file} 带禁用后缀「${sep}${stem.slice(i + sep.length)}」`,
          hint: naming.hints.bannedSuffix ?? null,
        };
      }
    }
  }
  return null;
}
