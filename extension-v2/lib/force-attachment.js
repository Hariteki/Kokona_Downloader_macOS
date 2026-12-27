/**
 * 把浏览器会内联打开的 PDF、压缩包等改成下载附件：用 DNR modifyHeaders 改写响应头 Content-Disposition。
 * 限制：DNR 不能按响应头匹配，只能按 URL 扩展名判断；只能 set 不能仅补缺失；只作用于 main_frame。
 */

/**
 * 规则 id 区间：一个扩展名一条规则（单条 regexFilter 过大会被 Chrome 静默跳过），同步时整段删掉重建。
 */
export const FORCE_ATTACHMENT_RULE_BASE = 9001;
export const FORCE_ATTACHMENT_RULE_SLOTS = 128;

/** 需要清理的全部规则 id。 */
export const FORCE_ATTACHMENT_RULE_IDS =
  Array.from({ length: FORCE_ATTACHMENT_RULE_SLOTS }, (_, i) => FORCE_ATTACHMENT_RULE_BASE + i);

/** 保守的扩展名清单；不含 json/xml/txt/svg/html，免得把接口响应或页面变成下载。 */
export const FORCE_ATTACHMENT_EXTENSIONS = [
  // 文档
  'pdf', 'epub', 'mobi', 'azw3', 'djvu',
  // 压缩包 / 镜像
  'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst', 'iso', 'img',
  // 安装包 / 可执行
  'exe', 'msi', 'msix', 'apk', 'deb', 'rpm', 'dmg', 'pkg', 'cab', 'bin',
  // 办公
  'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'odt', 'ods', 'odp', 'rtf',
  // 音视频（浏览器会内联播放）
  'mp3', 'flac', 'wav', 'ape', 'm4a', 'ogg', 'mp4', 'mkv', 'avi', 'mov', 'wmv', 'flv', 'webm', 'm4v',
  // 其它
  'torrent', 'jar',
];

/** 拼出全部扩展名的匹配正则；结尾必须是 ?/#/行尾，避免 a.pdfx 误命中 a.pdf。 */
export function buildForceAttachmentPattern(exts = FORCE_ATTACHMENT_EXTENSIONS) {
  const alts = exts
    .map((e) => String(e).trim().toLowerCase())
    .filter(Boolean)
    .map((e) => e.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))
    .join('|');
  return `^https?://[^?#]*\\.(${alts})(?:[?#]|$)`;
}

/** 单个扩展名的匹配正则（实际下发用）。 */
export function buildSingleExtensionPattern(ext) {
  const safe = String(ext).trim().toLowerCase().replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return `^https?://[^?#]*\\.${safe}(?:[?#]|$)`;
}

/** 生成 DNR 动态规则；关闭时返回空数组，由调用方清理旧规则。 */
export function buildForceAttachmentRules(enabled, excludedSites = []) {
  if (!enabled) return [];
  // DNR 的域名条件同时作用于子域，只传规范化的域名。
  const excluded = excludedSites.filter((s) => /^[a-z0-9.-]+$/.test(s) && !/^[0-9.]+$/.test(s) && !s.includes('..'));
  return FORCE_ATTACHMENT_EXTENSIONS.map((ext, i) => ({
    id: FORCE_ATTACHMENT_RULE_BASE + i,
    priority: 1,
    action: {
      type: 'modifyHeaders',
      responseHeaders: [
        { header: 'content-disposition', operation: 'set', value: 'attachment' },
      ],
    },
    condition: {
      regexFilter: buildSingleExtensionPattern(ext),
      isUrlFilterCaseSensitive: false,
      ...(excluded.length ? { excludedRequestDomains: excluded } : {}),
      // 只拦顶层导航，免得顶掉页面内嵌预览器或把接口请求变成下载
      resourceTypes: ['main_frame'],
    },
  }));
}

/** 是否下发规则：实验开关、自动接管、站点权限三者缺一不可。 */
export function decideForceAttachment({ forceAttachment, interceptEnabled, hostAccess }) {
  if (!forceAttachment) return { apply: false, reason: 'disabled' };
  if (!interceptEnabled) return { apply: false, reason: 'intercept-off' };
  if (!hostAccess) return { apply: false, reason: 'no-host-access' };
  return { apply: true, reason: 'on' };
}

/** 给 UI 的一句话状态说明。 */
export function describeForceAttachment(decision) {
  const d = decision || { apply: false, reason: 'disabled' };
  if (d.apply) return '已生效：PDF / 压缩包等类型会直接交给海兔下载';
  if (d.reason === 'intercept-off') return '未生效：自动接管已关闭';
  if (d.reason === 'no-host-access') return '未生效：需要先在弹窗里授权访问网站';
  return '未开启';
}
