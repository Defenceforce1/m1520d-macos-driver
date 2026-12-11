# 构建与分发

## 原生安装包

在 Apple 芯片 Mac 上安装 Xcode 命令行工具，在仓库根目录运行以下命令。

```sh
make deps
make settings-native
./scripts/build-native-installer.sh ./M1520D.pkg
make test test-status test-cups-duplex test-usb-registration test-scan-native
```

## IPP 工具与回归

在 Apple 芯片 Mac 上安装 Xcode 命令行工具后，在项目目录运行：

```sh
make deps
make all scan settings
make test test-status
./build/m1520d-printer probe
```

可在安装前启动一个临时 IPP 服务：

```sh
./build/m1520d-printer serve ./build/temporary-spool 28631
```

在另一个终端验证 IPP 可达性：

```sh
ipptool -t ipp://127.0.0.1:28631/ipp/print /usr/share/cups/ipptool/get-printer-attributes.test
```

`tests/test_document.py` 可生成带页码标签的 A4 测试 PDF。`make test` 检查纸张尺寸、类型和两档分辨率的 LHPL 报文，以及亮度调节、各灰阶段和黑白端点。`make test-status` 检查 IEEE 1284 状态报文中的故障、碳粉与硒鼓百分比、累计打印页数和缺失字段，也用模拟 USB 核对休眠回读和两类耗材复位。运行 `./build/m1520d-device-info` 可直接读取 JSON，其中 `-1` 表示设备未提供该数值。

## 正式分发

原生包可通过以下命令使用钥匙串中的两张 Developer ID 证书签名并公证。生成的包可作为 GitHub Release 附件分发，随版本提供 SHA-256。

```sh
make settings-native
./scripts/build-native-installer.sh --notarize \
  'Developer ID Application: Your Name (TEAMID)' \
  'Developer ID Installer: Your Name (TEAMID)' m1520d-notary ./M1520D.pkg
```

### 旧版 ZIP 与 DMG

社区 ZIP 中的应用使用临时签名。要制作正式签名的 DMG，准备有效的 Developer ID Application 签名证书，以及通过 `xcrun notarytool store-credentials` 保存在钥匙串的公证配置。对解压后的完整安装包运行以下命令，输出路径放在安装包目录之外。

```sh
./scripts/notarize-release.sh ./m1520d-macos-driver-0.18.1-arm64 \
  ./m1520d-macos-driver-0.18.1-arm64.dmg \
  'Developer ID Application: Your Name (TEAMID)' m1520d-notary
```

脚本为应用、内置工具和独立可执行文件签名，提交 DMG 公证，贴附并验证票据。Apple 接受公证后才生成目标文件。[Apple 公证文档](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
