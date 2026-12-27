/** 与控制台通信的薄封装：只管超时、密钥头、错误归类，不做业务判断。 */

export const TIMEOUT_PING = 1500;
export const TIMEOUT_KEY = 2500;
export const TIMEOUT_PAIR = 30000;
// 客户端在建任务前会等待文件名探测（最多 6 秒），给探测和建任务留出余量。
export const TIMEOUT_DOWNLOAD = 15000;

class ApiError extends Error {
  constructor(code, message, status) {
    super(message);
    this.code = code;
    this.status = status;
  }
}

async function withTimeout(url, options, ms, consume) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), ms);
  try {
    const resp = await fetch(url, Object.assign({}, options, { signal: ctrl.signal }));
    return consume ? await consume(resp) : resp;
  } finally {
    clearTimeout(timer);
  }
}

function offline() {
  return new ApiError('offline', '无法连接到海兔客户端');
}

/** 探活（免鉴权），返回版本号。 */
export async function ping(base) {
  let resp;
  try {
    resp = await withTimeout(base + '/api/ping', { method: 'GET' }, TIMEOUT_PING);
  } catch {
    throw offline();
  }
  if (!resp.ok) throw new ApiError('http', 'HTTP ' + resp.status, resp.status);
  let body;
  try { body = await resp.json(); } catch { throw new ApiError('bad-body', '意外的 ping 响应'); }
  if (!body || body.ok !== true || body.app !== 'KokonaDownloader') {
    throw new ApiError('bad-body', '意外的 ping 响应');
  }
  return String(body.version || '');
}

/** 配对换取扩展专用令牌；只取 token，不采纳响应里的 host/port，防止被冒名服务端改掉通信目标。 */
export async function pair(base, installId, extensionId) {
  let extensionVersion = '';
  try {
    if (typeof chrome !== 'undefined' && chrome.runtime && chrome.runtime.getManifest) {
      extensionVersion = chrome.runtime.getManifest().version || '';
    }
  } catch { /* 忽略版本读取失败 */ }
  let resp;
  try {
    resp = await withTimeout(base + '/api/pair', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Kokona-Extension-Id': extensionId || '',
      },
      body: JSON.stringify({ installId: installId || '', extensionVersion }),
    }, TIMEOUT_PAIR);
  } catch {
    throw offline();
  }
  if (resp.status === 403) throw new ApiError('forbidden', '客户端拒绝了自动配对', 403);
  if (resp.status === 429) throw new ApiError('rate-limited', '配对请求过于频繁', 429);
  if (resp.status === 404) throw new ApiError('unsupported', '客户端不支持自动配对', 404);
  if (!resp.ok) throw new ApiError('http', '客户端返回 HTTP ' + resp.status, resp.status);
  let body;
  try { body = await resp.json(); } catch { throw new ApiError('bad-body', '意外的配对响应'); }
  if (!body || body.ok !== true || body.app !== 'KokonaDownloader') {
    throw new ApiError('bad-body', '意外的配对响应');
  }
  const token = String(body.token || '').trim();
  if (!token) throw new ApiError('bad-body', '配对响应缺少密钥');
  return { token };
}

/** 校验密钥，401 即密钥错误。 */
export async function verifyKey(base, secret) {
  let resp;
  try {
    resp = await withTimeout(base + '/api/stats', {
      method: 'GET',
      headers: { 'X-Kokona-Secret': secret || '' },
    }, TIMEOUT_KEY);
  } catch {
    throw offline();
  }
  if (resp.status === 401) throw new ApiError('unauthorized', '连接密钥错误', 401);
  if (!resp.ok) throw new ApiError('http', '客户端返回 HTTP ' + resp.status, resp.status);
  return true;
}

/** 读取客户端设置。 */
export async function getSettings(base, secret) {
  let resp;
  try {
    resp = await withTimeout(base + '/api/settings', {
      method: 'GET',
      headers: { 'X-Kokona-Secret': secret || '' },
    }, TIMEOUT_KEY);
  } catch {
    throw offline();
  }
  if (!resp.ok) throw new ApiError('http', 'HTTP ' + resp.status, resp.status);
  try { return await resp.json(); } catch { return null; }
}

/** 写客户端设置，用于把「一键接管」开关同步回客户端。 */
export async function patchSettings(base, secret, patch) {
  let resp;
  try {
    resp = await withTimeout(base + '/api/settings', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Kokona-Secret': secret || '',
      },
      body: JSON.stringify(patch || {}),
    }, TIMEOUT_KEY);
  } catch {
    throw offline();
  }
  if (!resp.ok) throw new ApiError('http', 'HTTP ' + resp.status, resp.status);
  let body = null;
  try { body = await resp.json(); } catch { /* 允许空响应体 */ }
  return body;
}

/** 提交下载，返回 { status, body } 交给上层判定。 */
export async function postDownload(base, secret, payload, timeoutMs = TIMEOUT_DOWNLOAD) {
  try {
    return await withTimeout(base + '/api/download', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Kokona-Secret': secret || '',
      },
      body: JSON.stringify(payload),
    }, timeoutMs, async (resp) => {
      let body = null;
      try { body = await resp.json(); }
      catch (e) { if (e.name === 'AbortError') throw e; }
      return { status: resp.status, body };
    });
  } catch (e) {
    if (e.name === 'AbortError') {
      throw new ApiError('timeout', '客户端响应超时，请检查海兔任务列表，避免重复下载');
    }
    throw offline();
  }
}
