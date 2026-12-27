/** SW 联调测试：加载真实的 background.js，用假 chrome.* 触发事件、真实 HTTP 桩充当客户端，断言实际发出的请求。 */

import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { makeChrome } from './fake-chrome.mjs';
import { pendingDownloads, setDownloadAction } from '../lib/settings.js';
import { postDownload } from '../lib/api.js';
import { __resetForceAttachmentCache } from '../lib/dnr.js';
import { FORCE_ATTACHMENT_EXTENSIONS, FORCE_ATTACHMENT_RULE_IDS } from '../lib/force-attachment.js';

/** 起一个假客户端：记录请求，按配置返回状态码。 */
async function startStub(opts = {}) {
  const requests = [];
  let settingsCalls = 0;
  let mode = opts.mode || 'ok';
  let intercept = opts.intercept !== false;   // 客户端侧的"是否接管"，可被 POST /api/settings 改写
  let patchCalls = 0;
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      const entry = { method: req.method, url: req.url, headers: req.headers, body };
      requests.push(entry);

      // 假「文件主机」：默认兑现 Range（206），rangeSupport=false 时返回 200 整份
      if (req.url.startsWith('/file/')) {
        if (req.headers.range && opts.rangeSupport !== false) {
          res.writeHead(206, {
            'Content-Type': 'application/octet-stream',
            'Content-Range': 'bytes 0-1/4',
            'Content-Length': '2',
          });
          return res.end('ab');
        }
        res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': '4' });
        return res.end('abcd');
      }

      const send = (code, obj) => {
        res.writeHead(code, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(obj));
      };

      const acceptedKeys = new Set();
      if (opts.stubSecret) acceptedKeys.add(opts.stubSecret);
      if (opts.pairToken) acceptedKeys.add(opts.pairToken);
      const enforceKey = !!(opts.pairToken || opts.requireKey);
      const keyOK = () => {
        if (mode === 'unauthorized') return false;
        if (!enforceKey) return true;
        return acceptedKeys.has(req.headers['x-kokona-secret'] || '');
      };

      if (req.url === '/api/ping') {
        return send(200, { ok: true, app: opts.badApp ? 'OtherApp' : 'KokonaDownloader', version: '9.9.9' });
      }
      if (req.url === '/api/pair') {
        if (req.method !== 'POST') return send(405, { ok: false });
        if (opts.pairError === 403) return send(403, { ok: false });
        if (opts.pairError === 429) return send(429, { ok: false });
        if (!opts.pairToken) return send(404, { ok: false });
        // pairExtra 可覆盖配对响应字段，用来模拟冒名服务端返回恶意 host/port
        return send(200, Object.assign({
          ok: true, app: opts.badApp ? 'OtherApp' : 'KokonaDownloader', token: opts.pairToken, host: '127.0.0.1',
          port: server.address().port, version: '9.9.9',
        }, opts.pairExtra || {}));
      }
      if (req.url === '/api/stats') {
        const ok = keyOK();
        return send(ok ? 200 : 401, ok ? { ok: true } : { ok: false });
      }
      if (req.url === '/api/settings') {
        if (req.method === 'POST') {
          if (enforceKey && !keyOK()) return send(401, { ok: false });
          patchCalls += 1;
          if (opts.rejectPatch) return send(503, { ok: false });
          try { intercept = JSON.parse(body || '{}').interceptBrowserDownloads === true; } catch { }
          return send(200, { ok: true });
        }
        if (enforceKey && !keyOK()) return send(401, { ok: false });
        settingsCalls += 1;
        return send(200, { interceptBrowserDownloads: intercept });
      }
      if (req.url === '/api/download') {
        if (!keyOK()) return send(401, { ok: false });
        if (mode === 'busy') return send(423, { ok: false });
        if (mode === 'server-error') return send(500, { ok: false });
        if (opts.downloadDelayMs) {
          return setTimeout(() => send(200, { ok: true, gid: 'slow' }), opts.downloadDelayMs);
        }
        return send(opts.duplicate ? 409 : 200, { ok: true, gid: 'g-' + requests.length, duplicate: !!opts.duplicate });
      }
      send(404, { ok: false });
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = server.address().port;
  return {
    port,
    requests,
    setMode: (m) => { mode = m; },
    downloads: () => requests.filter((r) => r.url === '/api/download'),
    pairs: () => requests.filter((r) => r.url === '/api/pair'),
    stats: () => requests.filter((r) => r.url === '/api/stats'),
    settingsCalls: () => settingsCalls,
    patchCalls: () => patchCalls,
    currentIntercept: () => intercept,
    close: () => new Promise((r) => server.close(r)),
  };
}

let seq = 0;
/** 每个用例一份干净的 SW：新 chrome 对象 + 唯一 import URL 绕开 ESM 缓存。 */
async function bootWorker(chromeObj) {
  globalThis.chrome = chromeObj;
  seq += 1;
  return import('../sw/background.js?case=' + seq);
}

const wait = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(predicate, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await wait(20);
  }
  return false;
}

function makeDownloadItem(overrides = {}) {
  return Object.assign({
    id: 42,
    url: 'https://example.com/a.zip',
    state: 'in_progress',
    filename: '',
    referrer: 'https://example.com/page',
    startTime: new Date().toISOString(),
  }, overrides);
}

function fileUrl(stub, name) {
  return `http://127.0.0.1:${stub.port}/file/${name}`;
}

function bootChrome(stub, extra = {}) {
  return makeChrome(Object.assign({
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: 's3cret', autoCapture: true } },
    cookies: [{ name: 'sid', value: 'abc123' }, { name: 'uid', value: '1' }],
    hostAccess: true,
  }, extra));
}

