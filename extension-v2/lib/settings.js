/** 设置的读写与会话起点。唯一使用 chrome.storage 的地方（logic.js 保持纯函数）。 */

import { normalizeSettings, defaults } from './logic.js';

const KEY_SETTINGS = 'settings';
const KEY_SESSION_START = 'sessionStartMs';
const KEY_RECENT = 'recentForwards';
const KEY_BYPASS = 'bypassOnce';
const KEY_SITE_BYPASS = 'siteBypass';
const KEY_INSTALL_ID = 'installId';
const KEY_PAUSED_DOWNLOADS = 'pausedDownloads';

/** 一次性放行名单有效期 5 分钟。 */
const BYPASS_TTL_MS = 5 * 60 * 1000;

export async function loadSettings() {
  const obj = await chrome.storage.local.get(KEY_SETTINGS);
  return normalizeSettings(obj && obj[KEY_SETTINGS]);
}

export async function saveSettings(patch) {
  const current = await loadSettings();
  const next = normalizeSettings(Object.assign({}, current, patch || {}));
  await chrome.storage.local.set({ [KEY_SETTINGS]: next });
  return next;
}

/** 本次扩展安装的稳定标识（首次配对时生成并持久化），供客户端区分不同实例。 */
export async function getInstallId() {
  const obj = await chrome.storage.local.get(KEY_INSTALL_ID);
  if (obj && obj[KEY_INSTALL_ID]) return String(obj[KEY_INSTALL_ID]);
  let id = '';
  try {
    if (globalThis.crypto && typeof globalThis.crypto.randomUUID === 'function') {
      id = globalThis.crypto.randomUUID();
    }
  } catch { /* 回退到时间戳随机串 */ }
  if (!id) id = 'ext-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
  await chrome.storage.local.set({ [KEY_INSTALL_ID]: id });
  return id;
}

/** 本次浏览器会话的起点（storage.session，SW 重启不丢），用来挡住历史下载回放。 */
export async function getSessionStart() {
  const obj = await chrome.storage.session.get(KEY_SESSION_START);
  if (obj && obj[KEY_SESSION_START]) return obj[KEY_SESSION_START];
  const now = Date.now();
  await chrome.storage.session.set({ [KEY_SESSION_START]: now });
  return now;
}

/** 记一次「这次别接管」：右键选了浏览器下载后，让紧接着的那条 onCreated 直接放行。 */
export async function addBypass(key) {
  if (!key) return;
  const now = Date.now();
  const obj = await chrome.storage.session.get(KEY_BYPASS);
  const map = {};
  for (const [k, at] of Object.entries((obj && obj[KEY_BYPASS]) || {})) {
    if (now - at < BYPASS_TTL_MS) map[k] = at;
  }
  map[key] = now;
  await chrome.storage.session.set({ [KEY_BYPASS]: map });
}

/** 命中即删除，避免同链接后续下载也被放行。 */
export async function consumeBypass(key) {
  if (!key) return false;
  const obj = await chrome.storage.session.get(KEY_BYPASS);
  const map = (obj && obj[KEY_BYPASS]) || {};
  const at = map[key];
  if (!at) return false;
  delete map[key];
  await chrome.storage.session.set({ [KEY_BYPASS]: map });
  return Date.now() - at < BYPASS_TTL_MS;
}

/* ---------------- 接管中的浏览器下载（SW 重启后继续收尾） ---------------- */

const RECENT_WINDOW_MS = 5 * 60 * 1000;
let captureWrites = Promise.resolve();

function pendingMap(data) {
  const saved = data[KEY_PAUSED_DOWNLOADS];
  return { ...saved };
}

export async function pendingDownloads() {
  return pendingMap(await chrome.storage.session.get([KEY_PAUSED_DOWNLOADS, KEY_RECENT]));
}

/**
 * 暂停前登记 resume；客户端接单后改为 cancel；收尾成功才删除。
 * 同一 SW 内串行读改写，防止并发下载互相覆盖。只按下载 ID 防回放，不拦同 URL 的新下载。
 */
export function setDownloadAction(id, action) {
  const write = captureWrites.then(async () => {
    if (!Number.isInteger(id)) return false;
    const data = await chrome.storage.session.get([KEY_PAUSED_DOWNLOADS, KEY_RECENT]);
    const pending = pendingMap(data);
    const recent = data[KEY_RECENT] || {};
    const key = 'download:' + id;
    const now = Date.now();
    const patch = { [KEY_PAUSED_DOWNLOADS]: pending };
    if (action === 'resume') {
      if (id in pending || now - recent[key] < RECENT_WINDOW_MS) return false;
      pending[id] = 'resume';
    } else if (action === 'cancel') {
      pending[id] = 'cancel';
      const kept = Object.fromEntries(Object.entries(recent).filter(([, at]) => now - at < RECENT_WINDOW_MS));
      kept[key] = now;
      patch[KEY_RECENT] = kept;
    } else {
      delete pending[id];
    }
    await chrome.storage.session.set(patch);
    return true;
  });
  captureWrites = write.catch(() => {});
  return write;
}

/* ---------------- 「本网站不接管」名单（持久，storage.local） ---------------- */

/** 站点键 → 加入时间；键由 logic.siteKeyOf 归一化。 */
export async function siteBypassList() {
  const obj = await chrome.storage.local.get(KEY_SITE_BYPASS);
  return (obj && obj[KEY_SITE_BYPASS]) || {};
}

export async function setSiteBypass(site, bypassed) {
  if (!site) return {};
  const map = await siteBypassList();
  if (bypassed) map[site] = Date.now();
  else delete map[site];
  await chrome.storage.local.set({ [KEY_SITE_BYPASS]: map });
  return map;
}

export function defaultsForUi() {
  return defaults();
}
