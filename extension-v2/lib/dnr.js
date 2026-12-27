/** DNR 规则的下发与同步（唯一操作 chrome.declarativeNetRequest 的地方），判定逻辑在 force-attachment.js。 */

import { loadSettings, siteBypassList } from './settings.js';
import { resolveAutoCapture } from './intercept.js';
import { hasHostAccess } from './cookies.js';
import {
  buildForceAttachmentRules, decideForceAttachment, FORCE_ATTACHMENT_RULE_IDS,
} from './force-attachment.js';

/** 上次成功下发的状态，避免同一 SW 生命周期内重复调用 DNR。 */
let lastApplied = null;

/** 仅测试用：清空记忆，避免用例互相影响。 */
export function __resetForceAttachmentCache() {
  lastApplied = null;
}

/** 按当前设置同步 DNR 规则；force=true 时忽略记忆强制下发。 */
export async function syncForceAttachment(opts = {}) {
  const settings = await loadSettings();
  const intercept = await resolveAutoCapture(settings);
  const hostAccess = await hasHostAccess();

  const decision = decideForceAttachment({
    forceAttachment: settings.forceAttachment,
    interceptEnabled: intercept.enabled,
    hostAccess,
  });

  const want = decision.apply;
  const excluded = Object.keys(await siteBypassList()).sort();
  const signature = JSON.stringify({ want, excluded });
  if (!opts.force && lastApplied === signature) return { ...decision, applied: want };

  try {
    if (!chrome.declarativeNetRequest || !chrome.declarativeNetRequest.updateDynamicRules) {
      throw new Error('declarativeNetRequest 不可用');
    }
    await chrome.declarativeNetRequest.updateDynamicRules({
      removeRuleIds: FORCE_ATTACHMENT_RULE_IDS,
      addRules: buildForceAttachmentRules(want, excluded),
    });
    lastApplied = signature;
    return { ...decision, applied: want };
  } catch (e) {
    // 下发失败不能影响主流程：下载接管本身与 DNR 无关
    return { ...decision, applied: false, error: String((e && e.message) || e) };
  }
}