test('自动接管：带上 Cookie/UA 转发，并取消浏览器下载', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    const url = fileUrl(stub, 'a.zip');
    chrome.downloads.onCreated.__fire(makeDownloadItem({ url }));

    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '没有发出 /api/download');

    const req = stub.downloads()[0];
    assert.equal(req.method, 'POST');
    assert.equal(req.headers['x-kokona-secret'], 's3cret');
    const payload = JSON.parse(req.body);
    assert.deepEqual(payload.urls, [url]);
    assert.equal(payload.referer, 'https://example.com/page');
    assert.equal('filename' in payload, false, '不该猜文件名');
    assert.deepEqual(payload.headers.filter((h) => h.startsWith('Cookie: ')), ['Cookie: sid=abc123; uid=1']);
    assert.equal(payload.headers.some((h) => h.startsWith('User-Agent: ')), true);

    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true, '没有取消浏览器下载');
    assert.equal(chrome.__callsOf('downloads.erase').length, 1);
    assert.equal(chrome.__callsOf('downloads.pause').length, 1, '接管前应先暂停浏览器下载');
    assert.equal((chrome.storage.session.data.pausedDownloads || {})['42'], undefined, '成功接管后应清除暂停记录');
  } finally {
    await stub.close();
  }
});

test('失败不取消浏览器下载：401 与离线都要保留原生下载', async () => {
  const stub = await startStub({ mode: 'unauthorized' });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ url: fileUrl(stub, '401.zip') }));
    await wait(500);
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '失败时绝不能取消浏览器下载');
    // 新流程在暂停前先校验密钥，校验失败直接放行浏览器下载
    assert.equal(chrome.__callsOf('downloads.pause').length, 0, '校验失败前不应暂停浏览器下载');
    assert.equal(chrome.__callsOf('downloads.resume').length, 0);
    assert.equal(chrome.__callsOf('notifications.create').length >= 1, true);
  } finally {
    await stub.close();
  }

  const chrome2 = bootChrome(stub); // stub 已关闭，端口不可达
  await bootWorker(chrome2);
  chrome2.downloads.onCreated.__fire(makeDownloadItem({ url: fileUrl(stub, 'offline.zip') }));
  await wait(500);
  assert.equal(chrome2.__callsOf('downloads.cancel').length, 0);
  assert.equal(chrome2.__callsOf('downloads.pause').length, 0, '离线时不应暂停浏览器下载');
  const notes = chrome2.__callsOf('notifications.create');
  assert.equal(notes.length >= 1, true);
  assert.match(notes[0].args[0].title, /未运行/);
});

test('并发重复项只转发一次', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    const item = makeDownloadItem({ id: 1, url: fileUrl(stub, 'dup.zip') });
    chrome.downloads.onCreated.__fire({ ...item });
    chrome.downloads.onCreated.__fire({ ...item, id: 2 });
    assert.equal(await waitFor(() => stub.downloads().length >= 1), true);
    await wait(200);
    assert.equal(stub.downloads().length, 1, '同一链接被转发了多次');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 2, '两个下载项都应被取消');
  } finally {
    await stub.close();
  }
});

test('SW 重启后同一链接再次下载仍交给客户端判定（不再静默取消）', async () => {
  const stub = await startStub();
  const chrome1 = bootChrome(stub);
  await bootWorker(chrome1);
  const keep = fileUrl(stub, 'keep.zip');
  chrome1.downloads.onCreated.__fire(makeDownloadItem({ id: 11, url: keep }));
  assert.equal(await waitFor(() => stub.downloads().length === 1), true);
  await wait(100);

  // 沿用同一份 storage.session 模拟 SW 重新拉起：再次下载同一 URL 应重新提交给客户端，而非静默取消
  const chrome2 = bootChrome(stub, { session: chrome1.storage.session.data });
  await bootWorker(chrome2);
  chrome2.downloads.onCreated.__fire(makeDownloadItem({ id: 12, url: keep }));
  assert.equal(await waitFor(() => stub.downloads().length === 2), true, '再次下载没有转发给客户端');
  assert.equal(await waitFor(() => chrome2.__callsOf('downloads.cancel').length === 1), true);
  await stub.close();
});

test('Service Worker 唤醒时恢复上次遗留的暂停下载', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub, {
    session: { pausedDownloads: { '77': Date.now() } },
    downloads: [{ id: 77, state: 'in_progress', paused: true }],
  });
  try {
    await bootWorker(chrome);
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.resume').some((c) => c.args[0] === 77)), true,
      '遗留暂停项没有被恢复');
    assert.equal((chrome.storage.session.data.pausedDownloads || {})['77'], undefined, '恢复后应清除暂停记录');
  } finally {
    await stub.close();
  }
});

test('历史回放不接管（已完成 / 早于会话起点）', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 21, state: 'complete' }));
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 23, startTime: '2020-01-01T00:00:00Z' }));
    await wait(400);
    assert.equal(stub.downloads().length, 0, '历史项不该被接管');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '历史项也不该被取消');
  } finally {
    await stub.close();
  }
});

test('关闭自动接管（客户端口径）后不拦截，但右键手动发送仍然可用', async () => {
  const stub = await startStub({ intercept: false });
  const chrome = bootChrome(stub, {
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: 's3cret', autoCapture: false } },
  });
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 31 }));
    await wait(300);
    assert.equal(stub.downloads().length, 0, '客户端关闭拦截时不该自动接管');

    const sent = await new Promise((resolve) => {
      chrome.runtime.onMessage.__fire(
        { type: 'manual-download', url: 'https://example.com/manual.zip', referrer: 'https://example.com/p' },
        {},
        resolve,
      );
    });
    assert.equal(sent.ok, true);
    assert.equal(stub.downloads().length, 1);
    const payload = JSON.parse(stub.downloads()[0].body);
    assert.deepEqual(payload.urls, ['https://example.com/manual.zip']);
  } finally {
    await stub.close();
  }
});

