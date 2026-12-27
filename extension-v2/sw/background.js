/** Service Worker：只做事件路由与副作用（网络、存储、UI 反馈），业务判定都在 lib/logic.js。 */

import {
  buildPayload, mapDownloadResponse, shouldCapture, normalizeSettings, urlKey, baseUrl,
  probeNotice, siteKeyOf, isDownloadSiteBypassed, matchingBypassSite, runPool, isLoopbackHost,
} from '../lib/logic.js';
import { ping, verifyKey, postDownload, pair } from '../lib/api.js';
import {
  loadSettings, saveSettings, getSessionStart,
  addBypass, consumeBypass, siteBypassList, setSiteBypass, getInstallId,
  addPausedDownload, removePausedDownload, pausedDownloadIds,
} from '../lib/settings.js';
import { collectSession, hasHostAccess, requestHostAccess } from '../lib/cookies.js';
import { resolveAutoCapture, invalidateInterceptCache, writeIntercept, reconcileIntercept, peekInterceptCache } from '../lib/intercept.js';
import { syncForceAttachment } from '../lib/dnr.js';
import { probeRangeSupport } from '../lib/probe.js';

const MENU_DOWNLOAD = 'kokona-download';
const MENU_BROWSER = 'kokona-browser';
const MENU_PAGE = 'kokona-download-page';

/** 正在转发中的键（内存锁），挡住同一 SW 内的并发重复项。 */
const inFlight = new Set();

/* ---------------- 自动配对 ---------------- */

/** 向本机客户端自动配对换取扩展专用令牌并保存；失败返回 null，由手动配对兜底。 */
async function autoPair(settings) {
  // 只对固定回环地址自动配对，避免把长期令牌交给非本机端点
  if (!isLoopbackHost(settings.host)) return null;
  try {
    const installId = await getInstallId();
    const res = await pair(baseUrl(settings), installId, (chrome.runtime && chrome.runtime.id) || '');
    // 只落 token，不采纳响应里的 host/port，防止被冒名服务端改写通信目标
    const saved = await saveSettings({ secret: res.token });
    await invalidateInterceptCache();
    return saved;
  } catch {
    return null;
  }
}

/** 校验令牌；缺失或 401 时自动配对一次并重试，成功返回可用的 settings。 */
async function ensureKey(settings) {
  let current = settings;
  let triedPair = false;
  if (!current.secret) {
    triedPair = true;
    const paired = await autoPair(current);
    if (paired) current = paired;
  }
  try {
    await verifyKey(baseUrl(current), current.secret);
    return current;
  } catch (e) {
    if (e && e.code === 'unauthorized' && !triedPair) {
      const paired = await autoPair(current);
      if (paired) {
        await verifyKey(baseUrl(paired), paired.secret);
        return paired;
      }
    }
    throw e;
  }
}

async function postWithAutoPair(settings, payload) {
  let current = settings;
  let triedPair = false;
  if (!current.secret) {
    triedPair = true;
    const paired = await autoPair(current);
    if (paired) current = paired;
  }
  let res = await postDownload(baseUrl(current), current.secret, payload);
  if (res.status === 401 && !triedPair) {
    const paired = await autoPair(current);
    if (paired) {
      current = paired;
      res = await postDownload(baseUrl(current), current.secret, payload);
    }
  }
  return { res, settings: current };
}

/* ---------------- 生命周期 ---------------- */

chrome.runtime.onInstalled.addListener(async (details) => {
  await setupMenus();
  await getSessionStart();
  await syncForceAttachment({ force: true });
  await refreshBadge();
  if (details && details.reason === 'install') {
    chrome.tabs.create({ url: chrome.runtime.getURL('ui/welcome.html') });
  }
});

chrome.runtime.onStartup.addListener(async () => {
  await setupMenus();
  await syncForceAttachment({ force: true });
  await refreshBadge();
});

// 站点权限变化会影响 DNR 规则是否生效，需要重新同步
chrome.permissions.onAdded.addListener(() => { syncForceAttachment({ force: true }).catch(() => { }); });
chrome.permissions.onRemoved.addListener(() => { syncForceAttachment({ force: true }).catch(() => { }); });

/* ---------------- 右键菜单 ---------------- */

async function setupMenus() {
  try {
    await chrome.contextMenus.removeAll();
    chrome.contextMenus.create({
      id: MENU_DOWNLOAD,
      title: '使用海兔下载器下载',
      contexts: ['link', 'image', 'audio', 'video'],
    });
    chrome.contextMenus.create({
      id: MENU_BROWSER,
      title: '用浏览器下载（不接管）',
      contexts: ['link', 'image', 'audio', 'video'],
    });
    chrome.contextMenus.create({
      id: MENU_PAGE,
      title: '用海兔下载本页所有链接',
      contexts: ['page', 'selection'],
    });
  } catch { /* 菜单重复创建时忽略 */ }
}

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === MENU_DOWNLOAD) {
    const url = info.linkUrl || info.srcUrl;
    if (url) manualSend(url, tab && tab.url);
  } else if (info.menuItemId === MENU_BROWSER) {
    const url = info.linkUrl || info.srcUrl;
    if (url) browserDownload(url);
  } else if (info.menuItemId === MENU_PAGE) {
    collectPageLinks(tab);
  }
});

