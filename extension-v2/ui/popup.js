const dot = document.getElementById('dot');
const statusText = document.getElementById('statusText');
const pasteBtn = document.getElementById('paste');
const pairRow = document.getElementById('pairRow');
const grantRow = document.getElementById('grantRow');
const grantBtn = document.getElementById('grant');
const optionsLink = document.getElementById('options');

/** 状态同时用圆点颜色和常驻文字表示，不再只靠悬停。 */
function setStatus(state, text) {
  dot.className = 'dot' + (state === 'on' ? ' on' : state === 'err' ? ' err' : state === 'paused' ? ' paused' : '');
  dot.title = text || '';
  statusText.textContent = text || '未知状态';
}

function describe(status, settings) {
  if (!status) return ['', '无法读取状态'];
  if (!status.online) return ['off', '客户端未运行'];
  if (!status.keyValid) {
    return ['err', settings && settings.secret ? '密钥失效，正在尝试自动重新配对' : '等待自动配对'];
  }
  return ['on', '已连接'];
}

const captureToggle = document.getElementById('captureToggle');
const siteBtn = document.getElementById('siteBypass');
const siteHint = document.getElementById('siteHint');

/** 当前标签页地址，用于取站点；取不到时禁用「本网站不接管」按钮。 */
let tabUrl = '';

async function getActiveTabUrl() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    return (tab && tab.url) || '';
  } catch {
    return '';
  }
}

function applySiteUI(site, ruleSite = '') {
  const active = !!(site && ruleSite);
  siteBtn.dataset.ruleSite = ruleSite;
  siteBtn.classList.toggle('bypassed', active);
  if (!site) {
    siteBtn.style.display = 'none';
    siteBtn.disabled = true;
    siteHint.hidden = false;
    siteHint.textContent = '当前页面不支持接管（浏览器内部页面）';
    return;
  }
  siteBtn.style.display = '';
  siteBtn.disabled = false;
  const parentRule = active && ruleSite !== site;
  siteHint.hidden = !parentRule;
  siteHint.textContent = parentRule ? `当前网站沿用 ${ruleSite} 的规则。恢复将影响该域及其子域。` : '';
  siteBtn.textContent = active ? `恢复接管 · ${ruleSite}` : `不要接管本网站下载 · ${site}`;
  siteBtn.title = active
    ? `移除 ${ruleSite} 的放行规则（含子域）`
    : `点击后 ${site} 全部页面都不接管`;
}

async function refreshSite() {
  tabUrl = await getActiveTabUrl();
  const r = await chrome.runtime.sendMessage({ type: 'get-site-state', url: tabUrl });
  applySiteUI(r && r.ok ? r.site : '', r?.ruleSite);
}

siteBtn.addEventListener('click', async () => {
  if (siteBtn.disabled) return;
  const ruleSite = siteBtn.dataset.ruleSite;
  siteBtn.disabled = true;
  try {
    const r = await chrome.runtime.sendMessage({ type: 'set-site-bypass', url: tabUrl, ruleSite, bypassed: !ruleSite });
    if (r && (r.ok || r.code === 'rule-changed')) applySiteUI(r.site, r.ruleSite);
    else applySiteUI('');
  } catch {
    setStatus('err', '操作失败，请重试');
    siteBtn.disabled = false;
  }
});

function setCaptureUI(enabled, source) {
  captureToggle.classList.toggle('off', !enabled);
  captureToggle.setAttribute('aria-checked', String(!!enabled));
  let text;
  if (source === 'client') text = enabled ? '接管中（以客户端为准）' : '已关闭（以客户端为准）';
  else if (source === 'offline') text = enabled ? '按本地设置（客户端未连接）' : '已关闭（客户端未连接，上线后自动同步）';
  else if (source === 'pending') text = enabled ? '已开启，等客户端上线后同步' : '已关闭，等客户端上线后同步';
  else text = enabled ? '接管中' : '已关闭';
  captureToggle.title = text;
}

let toggling = false;

async function doToggle() {
  if (toggling) return;
  toggling = true;
  const next = captureToggle.classList.contains('off');
  captureToggle.style.opacity = '0.6';
  try {
    const r = await chrome.runtime.sendMessage({ type: 'toggle-intercept', enabled: next });
    if (r && r.ok) {
      setCaptureUI(r.enabled, r.source);
      const [state, text] = describe(r.status);
      setStatus(state, text);
    } else {
      setStatus('err', '切换失败，请重试');
    }
  } catch {
    setStatus('err', '切换失败，请重试');
  } finally {
    captureToggle.style.opacity = '';
    toggling = false;
  }
}