test('右键菜单创建三个入口（下载 / 不接管 / 页面级）', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'install' });
    await wait(150);
    const created = chrome.__callsOf('menus.create').map((c) => c.args[0]);
    assert.equal(created.length, 3);
    assert.deepEqual(created[0].contexts, ['link', 'image', 'audio', 'video']);
    assert.match(created[0].title, /海兔下载器/);
    assert.equal(created[1].id, 'kokona-browser');
    assert.match(created[1].title, /浏览器/);
    assert.deepEqual(created[1].contexts, ['link', 'image', 'audio', 'video']);
    assert.equal(created[2].contexts.includes('page'), true);
    assert.equal(chrome.__callsOf('tabs.create').length, 1);
  } finally {
    await stub.close();
  }
});

test('已带建议文件名的新下载仍要接管（filename 不能当回放证据）', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({
      id: 51,
      url: fileUrl(stub, 'named.zip'),
      filename: 'C:////Users////x////Downloads////named.zip',
    }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '带文件名的正常下载被误杀了');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

test('拦截开关以客户端为准：客户端关闭时不接管', async () => {
  const stub = await startStub({ intercept: false });
  const chrome = bootChrome(stub);           // 本地 autoCapture=true
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 61, url: 'https://example.com/c1.zip' }));
    await wait(600);
    assert.equal(stub.settingsCalls() >= 1, true, '应该向客户端查询过设置');
    assert.equal(stub.downloads().length, 0, '客户端说关闭，扩展仍接管了');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '不该取消浏览器下载');
  } finally {
    await stub.close();
  }
});

test('本地关闭但客户端开启：仍按客户端接管', async () => {
  const stub = await startStub({ intercept: true });
  const chrome = bootChrome(stub, {
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: 's3cret', autoCapture: false } },
  });
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 62, url: fileUrl(stub, 'c2.zip') }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '客户端说开启，却没有接管');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

test('设置查询有缓存：连续下载只查一次', async () => {
  const stub = await startStub({ intercept: true });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 63, url: fileUrl(stub, 'k1.zip') }));
    await waitFor(() => stub.downloads().length === 1);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 64, url: fileUrl(stub, 'k2.zip') }));
    await waitFor(() => stub.downloads().length === 2);
    assert.equal(stub.settingsCalls(), 1, `设置被查询了 ${stub.settingsCalls()} 次，缓存没生效`);
  } finally {
    await stub.close();
  }
});

test('客户端不可达：退回本地设置，且不取消浏览器下载', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  await bootWorker(chrome);
  await stub.close();   // 先关掉，制造离线

  chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 65, url: fileUrl(stub, 'off.zip') }));
  await wait(800);
  assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '离线时绝不能取消浏览器下载');
  const notes = chrome.__callsOf('notifications.create');
  assert.equal(notes.length >= 1, true);
});

test('暂停后客户端提交失败：恢复浏览器下载并清除暂停记录', async () => {
  const stub = await startStub({ mode: 'server-error' });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 45, url: fileUrl(stub, 'err.zip') }));
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.resume').some((c) => c.args[0] === 45)), true);
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0);
    assert.equal((chrome.storage.session.data.pausedDownloads || {})['45'], undefined);
  } finally {
    await stub.close();
  }
});

test('409 视为已存在：取消浏览器下载但不提示失败', async () => {
  const stub = await startStub({ duplicate: true });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 41, url: fileUrl(stub, 'dup409.zip') }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true);
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

/* ---------------- 不支持分段的链接 / 「不接管」菜单 ---------------- */

test('服务器忽略 Range（200）时不接管，保留浏览器下载并提示', async () => {
  const stub = await startStub({ rangeSupport: false });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 71, url: fileUrl(stub, 'norange.zip') }));
    await wait(500);
    assert.equal(stub.downloads().length, 0, '不支持分段的链接不该转发给客户端');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '必须保留浏览器自己的下载');
    assert.equal(chrome.__callsOf('downloads.resume').length, 1, '不支持分段时应恢复浏览器下载');
    const notes = chrome.__callsOf('notifications.create');
    assert.equal(notes.length >= 1, true);
    assert.match(notes[0].args[0].message, /不支持多线程/);
  } finally {
    await stub.close();
  }
});

test('Range 探测无法判断时照常接管（不误伤）', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    // 端口 1 没人监听：探测失败 → unknown → 维持接管
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 72, url: 'http://127.0.0.1:1/unknown.zip' }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '探测失败时不该放弃接管');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

test('右键「用浏览器下载（不接管）」：交给浏览器且不转发', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    const url = fileUrl(stub, 'browser.zip');
    chrome.contextMenus.onClicked.__fire({ menuItemId: 'kokona-browser', linkUrl: url }, { url: 'https://example.com/p' });

    assert.equal(await waitFor(() => chrome.__callsOf('downloads.download').length === 1), true, '没有调用浏览器下载');
    assert.equal(chrome.__callsOf('downloads.download')[0].args[0].url, url);

    // 浏览器随后才触发 onCreated：一次性放行，既不转发也不取消
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 81, url }));
    await wait(500);
    assert.equal(stub.downloads().length, 0, '「不接管」的链接被转发了');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '「不接管」的链接被取消了');
  } finally {
    await stub.close();
  }
});

test('「不接管」只放行一次：同链接的新下载仍会被接管', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    const url = fileUrl(stub, 'once.zip');
    chrome.contextMenus.onClicked.__fire({ menuItemId: 'kokona-browser', linkUrl: url }, { url: 'https://example.com/p' });
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.download').length === 1), true);

    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 82, url, byExtensionId: chrome.runtime.id }));
    await wait(400);
    assert.equal(stub.downloads().length, 0, '放行项被转发了');

    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 83, url }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '放行名单没有被消费掉');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

