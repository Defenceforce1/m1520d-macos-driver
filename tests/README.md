# 测试指南

[开发指南](../docs/README.md) · [构建与打包](../docs/build.md) · [1.0.3 验收记录](../docs/1.0.3-checks.md)

以下命令从仓库根目录执行。只改文档时核对内容和链接即可。程序回归使用模拟 USB、临时目录和回环地址。真机验收单独进行。

## 隔离回归

首次构建或依赖补丁变化后先运行 `make deps`。依赖准备完成后，运行 `make -j4 check` 可执行下表全部七组检查。可单独运行任一组来定位问题。

| 命令 | 覆盖范围 | 主要入口 |
| --- | --- | --- |
| `make test` | LHPL 编码和灰阶曲线 | [编码](test_lhpl.c) · [灰阶](test_tone.c) |
| `make test-status` | 设备状态和维护操作 | [状态](test_printer_status.c) · [维护](test_maintenance.c) |
| `make test-ipp-recovery` | 回环 IPP、双面与份数、离线恢复、作业限制 | [模拟服务与客户端](test_ipp_recovery.py) |
| `make test-scan-native` | ICA 文件交付、裁剪、白底校正、取消和重连 | [ICA](test_scan_ica.m) · [采集](test_scan_capture.swift) · [重连](test_scan_reconnect.c) |
| `make test-scan-export` | 扫描文稿、页序、裁剪和 PDF 导出 | [导出](test_scan_export.swift) |
| `make test-release` | 正式版设置模型、复印排版、安装迁移、回滚和卸载保护 | [设置](test_print_defaults.swift) · [升级](test_airprint_upgrade.py) · [卸载](test_airprint_cleanup.py) |
| `make test-airprint-package` | 独立验收包、队列关联与扫描工具自检 | [安装包](test_airprint_package.py) · [扫描工具](airprint_qa_scan.m) |

`make test` 只运行第一组。未指定 `RELEASE_PKG` 时，升级测试会在临时目录生成安装包。核验准备交付的具体文件时，按[构建指南](../docs/build.md)传入它的绝对路径。

安装测试会模拟系统命令。保留测试中的队列隔离和进程归属检查。扫描工具在回归中只执行 `--self-test`，真实采集不会随 `make check` 启动。

## 真机验收

按受影响的功能选取项目。先确认设备空闲、测试队列及扫描模块属于待验收版本。独立验收版使用 `M1520D_AirPrint_Candidate`，会与正式版共用物理设备。请勿在日常队列上测试故障和卸载。

- **打印**　用 [test_document.py](test_document.py) 生成合成 A4 样张。以下命令只生成文件。用「预览」选择待验收队列，检查默认纸型、质量和双面方向。

  ```sh
  mkdir -p build
  python3 tests/test_document.py build/long-edge.pdf --pages 3 --label "long-edge duplex" --orientation-marker
  python3 tests/test_document.py build/short-edge.pdf --pages 2 --label "short-edge duplex" --orientation-marker
  ```

  长边双面逐份打印两份应出四张，按「1/2、3/空白」重复两组。短边双面一份应出一张。沿对应边翻面，背面箭头应朝上。
- **隔空打印**　退出设置 App，在可信局域网用 iPhone 或 iPad 重新选中设备。确认选中后名称稳定、能实际出纸，并检查队列恢复空闲。
- **扫描与复印**　只用非私密原稿。确认「打开扫描仪」加载了目标 ICA 模块，检查 A4 选区、保存份数、打开与定位。按改动范围复核取消后重扫、未导出提示、两页合一的方向和页序。有明显异响时立即停止。
- **安装与清理**　记录升级前后的队列、默认项、扫描链接和后台注册。仅在隔离环境验证失败回滚和卸载。清理本轮生成的样张、测试文件和临时注册。

记录版本与构建号、环境、实际观察和未覆盖项。协议应答、系统窗口、真实出纸与文件写出分别记录。
