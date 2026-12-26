/**
 * Range 能力嗅探：发一个 Range: bytes=0-1 的 GET，读到响应头就取消，不下载正文。
 * fetch 不能手动设 Cookie / UA，登录态靠 credentials: 'include'；探测失败返回 'unknown'，维持原有接管。
 */

import { classifyRangeProbe } from './logic.js';

/** @returns {'yes'|'no'|'unknown'} yes=支持分段；no=明确不支持；unknown=无法判断 */
export async function probeRangeSupport(url, timeoutMs = 3000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      method: 'GET',
      headers: { Range: 'bytes=0-1' },
      credentials: 'include',
      redirect: 'follow',
      cache: 'no-store',
      signal: ctrl.signal,
    });
    const verdict = classifyRangeProbe(res.status);
    // 只要响应头，正文立刻丢弃
    try { await res.body?.cancel(); } catch { /* 已结束 */ }
    return verdict;
  } catch {
    return 'unknown';
  } finally {
    clearTimeout(timer);
  }
}
