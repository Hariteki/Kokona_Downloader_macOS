/** 会话采集：Cookie / User-Agent / Accept-Language。没授予站点权限时 Cookie 为空，下载仍可继续。 */

const OPTIONAL_ORIGINS = ['http://*/*', 'https://*/*'];

/** 当前是否已获得任意站点访问权限。 */
export async function hasHostAccess() {
  try {
    return await chrome.permissions.contains({ origins: OPTIONAL_ORIGINS });
  } catch {
    return false;
  }
}

/** 申请站点访问权限，需在用户点击等手势里调用。 */
export async function requestHostAccess() {
  try {
    return await chrome.permissions.request({ origins: OPTIONAL_ORIGINS });
  } catch {
    return false;
  }
}

/** 取目标 URL 的 Cookie 头：SameSite=Strict 的跳过（无法确认是同站发起），其余含 HttpOnly 照常带。 */
async function readCookieHeader(url) {
  try {
    const list = await chrome.cookies.getAll({ url });
    if (!Array.isArray(list) || list.length === 0) return '';
    const usable = list.filter((c) => String((c && c.sameSite) || '').toLowerCase() !== 'strict');
    if (usable.length === 0) return '';
    return usable.map((c) => `${c.name}=${c.value}`).join('; ');
  } catch {
    return ''; // 无权限或该 URL 不可读：降级
  }
}

/** 采集一次请求需要的会话信息。 */
export async function collectSession(url) {
  const nav = (typeof globalThis !== 'undefined' && globalThis.navigator) || {};
  const session = {
    cookie: '',
    userAgent: nav.userAgent || '',
    acceptLanguage: nav.language || '',
  };
  if (url && /^https?:/i.test(url)) session.cookie = await readCookieHeader(url);
  return session;
}
