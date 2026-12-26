/** collectSession 不携带 SameSite=Strict 的 Cookie。 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { makeChrome } from './fake-chrome.mjs';
import { collectSession } from '../lib/cookies.js';

function useCookies(cookies) {
  globalThis.chrome = makeChrome({ cookies });
}

test('采集 Cookie 时跳过 SameSite=Strict，保留 lax/no_restriction/缺失', async () => {
  useCookies([
    { name: 'a', value: '1', sameSite: 'strict' },
    { name: 'b', value: '2', sameSite: 'lax' },
    { name: 'c', value: '3', sameSite: 'no_restriction' },
    { name: 'd', value: '4' },
  ]);
  const session = await collectSession('https://x.test/f');
  assert.equal(session.cookie, 'b=2; c=3; d=4');
  assert.ok(!session.cookie.includes('a=1'), '不应包含 Strict Cookie');
});

test('全是 Strict 时 Cookie 为空串', async () => {
  useCookies([
    { name: 's1', value: 'x', sameSite: 'strict' },
    { name: 's2', value: 'y', sameSite: 'STRICT' },
  ]);
  const session = await collectSession('https://x.test/f');
  assert.equal(session.cookie, '');
});
