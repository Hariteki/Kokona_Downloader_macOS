# 海兔下载器 · macOS

macOS 上的下载工具：网页里点下载会自动交给它，文件分段同时下更快；复制磁力链接也能下 BT。

**当前版本**：客户端 1.0.5 · 浏览器扩展 2.6.3

![主界面](assets/screenshots/main.png)

## 能做什么

- **下载更快**：文件分段同时下，支持普通链接和 FTP；能暂停后接着下，退出再开自动续上；还能限速。
- **接管浏览器下载**：装好扩展，网页点下载就改用海兔；可随时开关，也能让某个网站不被接管；需要登录才能下的文件也能下。
- **磁力 / BT**：粘贴磁力链接就能下，下完还能做种；暂不支持直接打开 `.torrent` 种子文件。
- **好看好用**：深色 / 浅色模式和 8 种主题色，macOS 26 上有液态玻璃效果；右上角有悬浮小窗，菜单栏图标能看总进度、暂停或退出。

| 新建下载 | 设置 |
| --- | --- |
| ![新建下载](assets/screenshots/new-download.png) | ![设置](assets/screenshots/settings.png) |

| 磁力链接确认 | 托盘菜单 | 扩展连接成功 |
| --- | --- | --- |
| ![磁力链接确认](assets/screenshots/magnet-confirm.png) | ![托盘菜单](assets/screenshots/tray-menu.png) | ![扩展连接成功](assets/screenshots/extension-connected.png) |

## 下载安装

去 [Releases](https://github.com/Hariteki/Kokona_Downloader_macOS/releases/latest) 下载两个文件：

- **客户端**：`KokonaDownloader-1.0.5-macos.zip`，解压后把 App 拖进「应用程序」。
- **浏览器扩展**：`kokona-extension-v2-2.6.3.zip`，解压后得到含 `manifest.json` 的文件夹。在 Edge / Chrome 打开 `edge://extensions` / `chrome://extensions`，打开「开发人员模式」，点「加载解压缩的扩展」，选中该文件夹。

第一次使用：

1. 先打开海兔下载器，再点浏览器工具栏的海兔图标，扩展会自动连上；弹窗时点「允许」。
2. 点「授权访问网站」，需要登录才能下的文件也能下（不下这类文件可跳过）。

> 安装包没有苹果官方签名。首次打开被拦时，到「系统设置 → 隐私与安全性」底部点「仍要打开」。

## 其他

- **系统要求**：macOS 13 及以上；macOS 26 才有完整液态玻璃效果。内置 BT 组件（aria2）只有 Apple Silicon（arm64）版，Intel Mac 可用普通链接和 FTP。
- **续传说明**：服务器提供版本标记（ETag / Last-Modified）时，续传前会自动核对文件是否变过；完全不提供标记的服务器，若中途被换成同样大小但内容不同的文件，仅有已下载满 64 KB 的新断点能识别，旧断点或未下满 64 KB 时会按原断点继续。服务器强行返回压缩内容（不按请求返回原始内容）时会直接报错停止，不会保存可能被截断的文件。
- **账号安全**：下载链接里若带账号密码，只用于本次下载，不会写进任务记录或本地接口返回的内容；重启后不会保留登录状态。
- **开源协议**：MIT；aria2 按 GPL v2、OpenSSL 按 Apache-2.0 发布，详见 [`vendor/aria2/README.md`](vendor/aria2/README.md)。
- **更多**：[开发进展](docs/DEVELOPMENT-PROGRESS.md) · [代码审计摘要](docs/AUDIT-REPORT-2026-12-19.md) · [实测报告](docs/TEST_REPORT_macOS_v1.0.3.md) · [异常实测报告](docs/ABNORMAL-TEST-REPORT-2026-12-28.md) · [测试网站实测报告](docs/SITE-TEST-REPORT-2026-12-29.md)