/** 「不接管」：先记入一次性放行名单再交给浏览器下载，onCreated 可能比 download() 的 Promise 更早到达。 */
async function browserDownload(url) {
  const key = urlKey(url);
  await addBypass(key);
  try {
    await chrome.downloads.download({ url, conflictAction: 'uniquify' });
  } catch (e) {
    await consumeBypass(key);
    notify('海兔下载器', '浏览器无法下载该链接：' + (e && e.message ? e.message : e));
  }
}

/** 右键手动发送：不判定 autoCapture，用户点了就是要下。 */
async function manualSend(url, referrer) {
  const settings = await loadSettings();
  const session = await collectSession(url);
  const payload = buildPayload({ url, referrer, session });
  try {
    const { res } = await postWithAutoPair(settings, payload);
    const { status, body } = res;
    const mapped = mapDownloadResponse(status, body);
    if (!mapped.ok) {
      notify('海兔下载器', mapped.message);
      await refreshBadge();
      return mapped;
    }
    if (mapped.duplicate) notify('海兔下载器', '客户端已有该任务，无需重复添加');
    return mapped;
  } catch (e) {
    await handleOffline(e);
    return { ok: false, code: e.code || 'offline', message: e.message };
  }
}

/** 「下载本页所有链接」：按需注入脚本收集链接，不常驻 content script。 */
async function collectPageLinks(tab) {
  if (!tab || !tab.id) return;
  let urls = [];
  try {
    const [result] = await chrome.scripting.executeScript({
      target: { tabId: tab.id, allFrames: false },
      func: () => Array.from(document.querySelectorAll('a[href]'))
        .map((a) => a.href)
        .filter((h) => /^https?:|^ftp:/i.test(h)),
    });
    urls = Array.from(new Set((result && result.result) || []));
  } catch (e) {
    notify('海兔下载器', '无法读取该页面链接：' + (e && e.message ? e.message : e));
    return;
  }
  if (urls.length === 0) {
    notify('海兔下载器', '本页没有可下载的链接');
    return;
  }
  let settings = await loadSettings();
  try {
    settings = await ensureKey(settings);
  } catch (e) {
    // 先确认连接可用，避免离线时对 50 条链接逐个重试配对
    await handleOffline(e);
    return;
  }
  let ok = 0;
  // 6 并发转发，避免逐条串行等待会话采集和 API 往返
  await runPool(urls.slice(0, 50), 6, async (url) => {
    try {
      const session = await collectSession(url);
      const payload = buildPayload({ url, referrer: tab.url, session });
      const { status, body } = await postDownload(baseUrl(settings), settings.secret, payload);
      if (mapDownloadResponse(status, body).ok) ok++;
    } catch { /* 单条失败不影响其余 */ }
  });
  notify('海兔下载器', `已发送 ${ok} / ${urls.length} 个链接`);
}

/* ---------------- 自动接管 ---------------- */

chrome.downloads.onCreated.addListener((item) => {
  // 必须异步：onCreated 不能直接拦截，靠 cancel+erase 收尾
  handleCreated(item).catch(() => { });
});

