/** 纯逻辑层：不碰 chrome.* API，可直接在 Node 里单测。 */

export const SUPPORTED_SCHEMES = ['http:', 'https:', 'ftp:'];

/** 是否是本扩展能处理的地址。 */
export function isSupportedUrl(url) {
  if (typeof url !== 'string' || url.trim() === '') return false;
  let u;
  try { u = new URL(url.trim()); } catch { return false; }
  return SUPPORTED_SCHEMES.includes(u.protocol);
}

/** 取路径末段文件名（只在用户显式给名字时使用）。 */
export function baseName(path) {
  if (!path) return '';
  const clean = String(path).split('?')[0].split('#')[0];
  const seg = clean.substring(clean.lastIndexOf('/') + 1);
  try { return decodeURIComponent(seg); } catch { return seg; }
}

/** 去重键：去掉锚点后做 djb2 散列，不存明文地址。 */
export function urlKey(url) {
  let u = String(url || '').trim();
  const hash = u.indexOf('#');
  if (hash >= 0) u = u.substring(0, hash);
  let h = 5381;
  for (let i = 0; i < u.length; i++) h = ((h << 5) + h + u.charCodeAt(i)) >>> 0;
  return h.toString(16);
}

export function defaults() {
  return {
    host: '127.0.0.1',
    port: 16800,
    secret: '',
    autoCapture: true,      // 本地兜底，实际以客户端为准
    forceAttachment: false, // DNR 强制附件，默认关
  };
}

