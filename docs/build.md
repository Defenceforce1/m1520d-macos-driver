# 从源码构建 1.0.0

在 Apple 芯片 Mac 上安装 Xcode 命令行工具，检出 `v1.0.0` 或解压该版本的源码。在项目根目录执行以下命令。构建脚本要求输出文件尚不存在。

```sh
make deps
make -j4 airprint-rc
pkg="$PWD/build/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.0.pkg"
sh scripts/build-native-installer.sh --airprint-rc "$pkg"
shasum -a 256 "$pkg"
```

`airprint-rc` 是 1.0.0 正式版使用的构建目标。它采用日常 App 标识、正式队列和构建号 43。安装器会把中间目录中的旧滤镜和 PPD 替换为隔空打印服务，扫描和复印共用 ICA 模块内的采集程序。请使用生成的安装包，不要直接复制中间目录中的 App。

`make deps` 下载 libusb 1.0.30 并校验 SHA-256，检出指定提交的 PAPPL 1.4.13，按顺序应用仓库内的补丁。打印传输使用系统 libcups，不编译网页证书编辑功能，无需单独构建 OpenSSL。

## 隔离回归

在上述同一终端运行以下命令。测试使用模拟 USB、临时目录或回环服务，不需要安装驱动或提交实机作业。

```sh
RC_PKG="$pkg" make -j4 \
  test-airprint-rc test-airprint-package test-ipp-recovery test-scan-native \
  test-status test test-scan-export test-scan-retention
```

- 安装和迁移测试覆盖新装、覆盖升级、重复安装、失败回滚和卸载保护。
- 打印测试覆盖 IPP 属性、USB 输出、双面与份数、异常恢复和耗材状态。
- 扫描测试覆盖 ICA 交付、取消与重连、图像处理及 PDF 导出。真实窗口和纸面结果见[验收记录](1.0.0-airprint-acceptance.md)。

## 核验安装包

发布附件中的 App 使用本地签名，安装包未经 Developer ID 签名或 Apple 公证。下载同一版本的安装包和 `.sha256` 文件，在下载目录执行以下命令。

```sh
shasum -a 256 -c Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.0.pkg.sha256
```

校验文件对应 GitHub 上的确切附件。本地重新打包可能因归档时间等信息产生不同的文件哈希。要比较实际安装内容，可分别使用 `pkgutil --expand-full` 解包，核对 Payload、Scripts 和 PackageInfo。不要分发从本机取得的原厂图标。

旧版本的构建方式见 [0.19.11 构建指南](https://github.com/Defenceforce1/m1520d-macos-driver/blob/v0.19.11/docs/build.md)。