async function handleCreated(item) {
  if (!item || !item.url) return;

  if (item.byExtensionId && item.byExtensionId === chrome.runtime.id) {
    // 自己发起的下载也要消费放行记录，避免同一链接的下一次点击被跳过。
    await consumeBypass(urlKey(item.url));
    return;
  }

  const settings = await loadSettings();
  const sessionStart = await getSessionStart();

  // 整站放行（含子域）：不探测也不转发
  if (isDownloadSiteBypassed(item, await siteBypassList())) return;

  // 先做纯本地判定（不查客户端）：URL 能不能接、是不是历史回放
  if (!shouldCapture(item, { ...settings, autoCapture: true }, sessionStart)) return;

  const key = urlKey(item.url);
  // 右键选了「用浏览器下载」：一次性放行，不转发也不取消
  if (await consumeBypass(key)) return;

  // 客户端明确关着接管：不碰浏览器下载
  const cachedIntercept = await peekInterceptCache();
  if (cachedIntercept && cachedIntercept.enabled === false) return;

  // 先确保密钥可用（可能触发自动配对），放在暂停下载之前，避免留下长期暂停的项
  let readySettings = settings;
  try {
    readySettings = await ensureKey(settings);
  } catch (e) {
    // 未暂停过，原生下载仍由浏览器处理。
    await handleOffline(e, true);
    return;
  }

  let ownsLock = false;
  try {
    // 立刻暂停浏览器下载，免得转发期间先下完；暂停只停传输，失败可原样恢复。先记录暂停项供 SW 回收后恢复。
    await addPausedDownload(item.id);
    // 配对和校验期间小文件可能已完成，暂停失败或已结束都不能再建任务。
    if (!(await pauseDownload(item.id)) || !(await isStillInProgress(item.id))) {
      await removePausedDownload(item.id);
      return;
    }

    // 开关以客户端为准，客户端不可达时退回本地
    const intercept = await resolveAutoCapture(readySettings);
    if (!intercept.enabled) {
      await resumeDownload(item.id);
      return;
    }

    // has 与 add 之间不能有 await，否则两个并发项会同时通过检查
    if (inFlight.has(key)) { await cancelAndErase(item.id); return; }
    inFlight.add(key);
    ownsLock = true;

    const session = await collectSession(item.url);

    // 明确不支持分段（返回 'no'）就留给浏览器；探测失败（'unknown'）仍照常接管
    const verdict = await probeRangeSupport(item.url);
    if (verdict === 'no') {
      const resumed = await resumeDownload(item.id);
      notify('海兔下载器', resumed ? probeNotice(verdict) : '无法恢复浏览器下载，请检查下载状态');
      return;
    }

    const payload = buildPayload({ url: item.url, referrer: item.referrer, session });
    const { status, body } = await postDownload(baseUrl(readySettings), readySettings.secret, payload);
    const mapped = mapDownloadResponse(status, body);

    if (!mapped.ok) {
      // 失败绝不动浏览器下载：恢复暂停，宁可让浏览器下
      await resumeDownload(item.id);
      notify('海兔下载器', mapped.message);
      await refreshBadge();
      return;
    }
    await cancelAndErase(item.id);
  } catch (e) {
    const resumed = await resumeDownload(item.id);
    await handleOffline(e, resumed);
  } finally {
    if (ownsLock) inFlight.delete(key);
  }
}

/** 暂停浏览器下载（只停传输，条目还在）；失败静默返回 false。 */
async function pauseDownload(id) {
  if (typeof id !== 'number') return false;
  try { await chrome.downloads.pause(id); return true; } catch { return false; }
}

async function resumeDownload(id) {
  if (typeof id !== 'number') return false;
  try { await chrome.downloads.resume(id); } catch { return false; }
  await removePausedDownload(id);
  return true;
}

async function isStillInProgress(id) {
  const [item] = await chrome.downloads.search({ id });
  return item?.state === 'in_progress';
}

async function cancelAndErase(id) {
  if (typeof id !== 'number') return;
  // 等客户端受理时状态可能变化。已经完成的下载保留浏览器历史。
  try {
    if (await isStillInProgress(id)) {
      await chrome.downloads.cancel(id);
      try { await chrome.downloads.erase({ id }); } catch { /* 忽略 */ }
    }
    await removePausedDownload(id);
  } catch { /* 查询或取消失败，保留暂停记录供下次唤醒恢复 */ }
}

async function recoverPausedDownloads() {
  let ids = [];
  try { ids = await pausedDownloadIds(); } catch { return; }
  for (const id of ids) {
    try {
      const [item] = await chrome.downloads.search({ id });
      if (item?.state === 'in_progress' && item.paused) {
        await chrome.downloads.resume(id);
      }
      await removePausedDownload(id);
    } catch { /* 查询或恢复失败，保留记录供下次唤醒重试 */ }
  }
}

/* ---------------- 状态与通知 ---------------- */

async function handleOffline(e, browserRunning = false) {
  if (e && e.code === 'timeout') {
    notify('海兔下载器', (browserRunning ? '浏览器会继续下载。' : '') + e.message);
    return;
  }
  const hint = browserRunning ? '浏览器会继续下载。' : '请检查下载状态后重试。';
  notify('海兔客户端未运行', hint);
  await setBadge('off', e && e.code === 'unauthorized' ? '密钥错误' : '未连接');
}

async function refreshBadge() {
  let settings = await loadSettings();
  try {
    await ping(baseUrl(settings));
  } catch {
    await setBadge('off', '客户端未运行');
    return { online: false, keyValid: false };
  }
  try {
    settings = await ensureKey(settings);
    // 上线后先把离线时点的开关追平到客户端，再据此点亮徽章
    await reconcileIntercept(settings);
    const it = await resolveAutoCapture(settings);
    await setBadge(it.enabled ? 'on' : 'paused', it.enabled ? undefined : '已接管关闭中（点扩展图标一键开启）');
    return { online: true, keyValid: true };
  } catch (e) {
    const title = e && e.code === 'unauthorized'
      ? (settings.secret ? '密钥错误' : '未配对')
      : '连接异常';
    await setBadge('err', title);
    return { online: true, keyValid: false };
  }
}

