const hostInput = document.getElementById('host');
const portInput = document.getElementById('port');
const pasteBtn = document.getElementById('paste');
const secretState = document.getElementById('secretState');
const autoCaptureInput = document.getElementById('autoCapture');
const forceAttachmentInput = document.getElementById('forceAttachment');
const saveBtn = document.getElementById('save');
const hint = document.getElementById('hint');

function setState(text, tone) {
  secretState.textContent = text;
  secretState.className = 'state' + (tone ? ' ' + tone : '');
}

function setHint(text, tone) {
  hint.textContent = text;
  hint.className = 'hint' + (tone ? ' ' + tone : '');
}

async function load() {
  const resp = await chrome.runtime.sendMessage({ type: 'get-status' });
  const s = (resp && resp.settings) || {};
  hostInput.value = s.host || '127.0.0.1';
  portInput.value = s.port || 16800;
  autoCaptureInput.checked = s.autoCapture !== false;
  forceAttachmentInput.checked = s.forceAttachment === true;

  // 密钥只以配对状态呈现，不回显明文
  const st = resp && resp.status;
  if (s.secret && st && st.online && !st.keyValid) {
    setState('令牌失效，正在重试', 'err');
  } else if (s.secret && st && st.online && st.keyValid) {
    setState('已连接', 'ok');
  } else if (s.secret) {
    setState('客户端未运行', 'warn');
  } else if (st && st.online) {
    setState('未配对', 'err');
  } else {
    setState('等待客户端启动', '');
  }
}

saveBtn.addEventListener('click', async () => {
  setHint('', '');
  const port = parseInt(portInput.value, 10);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    setHint('端口需在 1–65535 之间', 'err');
    portInput.focus();
    return;
  }
  saveBtn.disabled = true;
  try {
    const patch = {
      host: hostInput.value.trim() || '127.0.0.1',
      port,
      autoCapture: autoCaptureInput.checked,
      forceAttachment: forceAttachmentInput.checked,
    };
    const r = await chrome.runtime.sendMessage({ type: 'save-settings', patch });
    const ok = r && r.status && r.status.online && r.status.keyValid;
    setHint(ok ? '已保存，连接正常' : '已保存，未连接客户端', ok ? 'ok' : 'warn');
    await load().catch(() => { });
  } catch {
    setHint('保存失败，请重试', 'err');
  } finally {
    saveBtn.disabled = false;
  }
});

/** 读剪贴板里的密钥并去掉空白（复制时常带换行空格）；读不到返回 null，与空剪贴板区分。 */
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
  setHint('', '');
  setState('正在读取剪贴板…', '');
  try {
    const secret = await readClipboardSecret();

    if (secret === null) {
      setState('无法读取剪贴板', 'err');
      return;
    }
    if (!secret) {
      setState('剪贴板为空', 'err');
      return;
    }

    // 地址、端口和密钥一起提交，避免用旧地址验证新密钥
    const conn = {
      host: hostInput.value.trim() || '127.0.0.1',
      port: parseInt(portInput.value, 10) || 16800,
      secret,
    };
    // 先验证再保存，错的密钥不该被当成已配对
    const test = await chrome.runtime.sendMessage({ type: 'test-connection', settings: conn });
    if (test && test.ok) {
      await chrome.runtime.sendMessage({ type: 'save-settings', patch: conn });
      setHint('已保存，连接正常', 'ok');
    } else if (test && test.code === 'unauthorized') {
      setState('密钥无效', 'err');
      return;
    } else if (test && test.code === 'offline') {
      await chrome.runtime.sendMessage({ type: 'save-settings', patch: conn });
      setHint('已保存，客户端未运行', 'warn');
    } else {
      setState('连接失败', 'err');
      return;
    }

    await load().catch(() => { });
  } catch {
    setState('连接失败', 'err');
  } finally {
    pasteBtn.disabled = false;
  }
});

load().catch(() => setHint('读取设置失败', 'err'));
