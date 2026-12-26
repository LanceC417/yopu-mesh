import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
const ets = new URL('../entry/src/main/ets/', import.meta.url);
const read = p => readFileSync(new URL(p, ets), 'utf8');

async function harness(initial = 0, fail = false, readFail = false) {
  let value = initial, persisted = initial, writes = 0;
  const code = read('common/FirstLaunchPrivacy.ets').replace(/^import .*;$/gm, '');
  const source = `
let value = ${initial}, persisted = ${initial}, writes = 0;
const store = { getSync() { if (${readFail}) throw Error('read'); return value; },
 async put(k,v) { value=v; writes++; },
 async flush() { if (${fail}) throw Error('flush'); persisted=value; } };
const preferences = { getPreferencesSync() { return store; }, async getPreferences() { return store; },
 removePreferencesFromCacheSync() { value=persisted; } };
${stripTypeScriptTypes(code, { mode: 'strip' })}
export const inspect = () => ({ value, persisted, writes });
`;
  return import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
}

test('fresh install and stale version remain gated; reading failure is fail-closed', async () => {
  for (const n of [0, 2]) assert.equal((await harness(n)).hasAcceptedPrivacy({}), false);
  assert.equal((await harness(1, false, true)).hasAcceptedPrivacy({}), false);
});
test('explicit accept persists current version; re-open is authorized', async () => {
  const h = await harness();
  assert.equal(h.hasAcceptedPrivacy({}), false);
  await h.acceptPrivacy({});
  assert.deepEqual(h.inspect(), { value: 1, persisted: 1, writes: 1 });
  assert.equal(h.hasAcceptedPrivacy({}), true);
});
test('flush rejection leaves the gate closed and can retry', async () => {
  const h = await harness(0, true);
  await assert.rejects(h.acceptPrivacy({}));
  assert.equal(h.hasAcceptedPrivacy({}), false);
  assert.equal(h.inspect().persisted, 0);
});
test('entry chooses consent before mounting Index; complete policy is reused and decline has no route', () => {
  const a = read('entryability/EntryAbility.ets'), v = read('components/PrivacyPolicyView.ets');
  assert.match(a, /loadContent\((?:this\.privacyAccepted|hasAcceptedPrivacy\(this\.context\)) \? 'pages\/Index' : 'pages\/PrivacyConsent'/);
  assert.match(read('pages/PrivacyConsent.ets'), /PrivacyPolicyView\(\{ consent: true \}\)/);
  assert.match(read('pages/PrivacyPolicy.ets'), /PrivacyPolicyView\(\{ consent: false \}\)/);
  assert.ok(v.indexOf('await acceptPrivacy(context)') < v.indexOf('if (!hasAcceptedPrivacy(context))'));
  assert.ok(v.indexOf('if (!hasAcceptedPrivacy(context))') < v.indexOf('await router.replaceUrl'));
  assert.match(v, /this\.declined = true; this\.failed = false/);
  assert.equal((v.match(/router\.replaceUrl\(/g)||[]).length, 1);
  assert.match(v, /app.string.privacy_policy_body/);
});

test('mesh native probing and foreground/background lifecycle wait for consent', () => {
  const a = read('entryability/EntryAbility.ets');
  assert.match(a,/if \(this\.privacyAccepted\) this\.preparePrivacyBusiness\(\)/);
  assert.match(a,/if \(this\.privacyAccepted\) MeshStore\.getInstance\(\)\.onAppForeground/);
  assert.match(a,/if \(this\.privacyAccepted\) MeshStore\.getInstance\(\)\.onAppBackground/);
});