/* ---------------- 「本网站不接管」 ---------------- */

/** 向 SW 发一条消息并等响应（等价于 popup 的 chrome.runtime.sendMessage）。 */
function ask(chrome, msg) {
  return new Promise((resolve) => { chrome.runtime.onMessage.__fire(msg, {}, resolve); });
}

test('本网站不接管：referrer 命中整站（含子域）时不转发、不取消', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);

    const saved = await ask(chrome, { type: 'set-site-bypass', url: 'https://www.example.com/store', bypassed: true });
    assert.equal(saved.ok, true);
    assert.equal(saved.site, 'example.com');
    assert.equal(saved.bypassed, true);

    // 页面换成子域、文件在 CDN：referrer 命中就整站放行
    chrome.downloads.onCreated.__fire(makeDownloadItem({
      id: 91,
      url: fileUrl(stub, 'site.zip'),
      referrer: 'https://support.example.com/download',
    }));
    await wait(500);
    assert.equal(stub.downloads().length, 0, '整站放行的下载被转发了');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '整站放行的浏览器下载被取消了');

    chrome.downloads.onCreated.__fire(makeDownloadItem({
      id: 92,
      url: fileUrl(stub, 'site2.zip'),
      referrer: 'https://example.com/other',
    }));
    await wait(400);
    assert.equal(stub.downloads().length, 0);
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0);
  } finally {
    await stub.close();
  }
});

test('本网站不接管：恢复后立刻重新接管', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    await ask(chrome, { type: 'set-site-bypass', url: 'https://example.com/a', bypassed: true });
    const off = await ask(chrome, { type: 'get-site-state', url: 'https://example.com/b' });
    assert.equal(off.bypassed, true, '应该显示为已放行');

    const restored = await ask(chrome, { type: 'set-site-bypass', url: 'https://example.com/a', bypassed: false });
    assert.equal(restored.bypassed, false);

    chrome.downloads.onCreated.__fire(makeDownloadItem({
      id: 93,
      url: fileUrl(stub, 'restored.zip'),
      referrer: 'https://example.com/a',
    }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '恢复后没有重新接管');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

test('get-site-state 对无效页面返回空站点', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    const r = await ask(chrome, { type: 'get-site-state', url: 'chrome://extensions' });
    assert.equal(r.ok, true);
    assert.equal(r.site, '');
    assert.equal(r.bypassed, false);
    const bad = await ask(chrome, { type: 'set-site-bypass', url: 'chrome://extensions', bypassed: true });
    assert.equal(bad.ok, false);
    assert.equal(bad.code, 'no-site');
  } finally {
    await stub.close();
  }
});

/* ---------------- DNR 强制附件 ---------------- */

/** 强制附件开启的本地设置，其余用默认。 */
function bootChromeWithForce(stub, extra = {}) {
  return bootChrome(stub, Object.assign({
    local: {
      settings: {
        host: '127.0.0.1', port: stub.port, secret: 's3cret',
        autoCapture: true, forceAttachment: true,
      },
    },
  }, extra));
}

test('强制附件：开关打开 + 已授权 + 接管开着 → 下发一条 modifyHeaders 规则', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub({ intercept: true });
  const chrome = bootChromeWithForce(stub);
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'update' });

    const want = FORCE_ATTACHMENT_EXTENSIONS.length;
    assert.equal(await waitFor(() => chrome.__dnrRules().length === want, 2000), true,
      `规则没有下发（期望 ${want} 条，实际 ${chrome.__dnrRules().length}）`);

    const rule = chrome.__dnrRules().find((r) => r.condition.regexFilter.includes('\\.pdf'));
    assert.ok(rule, '缺少 pdf 规则');
    assert.equal(FORCE_ATTACHMENT_RULE_IDS.includes(rule.id), true);
    assert.equal(rule.action.type, 'modifyHeaders');
    assert.deepEqual(rule.action.responseHeaders, [
      { header: 'content-disposition', operation: 'set', value: 'attachment' },
    ]);
    assert.deepEqual(rule.condition.resourceTypes, ['main_frame']);
    assert.equal(new RegExp(rule.condition.regexFilter, 'i').test('https://a.com/x.pdf'), true);
    assert.equal(new RegExp(rule.condition.regexFilter, 'i').test('https://a.com/x.zip'), false);
  } finally {
    await stub.close();
  }
});

test('强制附件：没有站点权限时不下发（DNR 改响应头必须有 host 权限）', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub({ intercept: true });
  const chrome = bootChromeWithForce(stub, { hostAccess: false });
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'update' });
    await wait(300);
    assert.equal(chrome.__dnrRules().length, 0, '无权限时不该注册规则');
  } finally {
    await stub.close();
  }
});

test('强制附件：客户端关闭自动接管时不下发（避免只强制下载却不接管）', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub({ intercept: false });
  const chrome = bootChromeWithForce(stub);
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'update' });
    await wait(400);
    assert.equal(chrome.__dnrRules().length, 0, '接管关闭时强制下载只有副作用');
  } finally {
    await stub.close();
  }
});

test('强制附件：关掉开关后清掉已下发的规则', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub({ intercept: true });
  const chrome = bootChromeWithForce(stub);
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'update' });
    assert.equal(await waitFor(() => chrome.__dnrRules().length > 0), true);

    const saved = await new Promise((resolve) => {
      chrome.runtime.onMessage.__fire({ type: 'save-settings', patch: { forceAttachment: false } }, {}, resolve);
    });
    assert.equal(saved.ok, true);
    assert.equal(await waitFor(() => chrome.__dnrRules().length === 0, 2000), true, '规则没有被清除');
  } finally {
    await stub.close();
  }
});

