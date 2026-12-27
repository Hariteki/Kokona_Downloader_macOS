/**
 * 「拦截开关以客户端为准」：优先用客户端设置，不可达时退回本地并做短缓存。
 * popup 一键开关在线时直接写客户端，离线时记 pending，等客户端上线后自动追平。
 */

import { getSettings, patchSettings } from './api.js';
import { baseUrl } from './logic.js';
import { saveSettings } from './settings.js';

const CACHE_KEY = 'interceptCache';
// 待同步的是用户选择，需要跨浏览器重启保留。只有短期缓存放在 storage.session。
const PENDING_KEY = 'pendingIntercept';
const TTL_OK = 60 * 1000;      // 可达时缓存 60 秒
const TTL_OFFLINE = 15 * 1000; // 不可达时 15 秒内不重试

async function readCache() {
  try {
    const obj = await chrome.storage.session.get(CACHE_KEY);
    const c = obj && obj[CACHE_KEY];
    if (!c || typeof c.at !== 'number') return null;
    return Date.now() - c.at < c.ttl ? c.value : null;
  } catch {
    return null;
  }
}

async function writeCache(value, ttl) {
  try {
    await chrome.storage.session.set({ [CACHE_KEY]: { value, at: Date.now(), ttl } });
  } catch { /* 忽略 */ }
}

/** 设置变更后调用：下一次判定重新问客户端。 */
export async function invalidateInterceptCache() {
  try { await chrome.storage.session.remove(CACHE_KEY); } catch { /* 忽略 */ }
}

/** 只看缓存不发请求：用于暂停浏览器下载前快速判断，缓存为空时按「可能接管」处理。 */
export async function peekInterceptCache() {
  return readCache();
}

/* ---------------- pending：离线时点的开关，上线后追平 ---------------- */

export async function getPendingIntercept() {
  try {
    const obj = await chrome.storage.local.get(PENDING_KEY);
    const p = obj && obj[PENDING_KEY];
    return typeof p === 'boolean' ? p : null;
  } catch {
    return null;
  }
}

export async function setPendingIntercept(value) {
  await chrome.storage.local.set({ [PENDING_KEY]: value });
}

export async function clearPendingIntercept() {
  await chrome.storage.local.remove(PENDING_KEY);
}

/** 当前是否自动接管：pending（离线刚点过）> 客户端 > 本地兜底。 */
export async function resolveAutoCapture(settings) {
  const pending = await getPendingIntercept();
  if (pending !== null) return { enabled: pending, source: 'pending' };

  const cached = await readCache();
  if (cached) return cached;

  try {
    const remote = await getSettings(baseUrl(settings), settings.secret);
    const flag = remote && remote.interceptBrowserDownloads;
    if (typeof flag === 'boolean') {
      const value = { enabled: flag, source: 'client' };
      await writeCache(value, TTL_OK);
      return value;
    }
    // 客户端没给这个字段：退回本地
    const value = { enabled: settings.autoCapture, source: 'local' };
    await writeCache(value, TTL_OK);
    return value;
  } catch {
    const value = { enabled: settings.autoCapture, source: 'offline' };
    await writeCache(value, TTL_OFFLINE);
    return value;
  }
}

/** 一键切换接管：在线写客户端并清 pending；离线写本地兜底并记 pending，上线后追平。 */
export async function writeIntercept(settings, enabled) {
  try {
    await patchSettings(baseUrl(settings), settings.secret, { interceptBrowserDownloads: enabled });
    await saveSettings({ autoCapture: enabled });
    await invalidateInterceptCache();
    await clearPendingIntercept();
    await writeCache({ enabled, source: 'client' }, TTL_OK);
    return { enabled, source: 'client' };
  } catch {
    await saveSettings({ autoCapture: enabled });
    await setPendingIntercept(enabled);
    await writeCache({ enabled, source: 'local' }, TTL_OFFLINE);
    return { enabled, source: 'local' };
  }
}

/** 客户端上线后追平离线时点的开关；无 pending 或仍离线时原样保留。 */
export async function reconcileIntercept(settings) {
  const pending = await getPendingIntercept();
  if (pending === null) return { reconciled: false };
  try {
    await patchSettings(baseUrl(settings), settings.secret, { interceptBrowserDownloads: pending });
    await invalidateInterceptCache();
    await clearPendingIntercept();
    await writeCache({ enabled: pending, source: 'client' }, TTL_OK);
    return { reconciled: true };
  } catch {
    return { reconciled: false }; // 还离线：保留 pending，下次再试
  }
}
