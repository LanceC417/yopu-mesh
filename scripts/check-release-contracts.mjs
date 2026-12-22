// 在 Release 构建后同时检查源码保留规则和 ArkGuard 实际输出。
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = path => readFileSync(resolve(root, path), 'utf8');
const fields = new Set();
const napi = read('entry/src/main/cpp/types/libymeshcore/index.d.ts');
for (const match of napi.matchAll(/^export const (\w+):/gm)) fields.add(match[1]);
if (!fields.size) throw new Error('未找到 NAPI 导出声明');

const interfaces = [
  ['NativeCore', ['CoreStatus', 'CoreNode', 'ConnectTiming']],
  ['MeshTypes', ['MeshDevice']],
  ['TailscaleApi', ['TokenResponse', 'DeviceResponse']]
];
for (const [file, names] of interfaces) {
  const source = read('entry/src/main/ets/engine/' + file + '.ets');
  for (const name of names) {
    const block = source.match(new RegExp('interface\\s+' + name + '\\s*\\{([^}]+)\\}'));
    if (!block) throw new Error('未找到接口 ' + name);
    for (const match of block[1].matchAll(/^\s*(\w+)\??\s*:/gm)) fields.add(match[1]);
  }
}
const rules = read('entry/obfuscation-rules.txt').replace(/#.*/g, '').trim().split(/\s+/);
let keep = false;
const reserved = new Set();
for (const word of rules) {
  if (word.startsWith('-')) keep = word === '-keep-property-name';
  else if (keep) reserved.add(word);
}
const cacheFile = process.argv[2] || resolve(root,
  'entry/build/default/outputs/default/symbol/release/entry-nameCache.json');
const { PropertyCache } = JSON.parse(readFileSync(cacheFile, 'utf8'));
if (!PropertyCache || !Object.keys(PropertyCache).length) throw new Error('缺少 Release 属性混淆映射');
const errors = [];
for (const field of fields) {
  if (!reserved.has(field)) errors.push('缺少属性保留规则 ' + field);
  if (Object.hasOwn(PropertyCache, field) && PropertyCache[field] !== field) {
    errors.push('跨边界名称被改写 ' + field + ' -> ' + PropertyCache[field]);
  }
}
if (errors.length) throw new Error(errors.join('\n'));
console.log('Release 跨边界名称检查通过，共 ' + fields.size + ' 项');