captureToggle.addEventListener('click', doToggle);
captureToggle.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); doToggle(); }
});

async function refresh() {
  await refreshSite().catch(() => applySiteUI(''));
  const resp = await chrome.runtime.sendMessage({ type: 'get-status' });
  const settings = (resp && resp.settings) || {};
  const status = resp && resp.status;
  const [state, text] = describe(status, settings);
  setStatus(state, text);
  // 已配对时隐藏手动粘贴入口，未配对或令牌失效时才显示兜底
  const needManual = !settings.secret || (status && status.online && !status.keyValid);
  pairRow.style.display = needManual ? '' : 'none';
  const hasHostAccess = !!(resp && resp.hostAccess);
  grantRow.style.display = hasHostAccess ? 'none' : '';
  grantBtn.title = hasHostAccess
    ? '已授权：下载会带上登录 Cookie'
    : '授权后下载会带上登录 Cookie';
  const it = resp && resp.intercept;
  setCaptureUI(!!(it && it.enabled), it && it.source);
}

/** 操作结果临时写在按钮文字上，过几秒自动还原。 */
const PASTE_LABEL = '粘贴密钥并连接';
let pasteTimer = 0;

function flashPaste(text, ms = 4000) {
  clearTimeout(pasteTimer);
  pasteBtn.textContent = text;
  pasteTimer = setTimeout(() => { pasteBtn.textContent = PASTE_LABEL; }, ms);
}

/** 读剪贴板里的密钥并去掉空白；读不到返回 null，调用方要能区分「读失败」和「空的」。 */
async function readClipboardSecret() {
  try {
    const text = await navigator.clipboard.readText();
    return (text || '').replace(/\s+/g, '');
  } catch {
    return null;
  }
}

pasteBtn.addEventListener('click', async () => {
  pasteBtn.disabled = true;
  clearTimeout(pasteTimer);
  pasteBtn.textContent = '正在读取剪贴板…';
  try {
    const secret = await readClipboardSecret();

    if (secret === null) {
      setStatus('err', '无法读取剪贴板');
      flashPaste('无法读取剪贴板');
      return;
    }
    if (!secret) {
      setStatus('err', '剪贴板没有内容');
      flashPaste('剪贴板没有密钥');
      return;
    }

    // 先验证再保存，错了就不写进 storage
    const test = await chrome.runtime.sendMessage({ type: 'test-connection', settings: { secret } });
    if (test && test.ok) {
      await chrome.runtime.sendMessage({ type: 'save-settings', patch: { secret } });
      pairRow.style.display = 'none';
      setStatus('on', '已连接');
      flashPaste('已连接');
    } else if (test && test.code === 'unauthorized') {
      setStatus('err', '密钥错误');
      flashPaste('密钥错误，请重新复制');
    } else if (test && test.code === 'offline') {
      // 客户端没运行时也保存，启动后会自动连上
      await chrome.runtime.sendMessage({ type: 'save-settings', patch: { secret } });
      setStatus('off', '客户端未运行（密钥已保存）');
      flashPaste('密钥已保存（客户端未运行）');
    } else {
      setStatus('err', '连接失败：' + ((test && test.code) || '未知'));
      flashPaste('连接失败，请重试');
    }
  } catch {
    setStatus('err', '操作失败，请重试');
    flashPaste('操作失败，请重试');
  } finally {
    pasteBtn.disabled = false;
  }
});

grantBtn.addEventListener('click', async () => {
  grantBtn.disabled = true;
  try {
    const r = await chrome.runtime.sendMessage({ type: 'request-host-access' });
    if (r && r.ok) {
      grantRow.style.display = 'none';
      return;
    }
    grantBtn.textContent = '未获得授权 · 点击重试';
    setTimeout(() => { grantBtn.textContent = '授权访问网站'; }, 3000);
  } catch {
    setStatus('err', '授权失败，请重试');
  } finally {
    grantBtn.disabled = false;
  }
});

optionsLink.addEventListener('click', (e) => {
  e.preventDefault();
  chrome.runtime.openOptionsPage();
});

refresh().catch(() => {
  setStatus('err', '无法读取状态');
  captureToggle.style.opacity = '0.5';
});
