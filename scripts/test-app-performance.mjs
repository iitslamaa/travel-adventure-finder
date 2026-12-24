// Deterministic performance regressions: test the actual shipped cache/provider modules.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createRequire } from 'node:module';

const temp = mkdtempSync(join(tmpdir(), 'travel-perf-test-'));
const require = createRequire(import.meta.url);
try {
  execFileSync(resolve('apps/web/node_modules/.bin/tsc'), [
    '--target', 'ES2022', '--module', 'commonjs', '--lib', 'ES2022,DOM',
    '--skipLibCheck', '--outDir', temp, 'apps/mobile/utils/requestCache.ts',
    'apps/web/lib/providers/worldbank.ts',
  ], { stdio: 'inherit' });
  const { createRequestCache } = require(join(temp, 'mobile/utils/requestCache.js'));
  let time = 0;
  let calls = 0;
  const cache = createRequestCache(async key => { calls++; return key + ':' + calls; }, 60, () => time);
  const results = await Promise.all(Array.from({ length: 20 }, () => cache.get('user-a')));
  assert.deepEqual(new Set(results), new Set(['user-a:1']));
  assert.equal(calls, 1);
  assert.equal(await cache.get('user-a'), 'user-a:1');
  assert.equal(await cache.get('user-b'), 'user-b:2');
  time = 61;
  assert.equal(cache.peek('user-a'), 'user-a:1');
  assert.equal(await cache.get('user-a'), 'user-a:3');
  let retries = 0;
  const failing = createRequestCache(async () => {
    if (++retries === 1) throw Error('offline');
    return 'recovered';
  }, 60);
  await assert.rejects(failing.get('a'));
  assert.equal(await failing.get('a'), 'recovered');
  assert.equal(retries, 2);
  console.log('PASS: 20 concurrent reads → 1 load; TTL, separate accounts, retry.');

  let requests = 0;
  globalThis.fetch = async url => {
    requests++;
    assert.match(url, /country\/all\/indicator/);
    assert.match(url, /mrnev=1/);
    const point = (id, date, value) => ({ country: { id }, date, value });
    return { ok: true, json: async () => [{ pages: 1 }, [
      point('NZ', '2022', 40000), point('NZ', '2025', 45000),
      point('US', '2025', 80000), point('GB', '2025', null),
    ]] };
  };
  const { gdpPerCapitaMap } = require(join(temp, 'web/lib/providers/worldbank.js'));
  const economies = ['NZ', 'US', 'GB', ...Array.from({ length: 200 }, (_, n) =>
    String.fromCharCode(65 + Math.floor(n / 26), 65 + n % 26))];
  const maps = await Promise.all(Array.from({ length: 20 }, () => gdpPerCapitaMap(economies)));
  assert.equal(requests, 1);
  for (const map of maps) assert.deepEqual(map, { NZ: 45000, US: 80000 });
  await gdpPerCapitaMap(economies);
  assert.equal(requests, 1);
  console.log('PASS: 200+ country batch, 20 callers → 1 public provider fetch; newest values, missing data, warm cache.');
} finally {
  rmSync(temp, { recursive: true, force: true });
}