/* ---------------- 一键开关接管 ---------------- */

async function sendToggle(chrome, enabled) {
  return new Promise((resolve) => {
    chrome.runtime.onMessage.__fire({ type: 'toggle-intercept', enabled }, {}, resolve);
  });
}

test('一键关闭接管（在线）：写客户端，之后下载不再被接管', async () => {
  const stub = await startStub({ intercept: true });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);

    const r = await sendToggle(chrome, false);
    assert.equal(r.ok, true);
    assert.equal(r.enabled, false);
    assert.equal(r.source, 'client', '在线时应以客户端为准');
    assert.equal(stub.patchCalls(), 1, '没有把开关写给客户端');
    assert.equal(stub.currentIntercept(), false, '客户端的 interceptBrowserDownloads 没被改成 false');

    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 91, url: fileUrl(stub, 'off.zip') }));
    await wait(500);
    assert.equal(stub.downloads().length, 0, '接管已关却仍被接管');
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0, '接管关时不该取消浏览器下载');
  } finally {
    await stub.close();
  }
});

test('一键开启接管（在线）：写客户端，之后下载被接管', async () => {
  const stub = await startStub({ intercept: false });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);

    const r = await sendToggle(chrome, true);
    assert.equal(r.ok, true);
    assert.equal(r.enabled, true);
    assert.equal(r.source, 'client');
    assert.equal(stub.currentIntercept(), true, '客户端的 interceptBrowserDownloads 没被改成 true');

    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 92, url: fileUrl(stub, 'on.zip') }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true, '接管已开却没有接管');
  } finally {
    await stub.close();
  }
});

test('离线开关跨浏览器重启保留，客户端写回成功后才移除', async () => {
  const chrome = bootChrome({ port: 1 });
  await bootWorker(chrome);
  const result = await sendToggle(chrome, false);
  assert.equal(result.source, 'local');
  assert.equal(chrome.storage.local.data.settings.autoCapture, false);
  assert.equal(chrome.storage.local.data.pendingIntercept, false);

  // 模拟浏览器重启，仅保留 storage.local。客户端上线后第一次拒绝写入。
  const opts = { intercept: true, rejectPatch: true };
  const stub = await startStub(opts);
  try {
    const local = structuredClone(chrome.storage.local.data);
    local.settings.port = stub.port;
    const restarted = bootChrome(stub, { local });
    await bootWorker(restarted);
    await Promise.all(restarted.runtime.onStartup.__fire());
    assert.equal(stub.currentIntercept(), true);
    assert.equal(restarted.storage.local.data.pendingIntercept, false);
    assert.equal(stub.patchCalls(), 1);

    opts.rejectPatch = false;
    const status = await ask(restarted, { type: 'get-status' });
    assert.equal(status.intercept.enabled, false);
    assert.equal(stub.currentIntercept(), false);
    assert.equal(restarted.storage.local.data.pendingIntercept, undefined);
    await ask(restarted, { type: 'get-status' });
    assert.equal(stub.patchCalls(), 2, '已经同步的选择不应反复覆盖客户端');
  } finally {
    await stub.close();
  }
});

/* ---------------- 自动配对 ---------------- */

const OFFICIAL_EXT_ID = 'oppjgcopibccjaoahhmbjogfknfbdoad';

test('首次自动配对：未配对扩展自动 POST /api/pair 获取专用令牌并保存', async () => {
  const stub = await startStub({ pairToken: 'auto-token-1' });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.ok, true);
    assert.equal(resp.status.online, true);
    assert.equal(resp.status.keyValid, true);
    assert.equal(resp.settings.secret, 'auto-token-1');

    assert.equal(stub.pairs().length, 1, '应该只发起一次配对');
    const pairReq = stub.pairs()[0];
    assert.equal(pairReq.method, 'POST');
    assert.equal(pairReq.headers['x-kokona-extension-id'], OFFICIAL_EXT_ID);
    const pairBody = JSON.parse(pairReq.body);
    assert.ok(pairBody.installId && pairBody.installId.length > 0, '配对请求缺少 installId');
    assert.equal(pairBody.extensionVersion, '2.6.2');

    const stored = (await chrome.storage.local.get('settings')).settings;
    assert.equal(stored.secret, 'auto-token-1');
    assert.equal(stored.port, stub.port);
    const savedInstall = (await chrome.storage.local.get('installId')).installId;
    assert.equal(savedInstall, pairBody.installId, 'installId 应持久化');

    const lastStats = stub.stats().at(-1);
    assert.equal(lastStats.headers['x-kokona-secret'], 'auto-token-1', '后续请求应使用新令牌');
  } finally {
    await stub.close();
  }
});

test('令牌失效（401）时自动重新配对并恢复连接', async () => {
  const stub = await startStub({ pairToken: 'fresh-token' });
  const chrome = bootChrome(stub);
  chrome.storage.local.data.settings.secret = 'stale-token';
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.status.online, true);
    assert.equal(resp.status.keyValid, true);
    assert.equal(resp.settings.secret, 'fresh-token');
    assert.equal(stub.pairs().length, 1);
    const lastStats = stub.stats().at(-1);
    assert.equal(lastStats.headers['x-kokona-secret'], 'fresh-token');
  } finally {
    await stub.close();
  }
});

test('旧版客户端不支持自动配对（404）时保留手动配对兜底', async () => {
  const stub = await startStub({ requireKey: true, stubSecret: 's3cret' });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.status.online, true);
    assert.equal(resp.status.keyValid, false);
    assert.equal(resp.settings.secret, '');
    assert.equal(stub.pairs().length, 1);
  } finally {
    await stub.close();
  }
});

