# aria2 随包说明（macOS / arm64）

本目录随 macOS 版海兔下载器一起分发，运行时位于 app 内的 `Contents/Resources/aria2/`，只给 BT / 磁力任务使用（独立子进程，本机控制接口 JSON-RPC `127.0.0.1:16801`）。

## 版本与来源

- 程序：`aria2c`，aria2 **1.37.0**，源码编译（arm64，最低系统版本 macOS 13.0）
- 源码：https://github.com/aria2/aria2 （tag `release-1.37.0`）
- 许可：**GPL-2.0**，完整许可证见同目录 `COPYING`
- 客户端通过本机控制接口（JSON-RPC）调用它，不链接 aria2 代码；aria2 和它带的库各自遵守自己的许可

## 随包库（`lib/`）

| 文件 | 许可 | 来源 |
| --- | --- | --- |
| `libssl.3.dylib`、`libcrypto.3.dylib` | Apache-2.0（OpenSSL 3.0.16，另见 `LICENSE.OpenSSL`） | https://www.openssl.org |
| `ossl-modules/legacy.dylib` | Apache-2.0（OpenSSL legacy provider） | https://www.openssl.org |

这些二进制以 macOS 13.0 为最低系统重新编译，并做了临时签名（ad-hoc）；除上面这些库外，只依赖系统自带的组件。客户端启动时会自动把运行环境配好，不需要手动设置。

## 校验

```bash
OPENSSL_MODULES=vendor/aria2/lib/ossl-modules vendor/aria2/aria2c --version   # 应输出 aria2 version 1.37.0
```
