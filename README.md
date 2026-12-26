# 领像 M1520D 打印与扫描

联想领像 M1520D 的社区驱动，适用于 Apple 芯片 Mac。打印机通过 USB 连接 Mac，Mac、iPhone 和 iPad 都可以选择 **Lenovo M1520D** 打印。扫描和复印在连接 USB 的 Mac 上操作。

**[下载 1.0.3 安装包](https://github.com/Defenceforce1/m1520d-macos-driver/releases/download/v1.0.3/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.3.pkg)** · [校验文件](https://github.com/Defenceforce1/m1520d-macos-driver/releases/download/v1.0.3/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.3.pkg.sha256) · [发布记录](https://github.com/Defenceforce1/m1520d-macos-driver/releases/tag/v1.0.3)

**1.0.3 的变化**　加固状态上报与覆盖升级稳定性：解耦扫描归位报码 `0xE5` 与 `PAPPL_PREASON_OTHER`，避免端口超时/未确认状态被误吞；为并发 IPP 状态查询增加互斥与单调时钟节流，防止多客户端并发争抢 USB；为 USB 状态打开增加短重试；为覆盖升级时的 `launchd` 约束刷新补充 `bootout` 等待、重试与失败回滚，并支持在未连接打印机时直接覆盖升级已有 1.0.x 队列。

[使用与故障排查](docs/usage.md) · [变更与验收记录](docs/1.0.3-checks.md) · [开发指南](docs/README.md) · [历史版本](https://github.com/Defenceforce1/m1520d-macos-driver/releases)

## 安装前

- 最低版本为 macOS 27.2，已在 macOS 27.3 实测。macOS 28 尚未验证。App 使用本地签名，安装包未经 Developer ID 签名或 Apple 公证。
- **请仅在可信网络安装和使用。** 安装后向局域网开放打印，能连接该服务的设备可直接提交作业。采用无需认证、未加密的 IPP，扫描仍限 USB 本机。
- 从 0.19.11 升级也会启用局域网打印，即使之前关闭过共享。新版使用一条按需注册处理本机和网络打印，取消了独立共享开关。若需只在本机打印，请暂时保留 [0.19.11](https://github.com/Defenceforce1/m1520d-macos-driver/releases/tag/v0.19.11)。

## 安装和升级

1. 用 USB 连接 M1520D 并开机。等作业结束，关闭扫描窗口、打印面板和设置 App。升级时保留原 App 和队列。
2. 打开下载的 `.pkg`，按 macOS 提示完成管理员授权。安装器会创建队列或迁移本项目的匹配队列。在「系统设置 → 通用 → 登录项与扩展」中保留 **领像 M1520D 隔空打印**。
3. 在阅读器按 **⌘P**，选择 **Lenovo M1520D**。新队列默认使用 A4、正常质量、长边双面。已有预设可能覆盖默认值。
4. 手机和平板连接同一局域网，打开「共享 → 打印」并选择同名打印机。保持 Mac 唤醒、安装时的账户登录、打印机开机并连接 USB。可以退出设置 App，无需开启系统的「打印机共享」。

从 1.0.0、1.0.1 或 1.0.2 升级时，安装器保留匹配的队列，更新同一条按需注册。已安装 1.0.3 构建 46 的用户无需重装。

### 校验下载

正式版安装包共 1,042,205 字节。在安装包和校验文件所在目录打开终端，运行以下命令，结果应为 `OK`。

```sh
shasum -a 256 -c Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.3.pkg.sha256
```

SHA-256 为 `eb5eb17f43d3e970e071cb3c4d043153d79fec0cb716b1bee54b9252b0af0d57`。

## 日常使用

| 需要做什么 | 入口 |
| --- | --- |
| 选择纸张、双面、质量 | 系统打印窗口。「介质和质量」中的「打样」对应草稿档 |
| 为一份文稿调整省粉、亮度和旋转 | 打印窗口左下角「PDF → M1520D 本次打印」 |
| 在系统窗口扫描 | 「系统设置 → 打印机与扫描仪 → Lenovo M1520D → 打开扫描仪」或「图像捕捉」 |
| 扫描多页 PDF、普通复印、双面复印、身份证或 N 合 1 | 「应用程序 → 领像 M1520D 打印与扫描」 |
| 查看耗材和累计页数 | 设置 App 的「设备信息」 |

**扫描异常**　实测中有一次扫描伴随异响和 USB 超时，重启设备后同设置复测成功。若出现明显异响，请停止扫描和复印，勿连续重试。详见[扫描异常与重启后复测](docs/1.0.1-checks.md#扫描异常与重启后复测)。

**卸载时**，仅将 App 移到废纸篓会留下队列、扫描链接和后台注册。请按[安装与卸载说明](docs/usage.md#安装与卸载)检查并清理。

## 开发与维护

[代码结构与分支](docs/README.md) · [源码构建](docs/build.md) · [测试入口](tests/README.md) · [扫描协议](docs/scanning.md) · [历史归档](docs/history.md)

## 源码与许可证

本项目新增代码采用 GPL-3.0-or-later。LHPL 封装格式参考 [Ricoh Universal DDST/GDI Driver Suite](https://github.com/ankitsingh99/ricoh-universal-ddst-driver/tree/13cd1e71a0920853c609e25a692bed8fbc010e37)，保留上游 MIT 许可证。JBIG-KIT 源码和许可证位于 [vendor/jbig](vendor/jbig/)。

对应源码包含构建脚本和 [PAPPL 补丁](scripts/)。`make deps` 获取并核对 [PAPPL 1.4.13](https://github.com/michaelrsweet/pappl/tree/33e5c2fd340d4b65631e60df235ae744551df8d5) 和 [libusb 1.0.30](https://github.com/libusb/libusb/releases/tag/v1.0.30)。第三方许可见 [licenses](licenses/)。1.0 系列使用系统 libcups，不再单独构建 OpenSSL。
