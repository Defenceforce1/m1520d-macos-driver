# 领像 M1520D 打印与扫描

适用于 USB 连接的联想领像 M1520D 和 Apple 芯片 Mac。打印使用 macOS 打印窗口，扫描可从「打印机与扫描仪」或「图像捕捉」打开。日常打印和扫描无需保持设置 App 运行。

## 安装 0.19.11（构建 38）

[下载 macOS 安装包](https://github.com/Defenceforce1/m1520d-macos-driver/releases/download/v0.19.11/Lingxiang-M1520D-Print-Scan-macOS-arm64-0.19.11.pkg) · [GitHub 发布记录](https://github.com/Defenceforce1/m1520d-macos-driver/releases)

1. 在 macOS 27.2 或以上的 Apple 芯片 Mac 上，用 USB 接好打印机并开机。
2. 双击安装包并完成管理员授权。升级时，请先等队列中的作业完成，再直接覆盖安装。安装器会更新现有队列。如果原先启用了 AirPrint、随后关闭了系统打印机共享，升级会保留本机 USB 打印和扫描，AirPrint 保持关闭。安装完成后，重新打开打印窗口查看图标。
3. 在阅读器按 **⌘P**，选择 **Lenovo M1520D**。要扫描，可在「系统设置 → 打印机与扫描仪」选同一台设备，点「打开扫描仪」。
4. 首次安装且 macOS 允许 M1520D 后台项目时，安装器会开启 Mac 的「打印机共享」，并通过一条按需注册发布 **Lenovo M1520D (AirPrint)**。同一局域网内可访问此队列的设备均可打印。保持 Mac 唤醒、打印机开机并接好 USB，即可退出设置 App，在 iPad 选择这台打印机。

如果以前停用过这项注册，macOS 可能在重装后继续停用它。在「系统设置 → 通用 → 登录项与扩展」允许 M1520D 对应的后台项目（可能显示为 “sh”），再到设置 App 的「连接与共享」开启 AirPrint。如果 Mac 的「打印机共享」已关闭，请先在「系统设置 → 通用 → 共享」开启。仅剩旧 USB 队列和扫描链接时，可直接重装接回原设备。

安装包 SHA-256 为 `4d79ab1fabd310519de74c8328a0a6444dacba29a06c7c406d9f3b6732c4b934`。App 使用临时签名，公开安装包未经 Developer ID 签名或 Apple 公证。macOS 27.3 已实测，macOS 28 兼容性待验证。

## 本版变化

- 修复系统打印机共享关闭时覆盖升级可能回滚的问题。重新启用系统共享后，可在设置 App 里再次开启 AirPrint。

## 此前版本变化

- 将 iPad 出纸验证通过的队列权限写入安装器和 AirPrint 开关。开启共享时只为 M1520D 设置 CUPS 的 `allow:all`。覆盖升级会修正已启用 AirPrint 的队列权限，并保留已关闭的选择。系统禁用驱动后台项目时仍可本机打印和扫描。
- 已在正式队列用 iPad 验证自动发现、创建作业、上传文档和单页出纸。新版安装流程另用隔离队列模拟环境验证，发布时未覆盖安装用户的日常驱动。

- 修复 macOS 停用 AirPrint 后台项目时，安装器在最后一步报告 `Bootstrap failed: 5` 并回滚的问题。直接覆盖安装即可修复同一台 USB 设备留下的队列和扫描入口。系统仍停用该项目时，本机打印、扫描可独立安装，AirPrint 保持关闭。

- 本机队列显示为 **Lenovo M1520D**，去掉了「Native」后缀。旧队列内部标识沿用，已保存的设置和作业继续使用原队列。如果也安装了原厂驱动，两条队列可能同名。
- 修复 0.19.7 中设置 App 已显示白色联想打印机、队列仍显示通用图标的问题。安装器读取同一份本机图标，为 CUPS 保存符合权限要求的副本，并核对队列实际登记的图标路径。本机缺少原厂图标时使用系统默认图标。
- 包含 0.19.6 的奇数页双面修复、A4 扫描与卸载改进。升级时保留原有的共享开关。

## 使用与验收

| 需要做什么 | 入口 |
| --- | --- |
| 打印、双面、纸张、质量及按作业设置 | macOS 打印窗口，或左下角「PDF → M1520D 本次打印」 |
| 扫描 JPEG、PNG 或 PDF | 「图像捕捉」或「打印机与扫描仪 → 打开扫描仪」 |
| 多页扫描、复印、耗材和共享 | 「应用程序 → 领像 M1520D 打印与扫描」 |
| 卸载或排查问题 | [完整使用指南](docs/usage.md) |
| 从源码构建和验证 | [构建与分发](docs/build.md) |

在隔离环境用两个发布包的安装脚本复现了 0.19.8 的失败，并验证 0.19.9 可以修复相同的残留状态。0.19.8 的图标修复已通过 macOS CUPS 校验。隔离测试核对了队列图标与 App 图标的文件内容、32 和 128 像素渲染，以及升级、回滚和卸载。打印和扫描程序沿用 0.19.7。标准账户安装与跨账户设置、真实重启后的延后清理、SMB 导出仍待专门环境验收。[0.19.6 实机记录](docs/0.19.6-review.md) · [0.19.5 验收记录](docs/0.19.5-review.md) · [扫描开发记录](docs/scanning.md)

## 源码来源和许可证

LHPL 封装格式参考 [Ricoh Universal DDST/GDI Driver Suite](https://github.com/ankitsingh99/ricoh-universal-ddst-driver/tree/13cd1e71a0920853c609e25a692bed8fbc010e37)，保留上游 MIT 许可证。JBIG-KIT 源码及其版权和许可证在 `vendor/jbig/`。本项目新增代码采用 GPL-3.0-or-later。驱动实现由 [PAPPL](https://github.com/michaelrsweet/pappl)、[libusb](https://github.com/libusb/libusb) 和 [OpenSSL](https://github.com/openssl/openssl) 提供依赖，许可证在 `licenses/`。

预编译程序的对应源码包含本项目的源文件、构建脚本及 `scripts/` 下的 PAPPL 补丁。`make deps` 会取回 [PAPPL 1.4.13](https://github.com/michaelrsweet/pappl/tree/33e5c2fd340d4b65631e60df235ae744551df8d5)、[libusb 1.0.30](https://github.com/libusb/libusb/releases/tag/v1.0.30) 和 [OpenSSL 3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10) 的源码，并验证版本或 SHA-256。
