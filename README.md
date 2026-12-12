# 领像 M1520D 打印与扫描

联想领像 M1520D 的社区驱动，适用于 Apple 芯片 Mac。打印机通过 USB 连接 Mac，Mac、iPhone 和 iPad 都可以选择 **Lenovo M1520D** 打印。扫描和复印在连接 USB 的 Mac 上操作。

**[下载 1.0.0 安装包](https://github.com/Defenceforce1/m1520d-macos-driver/releases/download/v1.0.0/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.0.pkg)** · [校验文件](https://github.com/Defenceforce1/m1520d-macos-driver/releases/download/v1.0.0/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.0.pkg.sha256) · [发布记录](https://github.com/Defenceforce1/m1520d-macos-driver/releases/tag/v1.0.0)

## 安装前

- 最低版本为 macOS 27.2，已在 macOS 27.3 实测。macOS 28 尚未验证。App 使用本地签名，安装包未经 Developer ID 签名或 Apple 公证。
- **请仅在可信网络安装和使用。** 1.0.0 安装后向局域网开放打印，能连接该服务的设备可直接提交作业。采用未加密的 IPP，扫描仍限 USB 本机。
- 从 0.19.11 升级也会启用局域网打印，即使之前关闭过共享。新版使用一条按需注册处理本机和网络打印，取消了独立共享开关。若需只在本机打印，请暂时保留 [0.19.11](https://github.com/Defenceforce1/m1520d-macos-driver/releases/tag/v0.19.11)。

## 安装和升级

1. 用 USB 连接 M1520D 并开机。等作业结束，关闭扫描窗口、打印面板和设置 App。升级时保留原 App 和队列。
2. 打开下载的 `.pkg`，按 macOS 提示完成管理员授权。安装器会创建队列或迁移本项目的匹配队列。在「系统设置 → 通用 → 登录项与扩展」中保留 **领像 M1520D 隔空打印**。
3. 在阅读器按 **⌘P**，选择 **Lenovo M1520D**。新队列默认使用 A4、正常质量、长边双面。已有预设可能覆盖默认值。
4. 手机和平板连接同一局域网，打开「共享 → 打印」并选择同名打印机。保持 Mac 唤醒、安装时的账户登录、打印机开机并连接 USB。可以退出设置 App，无需开启系统的「打印机共享」。

正式版为 1.0.0（构建 43），与通过实机验收的 RC5 安装包内容相同。已安装该构建的用户无需重装。安装包共 1,033,366 字节。

```text
SHA-256  db50dab7c55aaa5b091a27903af0e087fbaea872c12566cefe322583edf0f83f
```

## 日常使用

| 需要做什么 | 入口 |
| --- | --- |
| 选择纸张、双面、质量 | 系统打印窗口。「介质和质量」中的「打样」对应草稿档 |
| 为一份文稿调整省粉、亮度和旋转 | 打印窗口左下角「PDF → M1520D 本次打印」 |
| 在系统窗口扫描 | 「系统设置 → 打印机与扫描仪 → Lenovo M1520D → 打开扫描仪」或「图像捕捉」 |
| 扫描多页 PDF、普通复印、双面复印、身份证或 N 合 1 | 「应用程序 → 领像 M1520D 打印与扫描」 |
| 查看耗材和累计页数 | 设置 App 的「设备信息」 |

**卸载时**，仅将 App 移到废纸篓会留下队列、扫描链接和后台注册。请按[安装与卸载说明](docs/usage.md#安装与卸载)检查并清理。

[使用与故障排查](docs/usage.md) · [1.0.0 验收记录](docs/1.0.0-airprint-acceptance.md) · [源码构建与回归](docs/build.md) · [扫描开发记录](docs/scanning.md)

## 源码与许可证

本项目新增代码采用 GPL-3.0-or-later。LHPL 封装格式参考 [Ricoh Universal DDST/GDI Driver Suite](https://github.com/ankitsingh99/ricoh-universal-ddst-driver/tree/13cd1e71a0920853c609e25a692bed8fbc010e37)，保留上游 MIT 许可证。JBIG-KIT 源码和许可证位于 [vendor/jbig](vendor/jbig/)。

对应源码包含构建脚本和 [PAPPL 补丁](scripts/)。`make deps` 获取并核对 [PAPPL 1.4.13](https://github.com/michaelrsweet/pappl/tree/33e5c2fd340d4b65631e60df235ae744551df8d5) 和 [libusb 1.0.30](https://github.com/libusb/libusb/releases/tag/v1.0.30)。第三方许可见 [licenses](licenses/)。1.0.0 使用系统 libcups，不再单独构建 OpenSSL。
