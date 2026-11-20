// 路径模式 → 正则。语法见 docs/hubagents/SPEC.md「路径模式」。
//
// 一段由字面量和占位符拼接而成：{kebab}.test.ts、{n4}-{kebab}.sql、{any}.{ext:md|yaml}。
// 占位符都只在「一段」之内生效，永远不跨 `/`。

const KEBAB = '[a-z0-9]+(?:-[a-z0-9]+)*';
// 不同生态的命名习惯：Go / Python 用 snake_case，React/Vue 组件用 PascalCase，Next.js 动态路由参数常用 camelCase。
const NAMED = {
  kebab: KEBAB,
  snake: '[a-z0-9]+(?:_[a-z0-9]+)*',
  pascal: '[A-Z][A-Za-z0-9]*',
  camel: '[a-z][A-Za-z0-9]*',
  any: '[^/]+',
  // 任何语言的文字、数字，加 _ . -；排除空格和其他符号。中文项目里「01-开发规范.md」很常见。
  name: '[\\p{L}\\p{N}_.-]+',
};

const escape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** 编译一段（不含 `/`）。 */
export function compileSegment(segment) {
  let out = '';
  let i = 0;
  while (i < segment.length) {
    const open = segment.indexOf('{', i);
    if (open < 0) {
      out += escape(segment.slice(i));
      break;
    }
    out += escape(segment.slice(i, open));
    const close = segment.indexOf('}', open);
    if (close < 0) throw new Error(`模式里的 { 没有闭合：${segment}`);
    out += placeholder(segment.slice(open + 1, close), segment);
    i = close + 1;
  }
  return out;
}

function placeholder(body, segment) {
  if (NAMED[body]) return NAMED[body];
  if (body === 'n2') return '\\d{2}';
  if (body === 'n4') return '\\d{4}';
  if (body === 'n') return '\\d+';
  if (body.startsWith('ext:')) return `(?:${body.slice(4).split('|').map(escape).join('|')})`;
  // 花括号里只有一个名字、又不是已知占位符 —— 多半是拼错（{kebap}）。当字面值处理会让规则静默变成
  // 「只认一个叫 kebap 的目录」，所以报错；字面值直接写，不需要花括号。
  if (!body.includes('|')) throw new Error(`不认识的占位符 {${body}}（在 ${segment} 里）；字面值不需要花括号`);
  // {a|b|c}，可混 {kebab|a}
  const alts = body.split('|').map((alt) => {
    if (NAMED[alt]) return NAMED[alt];
    if (/^[\w.-]+$/.test(alt)) return escape(alt);
    throw new Error(`不认识的占位符 {${body}}（在 ${segment} 里）`);
  });
  return `(?:${alts.join('|')})`;
}

/**
 * 一段模式 → 整段匹配的正则。也接受列表：命中任意一项即可。
 * 列表用于「几种复合形态任选其一」，例如 Next.js 路由目录名：
 *   ["{kebab}", "[{camel}]", "[...{camel}]", "({kebab})"]
 * （{a|b} 只能列简单名字，放不下 [{camel}] 这种复合形态。）
 */
export function segmentRegex(segment) {
  if (Array.isArray(segment)) return new RegExp(`^(?:${segment.map((x) => compileSegment(String(x))).join('|')})$`, 'u');
  return new RegExp(`^${compileSegment(segment)}$`, 'u');
}

/** 目录模式（`a/{kebab}/b/`，可为空串 = 仓库根）→ 每段一个正则。 */
export function compileDir(pattern) {
  // 列表形式只用于单段（["{kebab}/", "[{camel}]/"]）。
  if (Array.isArray(pattern)) return [segmentRegex(pattern.map((p) => String(p).replace(/\/+$/, '')))];
  const trimmed = pattern.replace(/\/+$/, '');
  if (trimmed === '') return [];
  return trimmed.split('/').map(segmentRegex);
}

/** 字面前缀长度：第一个占位符之前的字符数。槽位选择的第一优先级。 */
export function literalPrefixLength(pattern) {
  const i = pattern.indexOf('{');
  return (i < 0 ? pattern.replace(/\/+$/, '') : pattern.slice(0, i)).length;
}

/**
 * glob（用于 appliesTo / protected / ignore 这类「范围」）。
 * `**` 任意多层；`*` 段内任意；末尾 `/` 表示目录前缀。也接受上面的占位符。
 */
export function globRegex(glob) {
  if (glob.endsWith('/')) glob += '**';
  const parts = glob.split('/').map((seg) => {
    if (seg === '**') return '(?:.*)';
    const withStar = seg.split('*').map(compileSegment).join('[^/]*');
    return withStar;
  });
  let re = parts.join('/');
  re = re.replace(/\/\(\?:\.\*\)/g, '(?:/.*)?').replace(/^\(\?:\.\*\)\//, '(?:.*/)?');
  return new RegExp(`^${re}$`, 'u');
}
