# 从源码构建 1.0.1

适用于 Apple 芯片 Mac，最低系统 macOS 27.2。需要 Xcode 命令行工具和 Python 3。要复现已发布的 1.0.0，请使用 [v1.0.0 的构建指南](https://github.com/Defenceforce1/m1520d-macos-driver/blob/v1.0.0/docs/build.md)。

## 构建正式版

在项目根目录执行以下命令。只需要构建 App 时，运行前两行即可。安装包输出路径必须尚不存在。

```sh
make deps
make -j4
pkg="$PWD/build/Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.1.pkg"
sh scripts/build-native-installer.sh "$pkg"
shasum -a 256 "$pkg"
```

默认目标和 `make settings-native` 都生成 `build/release/M1520D.app`。安装器负责图标和系统扫描链接，请使用安装包完成注册。

`scripts/assemble.py` 仅在构建时运行，根据固定配置生成 App、用户设置脚本和安装钩子。正式版沿用队列标识、App 标识和端口 18637。旧版 DMG 安装器、eSCL 服务和 CUPS 滤镜保存在 [v1.0.0 源码](https://github.com/Defenceforce1/m1520d-macos-driver/tree/v1.0.0)中。测试目录中的旧 PPD 用于模拟升级。

`make deps` 下载 libusb 1.0.30 并校验 SHA-256，检出指定提交的 PAPPL 1.4.13，按顺序应用仓库内的补丁。打印传输使用系统 libcups，不编译网页证书编辑功能，无需单独构建 OpenSSL。

## 独立验收版

准备好依赖后，使用匹配的构建目标和打包参数。以下命令只生成文件。

```sh
make -j4 airprint-qa
sh scripts/build-native-installer.sh --airprint-qa "$PWD/build/M1520D-AirPrint-QA.pkg"
```

| 配置 | 安装位置 | 队列标识 | IPP 端口 |
| --- | --- | --- | --- |
| 正式版 | `/Applications/M1520D.app` | `Lenovo_M1520D_Native` | 18637 |
| 独立验收版 | `/Applications/M1520D-AirPrint-QA.app` | `M1520D_AirPrint_Candidate` | 18636 |

两套配置的标识见 [assemble.py](../scripts/assemble.py)。安装后可能匹配同一 USB 扫描仪，验收时应核对系统实际加载的模块。

## 隔离回归

只做源码回归时，准备好依赖后执行 `make -j4 check`。要检查本次生成的正式安装包，在定义了 `pkg` 的同一终端运行以下命令。

```sh
RELEASE_PKG="$pkg" make -j4 check
```

[测试指南](../tests/README.md)列出了七组回归命令和真机验收步骤。历史结果见 [1.0.0 验收记录](archive/1.0.0-airprint-acceptance.md)，本版验证范围见 [1.0.1 验收记录](1.0.1-checks.md)。

## 核验安装包

发布附件中的 App 使用本地签名，安装包未经 Developer ID 签名或 Apple 公证。下载同一版本的安装包和 `.sha256` 文件，在下载目录执行以下命令。

```sh
shasum -a 256 -c Lingxiang-M1520D-Print-Scan-macOS-arm64-1.0.1.pkg.sha256
```

校验文件对应 GitHub 上的确切附件。本地重新打包可能因归档时间等信息产生不同的文件哈希。要比较实际安装内容，可分别使用 `pkgutil --expand-full` 解包，核对 Payload、Scripts 和 PackageInfo。不要分发从本机取得的原厂图标。

旧版本的构建方式见 [0.19.11 构建指南](https://github.com/Defenceforce1/m1520d-macos-driver/blob/v0.19.11/docs/build.md)。