test('下载时令牌失效：自动重新配对后重试转发成功', async () => {
  const stub = await startStub({ pairToken: 'fresh-token' });
  const chrome = bootChrome(stub);
  chrome.storage.local.data.settings.secret = 'stale-token';
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 77, url: fileUrl(stub, 'repair.zip') }));
    assert.equal(await waitFor(() => stub.downloads().some((r) => r.headers['x-kokona-secret'] === 'fresh-token')), true,
      '没有用新令牌重试转发');
    assert.equal(stub.pairs().length, 1, '应自动重新配对一次');
    assert.equal((await chrome.storage.local.get('settings')).settings.secret, 'fresh-token');
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1), true);
  } finally {
    await stub.close();
  }
});

test('配对响应里的 host/port 一律不采纳：仍用扩展自己的回环地址', async () => {
  const stub = await startStub({
    pairToken: 'auto-token-2',
    pairExtra: { host: 'evil.example.com', port: 16899 },
  });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.ok, true);

    const stored = (await chrome.storage.local.get('settings')).settings;
    assert.equal(stored.secret, 'auto-token-2');
    assert.equal(stored.host, '127.0.0.1', '采纳了配对响应里的 host');
    assert.equal(stored.port, stub.port, '采纳了配对响应里的 port');

    // 再拉一次状态：后续 /api/stats 应继续发往原 base
    const statsBefore = stub.stats().length;
    const again = await ask(chrome, { type: 'get-status' });
    assert.equal(again.ok, true);
    assert.equal(stub.stats().length > statsBefore, true, '后续 /api/stats 没有发往原 base');
    assert.equal(stub.stats().at(-1).headers['x-kokona-secret'], 'auto-token-2');
  } finally {
    await stub.close();
  }
});

test('配对响应缺少 ok 时不保存令牌（退回手动配对兜底）', async () => {
  // ok: undefined 会被 JSON.stringify 省略，等价于服务端只回了 token
  const stub = await startStub({ pairToken: 'no-ok-token', pairExtra: { ok: undefined } });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.ok, true);
    assert.equal(resp.status.online, true);
    assert.equal(resp.status.keyValid, false, '没有令牌却报告连接可用');

    const stored = (await chrome.storage.local.get('settings')).settings;
    assert.equal(stored.secret, '', '缺少 ok 的配对响应也把令牌存下来了');
    assert.equal(stub.pairs().length, 1, '应该只尝试过一次配对');
  } finally {
    await stub.close();
  }
});

test('ping/pair 响应缺少客户端标识时拒绝连接与保存令牌', async () => {
  const stub = await startStub({ pairToken: 'fake-token', badApp: true });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '127.0.0.1', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.ok, true);
    assert.equal(resp.status.online, false, '没有 app 标识的服务端不应被当作在线客户端');
    assert.equal((await chrome.storage.local.get('settings')).settings.secret, '', '不应保存冒名服务端的令牌');
  } finally {
    await stub.close();
  }
});

test('非回环地址不做自动配对：不发配对请求', async () => {
  const stub = await startStub({ pairToken: 'auto-token-3' });
  const chrome = makeChrome({
    extensionId: OFFICIAL_EXT_ID,
    local: { settings: { host: '192.168.1.10', port: stub.port, secret: '', autoCapture: true } },
    cookies: [],
    hostAccess: true,
  });
  // 目标地址不可达，只看"是否尝试过发配对请求"：统计 fetch 的目标
  const realFetch = globalThis.fetch;
  const fetched = [];
  globalThis.fetch = (url, opts) => { fetched.push(String(url)); return realFetch(url, opts); };
  try {
    await bootWorker(chrome);
    const resp = await ask(chrome, { type: 'get-status' });
    assert.equal(resp.ok, true);
    assert.equal(stub.pairs().length, 0, '对非回环地址发起了自动配对');

    const paired = await ask(chrome, { type: 'auto-pair' });
    assert.equal(paired.ok, false, '非回环地址不该自动配对成功');
    assert.equal(fetched.filter((u) => u.includes('/api/pair')).length, 0, '仍然尝试了 /api/pair');
    assert.equal((await chrome.storage.local.get('settings')).settings.secret, '');
  } finally {
    globalThis.fetch = realFetch;
    await stub.close();
  }
});

test('强制附件：用户授权站点后自动补下规则', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub({ intercept: true });
  const chrome = bootChromeWithForce(stub, { hostAccess: false });
  try {
    await bootWorker(chrome);
    chrome.runtime.onInstalled.__fire({ reason: 'update' });
    await wait(200);
    assert.equal(chrome.__dnrRules().length, 0);

    chrome.permissions.contains = async () => true;
    chrome.permissions.onAdded.__fire({ origins: ['https://*/*'] });
    assert.equal(await waitFor(() => chrome.__dnrRules().length > 0, 2000), true, '授权后没有补下规则');
  } finally {
    await stub.close();
  }
});

test('文件名预解析超过 5 秒仍能接管，浏览器不恢复下载', async () => {
  const stub = await startStub({ downloadDelayMs: 5450 });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ url: fileUrl(stub, 'slow.bin') }));
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 1, 9000), true);
    assert.equal(stub.downloads().length, 1);
    assert.equal(chrome.__callsOf('downloads.resume').length, 0);
    assert.equal(chrome.__callsOf('notifications.create').length, 0);
  } finally {
    await stub.close();
  }
});

test('提交下载的超时覆盖响应体读取，并区分超时与离线', { timeout: 3000 }, async (t) => {
  const server = http.createServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.write('{"ok":');
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  t.after(() => {
    server.closeAllConnections?.();
    server.close();
  });
  const base = 'http://127.0.0.1:' + server.address().port;
  await assert.rejects(postDownload(base, '', {}, 150), { code: 'timeout' });
});

