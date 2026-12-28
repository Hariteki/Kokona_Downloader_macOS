# 海兔下载器 · macOS

海兔下载器是 macOS 上的下载工具：网页里点下载会自动交给它，文件分成几段一起下，速度更快；复制磁力链接也能下 BT。

**当前版本**：客户端 1.0.4 · 浏览器扩展 2.6.3

![主界面](assets/screenshots/main.png)

## 能做什么

- **下载更快**：一个文件分成多段一起下，支持普通网页链接和 FTP 链接；能暂停后接着下，退出再打开会自动续上；还能限速。
- **接管浏览器下载**：装好扩展，网页里点下载就会改用海兔；能一键开关，也能让某个网站不被接管；需要登录才能下的文件也能下。
- **磁力 / BT**：粘贴磁力链接就能下，下完还能帮着做种；暂时不能直接打开 `.torrent` 种子文件。
- **界面清爽**：深色 / 浅色模式、8 种主题色，macOS 26 上还有液态玻璃效果。
- **小窗和托盘**：下载时右上角有悬浮小窗；菜单栏图标显示总进度，右键能暂停、打开设置或退出。

| 新建下载 | 设置 |
| --- | --- |
| ![新建下载](assets/screenshots/new-download.png) | ![设置](assets/screenshots/settings.png) |

| 磁力链接确认 | 托盘菜单 | 扩展连接成功 |
| --- | --- | --- |
| ![磁力链接确认](assets/screenshots/magnet-confirm.png) | ![托盘菜单](assets/screenshots/tray-menu.png) | ![扩展连接成功](assets/screenshots/extension-connected.png) |

## 下载安装

去 [Releases](https://github.com/Hariteki/Kokona_Downloader_macOS/releases/latest) 下载两个文件：

- **客户端**：`KokonaDownloader-1.0.4-macos.zip`，解压后把「海兔下载器」拖进「应用程序」。
- **浏览器扩展**：`kokona-extension-v2-2.6.3.zip`，解压后得到含 `manifest.json` 的文件夹；在 Edge / Chrome 打开 `edge://extensions` / `chrome://extensions`，开启「开发人员模式」，点「加载解压缩的扩展」，选中这个文件夹。

第一次使用：

1. 先打开海兔下载器，再点浏览器工具栏上的海兔图标，扩展会自动连上；客户端弹窗时点「允许」。
2. 点「授权访问网站」，需要登录才能下的文件也能下（不下这类文件可以跳过）。

> 安装包还没经过苹果官方签名。第一次打开被拦时，去「系统设置 → 隐私与安全性」底部点「仍要打开」。

## 其他

- **系统要求**：macOS 13 及以上；macOS 26 才能看到完整液态玻璃效果。内置 BT 组件（aria2）只用于 BT / 磁力，只有 Apple Silicon（arm64）版；Intel Mac 仍能下普通链接和 FTP。
- **开源协议**：本项目使用 MIT 协议；内置 aria2 按 GPL v2 发布，OpenSSL 按 Apache-2.0 发布，详见 [`vendor/aria2/README.md`](vendor/aria2/README.md)。
- **更多文档**：[开发进展](docs/DEVELOPMENT-PROGRESS.md) · [代码审计摘要](docs/AUDIT-REPORT-2026-12-19.md) · [实测报告](docs/TEST_REPORT_macOS_v1.0.3.md)