/** 徽章状态：on 绿点（接管开）/ paused "II"（接管关）/ off "OFF"（未运行）/ err "!"（密钥错或异常） */
async function setBadge(state, title) {
  const text = { on: '', paused: 'II', off: 'OFF', err: '!' }[state] || '';
  const color = state === 'err' ? '#C42B1C' : state === 'paused' ? '#C77B2A' : state === 'on' ? '#4CC27A' : '#8A8A8A';
  try {
    await chrome.action.setBadgeText({ text });
    await chrome.action.setBadgeBackgroundColor({ color });
    await chrome.action.setTitle({ title: title ? `海兔下载器 · ${title}` : '海兔下载器' });
  } catch { /* 忽略 */ }
}

function notify(title, message) {
  try {
    chrome.notifications.create({
      type: 'basic',
      iconUrl: chrome.runtime.getURL('icons/icon128.png'),
      title,
      message,
    }, () => { void chrome.runtime.lastError; });
  } catch { /* 忽略 */ }
}

/* ---------------- 与 UI 通信 ---------------- */

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  (async () => {
    try {
      switch (msg && msg.type) {
        case 'get-status': {
          const status = await refreshBadge();
          // refreshBadge 可能刚完成自动配对，重读以返回最新令牌
          const settings = await loadSettings();
          const intercept = await resolveAutoCapture(settings);
          const forceAttachment = await syncForceAttachment();
          sendResponse({
            ok: true, settings, status, intercept, forceAttachment,
            hostAccess: await hasHostAccess(),
          });
          break;
        }
        case 'auto-pair': {
          const current = await loadSettings();
          const paired = await autoPair(current);
          const status = await refreshBadge();
          sendResponse({ ok: !!paired, settings: await loadSettings(), status });
          break;
        }
        case 'save-settings': {
          const saved = await saveSettings(msg.patch || {});
          await invalidateInterceptCache();
          await syncForceAttachment({ force: true });
          const status = await refreshBadge();
          sendResponse({ ok: true, settings: saved, status });
          break;
        }
        case 'test-connection': {
          const s = normalizeSettings(Object.assign(await loadSettings(), msg.settings || {}));
          try { await ping(baseUrl(s)); } catch { sendResponse({ ok: false, code: 'offline' }); break; }
          try {
            await verifyKey(baseUrl(s), s.secret);
            sendResponse({ ok: true, code: 'ok' });
          } catch (e) {
            sendResponse({ ok: false, code: (e && e.code) || 'http' });
          }
          break;
        }
        case 'request-host-access': {
          sendResponse({ ok: await requestHostAccess() });
          break;
        }
        case 'get-site-state': {
          const site = siteKeyOf(msg.url || '');
          const ruleSite = matchingBypassSite(site, await siteBypassList());
          sendResponse({ ok: true, site, ruleSite, bypassed: !!ruleSite });
          break;
        }
        case 'set-site-bypass': {
          const site = siteKeyOf(msg.url || '');
          if (!site) { sendResponse({ ok: false, code: 'no-site' }); break; }
          const bypassed = msg.bypassed === true;
          const target = bypassed ? site : msg.ruleSite || site;
          if (!bypassed) {
            // 只移除弹窗明确展示的那一项。若规则已变化，先刷新操作范围。
            const current = matchingBypassSite(site, await siteBypassList());
            if (current !== target) {
              sendResponse({ ok: false, code: 'rule-changed', site, ruleSite: current, bypassed: !!current });
              break;
            }
          }
          const map = await setSiteBypass(target, bypassed);
          await syncForceAttachment({ force: true });
          const ruleSite = matchingBypassSite(site, map);
          sendResponse({ ok: true, site, ruleSite, bypassed: !!ruleSite });
          break;
        }
        case 'toggle-intercept': {
          const settings = await loadSettings();
          const enabled = msg.enabled === true;
          const r = await writeIntercept(settings, enabled);
          await syncForceAttachment({ force: true });
          const status = await refreshBadge();
          sendResponse({ ok: true, enabled: r.enabled, source: r.source, status });
          break;
        }
        case 'manual-download': {
          const r = await manualSend(msg.url, msg.referrer);
          sendResponse(r);
          break;
        }
        default:
          sendResponse({ ok: false, code: 'unknown' });
      }
    } catch (e) {
      sendResponse({ ok: false, code: 'internal', message: String(e && e.message ? e.message : e) });
    }
  })();
  return true; // 异步响应
});

// SW 每次被事件唤醒都会重新执行顶层代码：先恢复上次遗留的暂停下载。
recoverPausedDownloads().catch(() => { });
