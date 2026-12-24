import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { resolve, join } from 'node:path';

const work = mkdtempSync(join(tmpdir(), 'travel-catalog-provider-'));
try {
  execFileSync(resolve('apps/web/node_modules/.bin/tsc'), [
    '--target', 'ES2022', '--module', 'commonjs', '--lib', 'ES2022,DOM', '--skipLibCheck',
    '--outDir', work, 'apps/web/lib/optionalProvider.ts',
  ], { stdio: 'inherit' });
  const { optionalProvider } = createRequire(import.meta.url)(join(work, 'optionalProvider.js'));
  assert.equal(await optionalProvider('working', Promise.resolve(42), 0, 100), 42);
  assert.equal(await optionalProvider('failed', Promise.reject(Error('offline')), 0, 100), 0);
  const start = Date.now();
  assert.equal(await optionalProvider('slow', new Promise(() => {}), 0, 25), 0);
  assert.ok(Date.now() - start < 1000);
  const results = await Promise.all([
    optionalProvider('visa', Promise.reject(Error('unavailable')), new Map(), 100),
    optionalProvider('costs', Promise.resolve({ NZ: 184 }), {}, 100),
  ]);
  assert.equal(results[0].size, 0);
  assert.equal(results[1].NZ, 184);
  console.log('PASS: independent optional providers resolve, reject or time out without discarding available country facts.');
} finally {
  rmSync(work, { recursive: true, force: true });
}