test('右键手动发送离线时不声称已经改用浏览器', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  await stub.close();
  await bootWorker(chrome);
  chrome.contextMenus.onClicked.__fire({ menuItemId: 'kokona-download', linkUrl: fileUrl(stub, 'manual.bin') }, {});
  assert.equal(await waitFor(() => chrome.__callsOf('notifications.create').length > 0), true);
  const note = chrome.__callsOf('notifications.create')[0].args[0];
  assert.match(note.title, /未运行/);
  assert.doesNotMatch(note.message, /浏览器/);
  assert.equal(chrome.__callsOf('downloads.download').length, 0);
  assert.equal(chrome.__callsOf('downloads.resume').length, 0);
});

test('唤醒时只恢复仍在暂停的下载，保留查询或恢复失败的记录', async () => {
  const chrome = makeChrome({
    session: { pausedDownloads: { 1: 1, 2: 1, 3: 1, 4: 1, 5: 1 } },
    downloads: [
      { id: 2, state: 'in_progress', paused: true },
      { id: 3, state: 'complete', paused: false },
      { id: 4, state: 'in_progress', paused: false },
    ],
  });
  const search = chrome.downloads.search;
  chrome.downloads.search = async (q) => {
    if (q.id === 1) throw new Error('search failed');
    return search(q);
  };
  const attempts = [];
  chrome.downloads.resume = async (id) => {
    attempts.push(id);
    throw new Error('resume failed');
  };
  await bootWorker(chrome);
  const records = () => chrome.storage.session.data.pausedDownloads;
  assert.equal(await waitFor(() => !records()[5]), true);
  assert.deepEqual(attempts, [2]);
  assert.deepEqual(Object.keys(records()), ['1', '2']);

  const retry = makeChrome({
    session: chrome.storage.session.data,
    downloads: [{ id: 2, state: 'in_progress', paused: true }],
  });
  await bootWorker(retry);
  assert.equal(await waitFor(() => !retry.storage.session.data.pausedDownloads['2']), true);
  assert.deepEqual(retry.__callsOf('downloads.resume').map((c) => c.args[0]), [2]);
});

test('小文件暂停失败或已完成时保留下载历史，转发期间完成也不清理', async () => {
  const stub = await startStub();
  try {
    for (const phase of ['pause-error', 'completed', 'completed-late']) {
      const chrome = bootChrome(stub);
      if (phase === 'pause-error') {
        chrome.downloads.pause = async () => { throw new Error('not active'); };
      }
      let checks = 0;
      chrome.downloads.search = async ({ id }) => {
        const active = phase === 'completed-late' && checks++ === 0;
        return [{ id, state: active ? 'in_progress' : 'complete', paused: active }];
      };
      await bootWorker(chrome);
      chrome.downloads.onCreated.__fire(makeDownloadItem({ url: fileUrl(stub, phase + '.bin') }));
      assert.equal(await waitFor(() => {
        const records = chrome.storage.session.data.pausedDownloads;
        return records && !records['42'];
      }), true);
      assert.equal(stub.downloads().length, phase === 'completed-late' ? 1 : 0);
      assert.equal(chrome.__callsOf('downloads.cancel').length, 0);
      assert.equal(chrome.__callsOf('downloads.erase').length, 0);
    }
  } finally {
    await stub.close();
  }
});

test('右键浏览器下载发起失败不会放行下一次同链接下载', async () => {
  const stub = await startStub();
  const chrome = bootChrome(stub);
  try {
    chrome.downloads.download = async () => { throw new Error('download failed'); };
    await bootWorker(chrome);
    const url = fileUrl(stub, 'retry.bin');
    chrome.contextMenus.onClicked.__fire({ menuItemId: 'kokona-browser', linkUrl: url }, {});
    assert.equal(await waitFor(() => chrome.__callsOf('notifications.create').length === 1), true);
    chrome.downloads.onCreated.__fire(makeDownloadItem({ id: 84, url }));
    assert.equal(await waitFor(() => stub.downloads().length === 1), true);
  } finally {
    await stub.close();
  }
});

test('切换接管立即同步强制附件规则与离线设置', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub();
  const chrome = bootChromeWithForce(stub);
  try {
    await bootWorker(chrome);
    await Promise.all(chrome.runtime.onStartup.__fire());
    assert.equal(chrome.__dnrRules().length, FORCE_ATTACHMENT_EXTENSIONS.length);
    await sendToggle(chrome, false);
    assert.equal(chrome.__dnrRules().length, 0);
    assert.equal(chrome.storage.local.data.settings.autoCapture, false);
    await sendToggle(chrome, true);
    assert.equal(chrome.__dnrRules().length, FORCE_ATTACHMENT_EXTENSIONS.length);
    assert.equal(chrome.storage.local.data.settings.autoCapture, true);
  } finally {
    await stub.close();
  }
});