/** 归一化用户输入（地址栏可能被粘成 http://host:port/path）。 */
export function normalizeSettings(raw) {
  const d = defaults();
  const src = raw || {};

  let host = String(src.host || '').trim().replace(/^https?:\/\//i, '');
  if (!host) host = d.host;
  const slash = host.indexOf('/');
  if (slash >= 0) host = host.substring(0, slash);
  const colon = host.lastIndexOf(':');
  if (colon > 0) host = host.substring(0, colon);
  if (!host) host = d.host;

  let port = parseInt(src.port, 10);
  if (!(port > 0 && port <= 65535)) port = d.port;

  const secret = String(src.secret || '').trim();
  const autoCapture = src.autoCapture !== false;
  const forceAttachment = src.forceAttachment === true;

  return { host, port, secret, autoCapture, forceAttachment };
}

export function baseUrl(settings) {
  return `http://${settings.host}:${settings.port}`;
}

/** 是否为固定回环地址（不做 DNS 解析）；自动配对只允许发给本机，避免长期令牌被远端取走。 */
export function isLoopbackHost(host) {
  const h = String(host || '').trim().toLowerCase();
  return h === '127.0.0.1' || h === 'localhost' || h === '::1' || h === '[::1]';
}

/** 客户端自身的地址：这些请求绝不能被自己接管。 */
export function isOwnApiUrl(url, settings) {
  if (!url) return false;
  const base = baseUrl(settings);
  return url.startsWith(base + '/api/');
}

/** 组装请求头：只带 Cookie / UA / Accept-Language 三项，空值不传。 */
export function buildHeaders(session) {
  const out = [];
  const s = session || {};
  const cookie = String(s.cookie || '').trim();
  const ua = String(s.userAgent || '').trim();
  const lang = String(s.acceptLanguage || '').trim();
  if (cookie) out.push('Cookie: ' + cookie);
  if (ua) out.push('User-Agent: ' + ua);
  if (lang) out.push('Accept-Language: ' + lang);
  return out;
}

/** 组装 /api/download 请求体；filename 只在用户显式指定时传，真实名字由客户端按响应头解析。 */
export function buildPayload({ url, referrer, filename, session }) {
  const payload = { urls: [url] };
  const ref = String(referrer || '').trim();
  if (ref) payload.referer = ref;
  const name = String(filename || '').trim();
  if (name) payload.filename = name;
  const headers = buildHeaders(session);
  if (headers.length) payload.headers = headers;
  return payload;
}

/** 把 HTTP 状态码映射成扩展内部结果，与控制台文案解耦。 */
export function mapDownloadResponse(status, body) {
  const b = body || {};
  if (status === 200 || status === 201) {
    // 只收到响应头或正文不可解析时不能取消浏览器下载。
    if (b.ok !== true) return { ok: false, code: 'bad-body', message: '未能确认下载结果，请检查海兔任务列表' };
    return { ok: true, gid: b.gid || '', duplicate: b.duplicate === true, confirm: b.confirm === true };
  }
  if (status === 401) return { ok: false, code: 'unauthorized', message: '连接密钥错误，请点击工具栏图标重新粘贴密钥' };
  if (status === 409) return { ok: true, duplicate: true, gid: b.gid || '' };
  if (status === 423) return { ok: false, code: 'busy', message: '客户端正忙（并发请求已满），请稍后重试' };
  if (status === 400) {
    if (b.error === 'bt_disabled') return { ok: false, code: 'bt-disabled', message: 'BitTorrent 功能已在客户端设置中关闭' };
    if (b.message) return { ok: false, code: 'bad-request', message: String(b.message) };
    return { ok: false, code: 'bad-request', message: '请求无效，请检查下载地址' };
  }
  if (status >= 500) return { ok: false, code: 'server', message: '客户端返回错误 HTTP ' + status };
  return { ok: false, code: 'http', message: '客户端返回 HTTP ' + status };
}

/**
 * 是否为本次会话新发起的下载：只按完成状态和开始时间过滤历史回放，不看 filename（浏览器可能提前填好建议文件名）。
 */
export function isFreshDownload(item, sessionStartMs) {
  if (!item) return false;
  if (item.state === 'complete') return false;
  if (item.startTime) {
    const started = Date.parse(item.startTime);
    if (!Number.isNaN(started) && sessionStartMs && started < sessionStartMs - 1000) return false;
  }
  return true;
}

/** 综合判定是否接管该下载项；自己发起的由调用方先排除。 */
export function shouldCapture(item, settings, sessionStartMs) {
  if (!item || !settings) return false;
  if (!settings.autoCapture) return false;
  if (!isSupportedUrl(item.url)) return false;
  if (isOwnApiUrl(item.url, settings)) return false;
  return isFreshDownload(item, sessionStartMs);
}

/** Range 探测结论：206 支持分段；200 / 416 不支持；其它无法判断。 */
export function classifyRangeProbe(status) {
  if (status === 206) return 'yes';
  if (status === 200 || status === 416) return 'no';
  return 'unknown';
}

/** 只有明确不支持时才提示用户。 */
export function probeNotice(verdict) {
  return verdict === 'no' ? '该链接不支持多线程分段，已交给浏览器下载' : '';
}

/** 站点键：小写主机名并去掉开头的 www.；非法地址返回空串。 */
export function siteKeyOf(url) {
  if (typeof url !== 'string' || !url.trim()) return '';
  let u;
  try { u = new URL(url.trim()); } catch { return ''; }
  // 只认能下载的协议，避免把 chrome://extensions 当成站点
  if (!SUPPORTED_SCHEMES.includes(u.protocol)) return '';
  const host = u.hostname.toLowerCase();
  if (!host) return '';
  return host.startsWith('www.') ? host.slice(4) : host;
}

/** host 是否属于 site（子域也算同一站，如 support.apple.com 属于 apple.com）。 */
export function hostBelongsToSite(host, site) {
  const h = String(host || '').toLowerCase();
  const s = String(site || '').toLowerCase();
  if (!h || !s) return false;
  if (h === s) return true;
  return h.endsWith('.' + s);
}

/** 多条放行规则重叠时先显示最具体的一条，避免误删范围更大的父域规则。 */
export function matchingBypassSite(site, sites) {
  let match = '';
  for (const key of Object.keys(sites || {})) {
    if (key.length > match.length && hostBelongsToSite(site, key)) match = key;
  }
  return match;
}

export function isSiteKeyBypassed(site, sites) {
  return !!matchingBypassSite(site, sites);
}

/** 一次下载是否命中「本网站不接管」：referrer 或文件地址任一命中都算（下载常被重定向到 CDN）。 */
export function isDownloadSiteBypassed(item, sites) {
  if (!item) return false;
  return isSiteKeyBypassed(siteKeyOf(item.referrer), sites)
    || isSiteKeyBypassed(siteKeyOf(item.url), sites);
}

/** 固定并发池：最多 limit 个 worker 并行处理 items，结果按输入顺序返回。 */
export async function runPool(items, limit, worker) {
  const list = Array.from(items || []);
  if (list.length === 0) return [];
  const n = Math.max(1, Math.min(Math.floor(limit) || 1, list.length));
  const results = new Array(list.length);
  let next = 0;
  const runners = [];
  for (let i = 0; i < n; i++) {
    runners.push((async () => {
      while (true) {
        const idx = next++;
        if (idx >= list.length) return;
        results[idx] = await worker(list[idx], idx);
      }
    })());
  }
  await Promise.all(runners);
  return results;
}