test('子域显示所继承的父域规则，恢复时仅删除已经展示的规则', async () => {
  __resetForceAttachmentCache();
  const stub = await startStub();
  const chrome = bootChromeWithForce(stub);
  try {
    await bootWorker(chrome);
    const root = 'https://www.example.com/';
    const url = 'https://cdn.example.com/download';
    const update = (url, bypassed, ruleSite) =>
      ask(chrome, { type: 'set-site-bypass', url, bypassed, ruleSite });
    await update(url, true);
    await update(root, true);
    const localRule = await ask(chrome, { type: 'get-site-state', url });
    assert.equal(localRule.ruleSite, 'cdn.example.com');
    const inherited = await update(url, false, localRule.ruleSite);
    assert.equal(inherited.site, 'cdn.example.com');
    assert.equal(inherited.ruleSite, 'example.com');
    assert.equal(inherited.bypassed, true);
    const stale = await update(url, false, localRule.ruleSite);
    assert.equal(stale.code, 'rule-changed');
    assert.equal(stale.ruleSite, 'example.com');
    const rules = chrome.__dnrRules();
    assert.equal(rules.length, FORCE_ATTACHMENT_EXTENSIONS.length);
    assert.ok(rules.every((r) => r.condition.excludedRequestDomains?.includes('example.com')));
    const current = await ask(chrome, { type: 'get-site-state', url });
    assert.equal(current.ruleSite, 'example.com');
    const restored = await update(url, false, current.ruleSite);
    assert.equal(restored.bypassed, false);
    assert.equal((await ask(chrome, { type: 'get-site-state', url: root })).bypassed, false);
    assert.ok(chrome.__dnrRules().every((r) => !r.condition.excludedRequestDomains));
  } finally {
    await stub.close();
  }
});

test('客户端接单后查询或取消失败，唤醒时只重试取消，不重新转发或恢复', async () => {
  const stub = await startStub();
  try {
    const first = bootChrome(stub);
    const search = first.downloads.search;
    let checks = 0;
    first.downloads.search = async (q) => {
      if (q.id === 31 && ++checks === 2) throw new Error('search failed');
      return search(q);
    };
    first.downloads.cancel = async () => { throw new Error('cancel failed'); };
    await bootWorker(first);
    const items = [31, 32].map((id) => makeDownloadItem({ id, url: fileUrl(stub, id + '.zip') }));
    for (const item of items) first.downloads.onCreated.__fire(item);
    assert.equal(await waitFor(() => first.__callsOf('notifications.create').length === 2), true);
    assert.equal(stub.downloads().length, 2);
    assert.equal(first.__callsOf('downloads.erase').length, 0);
    assert.equal(first.__callsOf('downloads.resume').length, 0);
    assert.deepEqual(await pendingDownloads(), { 31: 'cancel', 32: 'cancel' });

    const next = bootChrome(stub, { session: first.storage.session.data });
    next.downloads.search = async ({ id }) => [{ id, state: 'in_progress', paused: true }];
    await bootWorker(next);
    for (const item of items) next.downloads.onCreated.__fire(item);
    assert.equal(await waitFor(() => next.__callsOf('downloads.erase').length === 2), true);
    await wait(100);
    assert.deepEqual(await pendingDownloads(), {});
    assert.deepEqual(next.__callsOf('downloads.cancel').map((c) => c.args[0]), [31, 32]);
    assert.deepEqual(next.__callsOf('downloads.erase').map((c) => c.args[0]), [
      { id: 31, state: 'interrupted' }, { id: 32, state: 'interrupted' },
    ]);
    assert.equal(next.__callsOf('downloads.pause').length, 0);
    assert.equal(next.__callsOf('downloads.resume').length, 0);
    assert.equal(stub.downloads().length, 2);
  } finally {
    await stub.close();
  }
});

test('并发登记和收尾保留其他下载，唤醒不再取消已完成或用户已恢复的下载', async () => {
  const first = makeChrome();
  await bootWorker(first);
  const ids = [101, 102, 103, 104];
  const claims = await Promise.all([...ids, 104].map((id) => setDownloadAction(id, 'resume')));
  assert.deepEqual(claims, [true, true, true, true, false]);
  assert.deepEqual(Object.keys(await pendingDownloads()), ids.map(String));
  await Promise.all([
    setDownloadAction(101, 'cancel'), setDownloadAction(102, null), setDownloadAction(103, 'cancel'),
  ]);
  assert.deepEqual(await pendingDownloads(), { 101: 'cancel', 103: 'cancel', 104: 'resume' });

  const next = makeChrome({ session: first.storage.session.data });
  next.downloads.search = async ({ id }) => [{
    id, state: id === 101 ? 'complete' : 'in_progress', paused: id === 104,
  }];
  await bootWorker(next);
  assert.equal(await waitFor(() => next.__callsOf('downloads.resume').length === 1), true);
  assert.deepEqual(next.__callsOf('downloads.resume')[0].args, [104]);
  assert.equal(next.__callsOf('downloads.cancel').length, 0);
  assert.equal(next.__callsOf('downloads.erase').length, 0);
  assert.deepEqual(await pendingDownloads(), {});
});

test('同一链接并发转发失败时保留所有原生下载', async () => {
  const stub = await startStub({ mode: 'server-error' });
  try {
    const chrome = bootChrome(stub);
    await bootWorker(chrome);
    for (const id of [51, 52]) {
      chrome.downloads.onCreated.__fire(makeDownloadItem({ id, url: fileUrl(stub, 'same.zip') }));
    }
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.resume').length === 2), true);
    assert.equal(stub.downloads().length, 1);
    assert.equal(chrome.__callsOf('downloads.cancel').length, 0);
    assert.equal(chrome.__callsOf('downloads.erase').length, 0);
  } finally {
    await stub.close();
  }
});

test('并发下载不同地址各自等待客户端接单', async () => {
  const stub = await startStub({ downloadDelayMs: 60 });
  const chrome = bootChrome(stub);
  try {
    await bootWorker(chrome);
    for (const [id, name] of [[61, 'Aa.zip'], [62, 'B@.zip']]) {
      chrome.downloads.onCreated.__fire(makeDownloadItem({ id, url: fileUrl(stub, name) }));
    }
    assert.equal(await waitFor(() => chrome.__callsOf('downloads.cancel').length === 2), true);
    assert.equal(stub.downloads().length, 2);
  } finally {
    await stub.close();
  }
});
